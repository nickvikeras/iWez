import Foundation
import Synchronization
import Testing
@testable import IWezModel

/// Drains what the sink holds now (the sink is finished first, so `next()` ends).
private func drain(_ sink: HostEventSink) async -> [HostSinkItem] {
    sink.finish()
    var items: [HostSinkItem] = []
    while let item = await sink.next() { items.append(item) }
    return items
}

private func full(_ pane: UInt64, _ seq: UInt32) -> Data { Fixture.frame(pane: pane, seq: seq, flags: 1) }
private func delta(_ pane: UInt64, _ seq: UInt32) -> Data { Fixture.frame(pane: pane, seq: seq, flags: 0) }
private func scrollback(_ pane: UInt64, _ seq: UInt32) -> Data { Fixture.frame(pane: pane, seq: seq, flags: 4) }

@Suite struct HostEventSinkBoundsTests {
    @Test func frameFloodStaysBoundedAndAsksForAFullFrame() async {
        let sink = HostEventSink()
        sink.yield(.palette(pane: 1, palette: Fixture.palette))
        sink.yield(.frame(pane: 1, bytes: full(1, 0)))
        for seq in UInt32(1)...10_000 { sink.yield(.frame(pane: 1, bytes: delta(1, seq))) }
        sink.yield(.frame(pane: 2, bytes: delta(2, 1)))
        #expect(sink.waitingCount == 3)
        #expect(sink.takeShed().frames == 10_001)

        // Deltas stay dropped until the next FULL frame; then frames flow again.
        sink.yield(.frame(pane: 1, bytes: delta(1, 10_001)))
        sink.yield(.palette(pane: 1, palette: Fixture.palette))
        sink.yield(.frame(pane: 1, bytes: full(1, 10_002)))
        sink.yield(.frame(pane: 1, bytes: delta(1, 10_003)))
        #expect(sink.takeShed().frames == 1)
        // The second palette had no frame of its pane after the first, so it replaced it.
        #expect(await drain(sink) == [
            .event(.palette(pane: 1, palette: Fixture.palette)), .event(.frame(pane: 2, bytes: delta(2, 1))),
            .event(.frame(pane: 1, bytes: full(1, 10_002))), .event(.frame(pane: 1, bytes: delta(1, 10_003))),
        ])
    }

    @Test func aFullFrameReplacesPendingFramesAndAPendingResubscribe() async {
        let sink = HostEventSink(limits: HostEventLimits(liveFramesPerPane: 2))
        sink.yield(.frame(pane: 1, bytes: delta(1, 1)))
        sink.yield(.frame(pane: 1, bytes: delta(1, 2)))
        sink.yield(.frame(pane: 1, bytes: delta(1, 3)))  // over the bound: dropped, resubscribe asked
        sink.yield(.frame(pane: 1, bytes: full(1, 4)))   // arrives anyway: no resubscribe needed
        #expect(await drain(sink) == [.event(.frame(pane: 1, bytes: full(1, 4)))])
        #expect(sink.takeShed().frames == 3)
    }

    @Test func aFullFrameGoesAfterThePaletteBeforeItAndLeavesScrollbackAlone() async {
        var dark = Fixture.palette
        dark.bg = 0x111111
        let sink = HostEventSink()
        sink.yield(.frame(pane: 1, bytes: delta(1, 1)))
        sink.yield(.frame(pane: 1, bytes: scrollback(1, 2)))
        sink.yield(.palette(pane: 1, palette: dark))
        sink.yield(.frame(pane: 1, bytes: full(1, 3)))
        #expect(await drain(sink) == [
            .event(.frame(pane: 1, bytes: scrollback(1, 2))), .event(.palette(pane: 1, palette: dark)),
            .event(.frame(pane: 1, bytes: full(1, 3))),
        ])
        #expect(sink.takeShed().isEmpty)
    }

    @Test func modelStateTitlesAndMarksKeepTheLatest() async {
        let sink = HostEventSink()
        for generation in UInt64(1)...1_000 {
            sink.yield(.model(generation: generation, workspaces: []))
            sink.yield(.title(pane: 1, title: "t\(generation)"))
            sink.yield(.activity(PaneActivity(pane: 1, bell: generation.isMultiple(of: 2), notification: nil, progress: .none, newOutput: true)))
        }
        for attempt in UInt32(1)...100 { sink.yield(.state(.connecting(attempt: attempt, via: "devhost"))) }
        sink.yield(.state(.live(weztermVersion: "v", codec: 45, via: "devhost", transport: "streamlocal", connectMs: 1)))
        let items = await drain(sink)
        let states = items.filter { if case .event(.state) = $0 { true } else { false } }
        #expect(states.count == HostEventLimits().states)
        #expect(states.last == .event(.state(.live(weztermVersion: "v", codec: 45, via: "devhost", transport: "streamlocal", connectMs: 1))))
        #expect(Array(items.prefix(3)) == [
            .event(.model(generation: 1_000, workspaces: [])), .event(.title(pane: 1, title: "t1000")),
            .event(.activity(PaneActivity(pane: 1, bell: true, notification: nil, progress: .none, newOutput: true))),
        ])
        #expect(items.count == 3 + HostEventLimits().states)
        #expect(sink.takeShed() == { var s = ShedCounts(); s.states = 101 - HostEventLimits().states; return s }())
    }

    @Test func alertsAreARingThatDropsTheOldest() async {
        let sink = HostEventSink(limits: HostEventLimits(alerts: 4))
        for ts in UInt64(1)...10 { sink.yield(.alert(PaneAlert(pane: 1, tsMs: ts, kind: .bell))) }
        let items = await drain(sink)
        #expect(items == (UInt64(7)...10).map { .event(.alert(PaneAlert(pane: 1, tsMs: $0, kind: .bell))) })
        #expect(sink.takeShed().alerts == 6)
    }

    @Test func paletteAndLinksCoalesceOnlyAheadOfTheirFrames() async {
        var dark = Fixture.palette
        dark.bg = 0x111111
        let sink = HostEventSink()
        sink.yield(.palette(pane: 1, palette: Fixture.palette))
        sink.yield(.links(pane: 1, links: [PaneLink(id: 1, url: "a")]))
        sink.yield(.palette(pane: 1, palette: dark))
        sink.yield(.links(pane: 1, links: [PaneLink(id: 1, url: "b"), PaneLink(id: 2, url: "c")]))
        sink.yield(.frame(pane: 1, bytes: full(1, 1)))
        sink.yield(.palette(pane: 1, palette: Fixture.palette))
        #expect(await drain(sink) == [
            .event(.palette(pane: 1, palette: dark)),
            .event(.links(pane: 1, links: [PaneLink(id: 1, url: "b"), PaneLink(id: 2, url: "c")])),
            .event(.frame(pane: 1, bytes: full(1, 1))), .event(.palette(pane: 1, palette: Fixture.palette)),
        ])
    }

    @Test func scrollbackRepliesAndDebugEventsAreBounded() async {
        let sink = HostEventSink(limits: HostEventLimits(scrollbackRepliesPerPane: 2, debugEvents: 3))
        for seq in UInt32(1)...5 { sink.yield(.frame(pane: 1, bytes: scrollback(1, seq))) }
        for i in 1...5 { sink.yield(.sshEvent("e\(i)")) }
        for i in 1...3 { sink.yield(.ingest(IngestSample(bytesPerS: Double(i), messagesPerS: 0, tcpBytesPerS: 0, topPanes: []))) }
        #expect(await drain(sink) == [
            .event(.frame(pane: 1, bytes: scrollback(1, 4))), .event(.frame(pane: 1, bytes: scrollback(1, 5))),
            .event(.sshEvent("e3")), .event(.sshEvent("e4")), .event(.sshEvent("e5")),
            .event(.ingest(IngestSample(bytesPerS: 3, messagesPerS: 0, tcpBytesPerS: 0, topPanes: []))),
        ])
        let shed = sink.takeShed()
        #expect(shed.scrollbackReplies == 3)
        #expect(shed.debugEvents == 2)
    }

    @Test func actionResultsKeepTheirOrderAndDropOnlyPastTheBound() async {
        func result(_ id: UInt64) -> ActionResult {
            ActionResult(id: id, ok: true, message: nil, paneID: nil, tabID: nil, windowID: nil)
        }
        let sink = HostEventSink(limits: HostEventLimits(alerts: 1, actionResults: 3))
        for id in UInt64(1)...3 {
            sink.yield(.actionResult(result(id)))
            sink.yield(.alert(PaneAlert(pane: 1, tsMs: id, kind: .bell)))
        }
        #expect(sink.takeShed() == { var s = ShedCounts(); s.alerts = 2; return s }())
        for id in UInt64(4)...5 { sink.yield(.actionResult(result(id))) }
        #expect(await drain(sink) == [
            .event(.actionResult(result(3))), .event(.alert(PaneAlert(pane: 1, tsMs: 3, kind: .bell))),
            .event(.actionResult(result(4))), .event(.actionResult(result(5))),
        ])
        #expect(sink.takeShed().summary == "the app fell behind and dropped 2 action results")
    }

    @Test func paneGoneDropsThePanesPendingTitleMarksAndResubscribe() async {
        let sink = HostEventSink()
        sink.yield(.frame(pane: 1, bytes: delta(1, 1)))
        sink.yield(.title(pane: 1, title: "x"))
        sink.yield(.activity(PaneActivity(pane: 1, bell: true, notification: nil, progress: .none, newOutput: false)))
        for seq in UInt32(2)...20 { sink.yield(.frame(pane: 1, bytes: delta(1, seq))) }  // overflows: resubscribe asked
        sink.yield(.title(pane: 2, title: "y"))
        sink.yield(.paneGone(pane: 1))
        #expect(await drain(sink) == [.event(.title(pane: 2, title: "y")), .event(.paneGone(pane: 1))])
    }
}

@MainActor
@Suite struct HostActorBoundsTests {
    let stores = IWezStores()
    let factory = FakeFactory()

    init() {
        stores.sync(records: [Fixture.record()])
    }

    func warnings() -> [String] {
        stores.ingest.log(for: Fixture.host).filter { $0.kind == .warning }.map(\.message)
    }

    @Test func aFloodedSinkResubscribesAndTheFeedKeepsPaletteBeforeFull() async {
        let actor = HostActor(record: Fixture.record(), factory: factory, stores: stores)
        await actor.show(viewer: ViewerID(), panes: [1])
        let feed = await actor.paneFeed(pane: 1)
        factory.core.clearLog()

        // The consumer is not running yet: the sink holds a bounded amount however much arrives.
        actor.sink.yield(.palette(pane: 1, palette: Fixture.palette))
        actor.sink.yield(.frame(pane: 1, bytes: full(1, 0)))
        for seq in UInt32(1)...5_000 { actor.sink.yield(.frame(pane: 1, bytes: delta(1, seq))) }
        for ts in UInt64(1)...40 { actor.sink.yield(.alert(PaneAlert(pane: 3, tsMs: ts, kind: .notification(title: nil, body: "n\(ts)")))) }
        for generation in UInt64(1)...500 { actor.sink.yield(.model(generation: generation, workspaces: Fixture.workspaces)) }
        #expect(actor.sink.waitingCount == 2 + HostEventLimits().alerts + 1)

        await actor.start()
        await actor.settle()
        #expect(factory.core.log == ["connect", "cancel 1", "subscribe 1 full 10.0", "subscribe 2 full 2.0"])
        #expect(stores.model.hosts[Fixture.host]?.generation == 500)
        #expect(stores.alerts.queue.first?.body == "n\(40 - AlertsStore.queueLimit + 1)")
        #expect(warnings() == ["the app fell behind and dropped 5001 frames (panes resubscribed), 8 alerts"])

        // The new subscription starts with palette + FULL, as the core sends it.
        let fresh = full(1, 5_001)
        actor.sink.yield(.palette(pane: 1, palette: Fixture.palette))
        actor.sink.yield(.frame(pane: 1, bytes: fresh))
        actor.sink.yield(.frame(pane: 1, bytes: delta(1, 5_002)))
        actor.sink.yield(.paneGone(pane: 1))
        await actor.settle()  // everything reaches the unread feed before it is read
        var received: [PaneFeedEvent] = []
        for await event in feed { received.append(event) }
        // The feed was not read, so the new palette replaced the pending one.
        #expect(briefs(received) == briefs([.palette(Fixture.palette), .frame(fresh), .frame(delta(1, 5_002)), .gone]))
        await actor.shutdown()
    }

    @Test func aStalledFeedIsBoundedAndResubscribed() async {
        let actor = HostActor(record: Fixture.record(), factory: factory, stores: stores)
        await actor.start()
        actor.sink.yield(.model(generation: 1, workspaces: Fixture.workspaces))
        await actor.settle()
        await actor.show(viewer: ViewerID(), panes: [1])
        let feed = await actor.paneFeed(pane: 1)
        factory.core.clearLog()

        // Delivered to the actor in small steps (the sink never overflows); the feed is not read.
        actor.sink.yield(.palette(pane: 1, palette: Fixture.palette))
        actor.sink.yield(.frame(pane: 1, bytes: full(1, 0)))
        for seq in UInt32(1)...40 {
            actor.sink.yield(.frame(pane: 1, bytes: delta(1, seq)))
            if seq.isMultiple(of: 4) { await actor.settle() }
        }
        await actor.settle()
        #expect(factory.core.log == ["cancel 1", "subscribe 1 full 10.0"])
        // The pending 8 frames and the one that overflowed; later drops wait for the next warning.
        #expect(warnings() == ["the app fell behind and dropped 9 frames (panes resubscribed)"])

        let fresh = full(1, 41)
        actor.sink.yield(.palette(pane: 1, palette: Fixture.palette))
        actor.sink.yield(.frame(pane: 1, bytes: fresh))
        actor.sink.yield(.paneGone(pane: 1))
        await actor.settle()  // everything reaches the unread feed before it is read
        var received: [PaneFeedEvent] = []
        for await event in feed { received.append(event) }
        // The first palette had no frame after it any more, so the second replaced it.
        #expect(briefs(received) == briefs([.palette(Fixture.palette), .frame(fresh), .gone]))
        await actor.shutdown()
    }

    @Test func shedWarningsAreThrottled() async {
        let actor = HostActor(
            record: Fixture.record(), factory: factory, stores: stores, limits: HostEventLimits(alerts: 1)
        )
        await actor.start()
        await actor.settle()
        for round in UInt64(0)..<3 {
            // The waiting consumer takes the first alert; the third pushes the second out.
            for offset in UInt64(0)..<3 { actor.sink.yield(.alert(PaneAlert(pane: 3, tsMs: round * 10 + offset, kind: .bell))) }
            await actor.settle()
        }
        #expect(warnings() == ["the app fell behind and dropped 1 alerts"])
        await actor.shutdown()
    }

    @Test func storeChangesStayBoundedWhileTheMainActorIsBusy() async {
        let actor = HostActor(record: Fixture.record(), factory: factory, stores: stores)
        await actor.start()
        await actor.settle()
        // This loop never suspends, so the main actor is busy and no batch reaches the stores,
        // while the host actor takes every event from the sink at once (the sink never coalesces).
        // Spins give up at a deadline, so a hop to the main actor fails the test instead of hanging.
        let deadline = ContinuousClock.now + .seconds(10)
        for n in UInt64(1)...1_000 {
            actor.sink.yield(.model(generation: n, workspaces: Fixture.workspaces))
            actor.sink.yield(.title(pane: 1, title: "t\(n)"))
            actor.sink.yield(.activity(PaneActivity(pane: 2, bell: true, notification: nil, progress: .none, newOutput: n.isMultiple(of: 2))))
            actor.sink.yield(.alert(PaneAlert(pane: 3, tsMs: n, kind: .notification(title: nil, body: "n\(n)"))))
            actor.sink.yield(.state(.connecting(attempt: UInt32(n), via: "devhost")))
            actor.sink.yield(.warning("w\(n)"))
            while actor.sink.waitingCount > 0, ContinuousClock.now < deadline {}
        }
        let pending = PendingCount()
        Task.detached {
            await actor.sink.waitUntilIdle()
            pending.set(await actor.pendingChangeCount())
        }
        while pending.value == nil, ContinuousClock.now < deadline {}
        #expect(ContinuousClock.now < deadline)
        let limits = HostEventLimits()
        // One model, title and activity, the newest banners, states and log lines, one shed report.
        #expect(pending.value ?? .max <= 3 + AlertsStore.queueLimit + limits.states + limits.debugEvents + 1)

        await actor.settle()
        #expect(stores.model.hosts[Fixture.host]?.generation == 1_000)
        #expect(stores.model.location(of: PaneRef(host: Fixture.host, pane: 1))?.pane.title == "t1000")
        #expect(stores.alerts.queue.last?.body == "n1000")
        #expect(warnings().last == "w1000")
        #expect(warnings().contains { $0.hasPrefix("the app fell behind and dropped ") })
        await actor.shutdown()
    }
}

private final class PendingCount: Sendable {
    private let count = Mutex<Int?>(nil)
    var value: Int? { count.withLock { $0 } }
    func set(_ value: Int) { count.withLock { $0 = value } }
}
