import Foundation
import Testing
@testable import IWezModel

@MainActor
@Suite struct HostActorTests {
    let stores = IWezStores()
    let factory = FakeFactory()
    let actor: HostActor
    let viewer = ViewerID()

    init() {
        stores.sync(records: [Fixture.record()])
        actor = HostActor(record: Fixture.record(), factory: factory, stores: stores)
    }

    func started() async {
        await actor.start()
        actor.sink.yield(.state(.live(weztermVersion: "20240203", codec: 45, via: "devhost", transport: "streamlocal", connectMs: 90)))
        actor.sink.yield(.model(generation: 1, workspaces: Fixture.workspaces))
        await actor.settle()
        factory.core.clearLog()
    }

    @Test func showSubscribesViewedAndNeighboursThenPagingUpdates() async {
        await started()
        await actor.show(viewer: viewer, panes: [2])
        #expect(factory.core.log == ["subscribe 2 full 10.0", "subscribe 1 full 2.0", "subscribe 3 full 2.0"])
        factory.core.clearLog()

        await actor.show(viewer: viewer, panes: [3])
        #expect(factory.core.log == ["update 3 full 10.0", "update 2 full 2.0", "subscribe 4 full 2.0", "cancel 1"])
        factory.core.clearLog()

        await actor.endViewer(viewer)
        #expect(factory.core.log == ["cancel 2", "cancel 3", "cancel 4"])
        #expect(await actor.subscribedPanes().isEmpty)
    }

    @Test func backgroundCancelsAllAndForegroundRestores() async {
        await started()
        await actor.show(viewer: viewer, panes: [1])
        factory.core.clearLog()
        await actor.setForeground(false)
        #expect(factory.core.log == ["cancel 1", "cancel 2"])
        factory.core.clearLog()
        await actor.setForeground(true)
        #expect(factory.core.log == ["subscribe 1 full 10.0", "subscribe 2 full 2.0"])
    }

    /// §7.7 multi-window: every window is a viewer of the one host; subscriptions are the union.
    @Test func viewersOfDifferentPanesEachGetTheirPaneAndNeighbours() async {
        await started()
        let other = ViewerID()
        await actor.show(viewer: viewer, panes: [1])
        await actor.show(viewer: other, panes: [4])
        #expect(await actor.subscribedPanes() == [1: .viewed, 2: .neighbour, 4: .viewed, 3: .neighbour])
    }

    @Test func aPaneShownByOneViewerAndANeighbourOfAnotherIsAtTheViewedRate() async {
        await started()
        let other = ViewerID()
        await actor.show(viewer: viewer, panes: [2])
        factory.core.clearLog()
        await actor.show(viewer: other, panes: [3])
        #expect(factory.core.log == ["update 3 full 10.0", "subscribe 4 full 2.0"])
        #expect(await actor.subscribedPanes() == [2: .viewed, 3: .viewed, 1: .neighbour, 4: .neighbour])

        // Ending a viewer cancels only what no other viewer wants.
        factory.core.clearLog()
        await actor.endViewer(other)
        #expect(factory.core.log == ["update 3 full 2.0", "cancel 4"])
        #expect(await actor.subscribedPanes() == [2: .viewed, 1: .neighbour, 3: .neighbour])
    }

    @Test func thumbnailsAreSubscribedAtTwoHertzAndAShownPaneKeepsTenHertz() async {
        await started()
        let overview = ViewerID()
        await actor.show(viewer: viewer, panes: [1])
        factory.core.clearLog()
        await actor.show(viewer: overview, panes: [], thumbnails: [1, 4, 5])
        #expect(factory.core.log == ["subscribe 4 full 2.0", "subscribe 5 full 2.0"])
        #expect(await actor.subscribedPanes() == [1: .viewed, 2: .neighbour, 4: .thumbnail, 5: .thumbnail])

        factory.core.clearLog()
        await actor.endViewer(viewer)
        #expect(factory.core.log == ["update 1 full 2.0", "cancel 2"])
    }

    @Test func backgroundCancelsEveryViewersPanesAndForegroundRestoresThem() async {
        await started()
        let other = ViewerID()
        await actor.show(viewer: viewer, panes: [1])
        await actor.show(viewer: other, panes: [4], thumbnails: [5])
        let before = await actor.subscribedPanes()
        factory.core.clearLog()
        await actor.setForeground(false)
        #expect(await actor.subscribedPanes().isEmpty)
        #expect(factory.core.log.count == before.count)
        await actor.setForeground(true)
        #expect(await actor.subscribedPanes() == before)
        #expect(before == [1: .viewed, 2: .neighbour, 4: .viewed, 3: .neighbour, 5: .thumbnail])
    }

    @Test func bannersAreHeldBackForAPaneAnyViewerShows() async {
        await started()
        await actor.show(viewer: viewer, panes: [1])
        await actor.show(viewer: ViewerID(), panes: [4])
        actor.sink.yield(.alert(PaneAlert(pane: 4, tsMs: 1_000, kind: .notification(title: nil, body: "shown elsewhere"))))
        actor.sink.yield(.alert(PaneAlert(pane: 2, tsMs: 2_000, kind: .notification(title: nil, body: "not shown"))))
        await actor.settle()
        #expect(stores.alerts.queue.map(\.body) == ["not shown"])
    }

    /// §7.8, §4.7: a window in the background shows nothing on screen, so its panes get banners
    /// and are not subscribed; back in the foreground they are again.
    @Test func aViewerInABackgroundSceneHoldsBackNoBannerAndSubscribesNothing() async {
        await started()
        let other = ViewerID()
        await actor.show(viewer: viewer, panes: [1])
        await actor.show(viewer: other, panes: [4])
        await actor.setForeground(false, viewer: other)
        #expect(await actor.subscribedPanes() == [1: .viewed, 2: .neighbour])
        actor.sink.yield(.alert(PaneAlert(pane: 4, tsMs: 1_000, kind: .notification(title: nil, body: "background window"))))
        actor.sink.yield(.alert(PaneAlert(pane: 1, tsMs: 2_000, kind: .notification(title: nil, body: "on screen"))))
        await actor.settle()
        #expect(stores.alerts.queue.map(\.body) == ["background window"])

        await actor.setForeground(true, viewer: other)
        #expect(await actor.subscribedPanes() == [1: .viewed, 2: .neighbour, 4: .viewed, 3: .neighbour])
    }

    /// §7.7 splits, §7.10: of the panes a viewer shows, the focused one (`panes[0]`) is the most
    /// recently viewed, so "the current pane" is the one the user typed into.
    @Test func theFocusedPaneOfAViewerIsTheMostRecentlyViewed() async {
        await started()
        await actor.show(viewer: viewer, panes: [2, 3])
        await actor.settle()
        #expect(stores.recentPanes.panes.prefix(2) == [PaneRef(host: Fixture.host, pane: 2), PaneRef(host: Fixture.host, pane: 3)])
        await actor.show(viewer: viewer, panes: [3, 2])
        await actor.settle()
        #expect(stores.recentPanes.panes.first == PaneRef(host: Fixture.host, pane: 3))
    }

    @Test func aNewModelMovesTheNeighbours() async {
        await started()
        await actor.show(viewer: viewer, panes: [1])
        factory.core.clearLog()
        var workspaces = Fixture.workspaces
        workspaces[0].tabs.insert(Fixture.tab(13, [Fixture.pane(7, active: true)]), at: 1)
        actor.sink.yield(.model(generation: 2, workspaces: workspaces))
        await actor.settle()
        #expect(factory.core.log == ["subscribe 7 full 2.0", "cancel 2"])
    }

    @Test func paneFeedGetsPaletteBeforeFullFrameInOrder() async {
        await started()
        await actor.show(viewer: viewer, panes: [1])
        let feed = await actor.paneFeed(pane: 1)
        let full = Fixture.frame(pane: 1, seq: 1, flags: 1)
        let delta = Fixture.frame(pane: 1, seq: 2, flags: 0)
        actor.sink.yield(.palette(pane: 1, palette: Fixture.palette))
        actor.sink.yield(.links(pane: 1, links: [PaneLink(id: 1, url: "https://example.com")]))
        actor.sink.yield(.frame(pane: 1, bytes: full))
        actor.sink.yield(.frame(pane: 1, bytes: delta))
        actor.sink.yield(.paneGone(pane: 1))
        var received: [PaneFeedEvent] = []
        for await event in feed { received.append(event) }
        #expect(briefs(received) == briefs([
            .palette(Fixture.palette), .links([PaneLink(id: 1, url: "https://example.com")]),
            .frame(full), .frame(delta), .gone,
        ]))
    }

    @Test func prefetchedNeighbourReplaysFromItsLastFullFrame() async {
        await started()
        await actor.show(viewer: viewer, panes: [1])
        let old = Fixture.frame(pane: 2, seq: 1, flags: 1)
        let full = Fixture.frame(pane: 2, seq: 2, flags: 1)
        let delta = Fixture.frame(pane: 2, seq: 3, flags: 0)
        let scrollback = Fixture.frame(pane: 2, seq: 4, flags: 4)
        for event: HostEvent in [
            .palette(pane: 2, palette: Fixture.palette), .frame(pane: 2, bytes: old), .frame(pane: 2, bytes: full),
            .frame(pane: 2, bytes: scrollback), .frame(pane: 2, bytes: delta),
        ] { actor.sink.yield(event) }
        await actor.settle()

        await actor.show(viewer: viewer, panes: [2])
        let feed = await actor.paneFeed(pane: 2)
        let live = Fixture.frame(pane: 2, seq: 5, flags: 0)
        actor.sink.yield(.frame(pane: 2, bytes: live))
        actor.sink.yield(.paneGone(pane: 2))
        var received: [PaneFeedEvent] = []
        for await event in feed { received.append(event) }
        #expect(briefs(received) == briefs([.palette(Fixture.palette), .frame(full), .frame(delta), .frame(live), .gone]))
        #expect(!factory.core.log.contains("subscribe 2 full 10.0"))
    }

    @Test func overflowedReplayResubscribesForAFreshFullFrame() async {
        await started()
        await actor.show(viewer: viewer, panes: [1])
        actor.sink.yield(.frame(pane: 2, bytes: Fixture.frame(pane: 2, seq: 0, flags: 1)))
        // Delivered in steps the actor keeps up with, so only the replay buffer overflows.
        for seq in 1...UInt32(HostActor.replayFrameLimit) {
            actor.sink.yield(.frame(pane: 2, bytes: Fixture.frame(pane: 2, seq: seq, flags: 0)))
            if seq.isMultiple(of: 4) { await actor.settle() }
        }
        await actor.settle()
        #expect(!factory.core.log.contains("cancel 2"))
        factory.core.clearLog()
        _ = await actor.paneFeed(pane: 2)
        #expect(factory.core.log == ["cancel 2", "subscribe 2 full 2.0"])
    }

    @Test func framesForUnsubscribedPanesAreDropped() async {
        await started()
        actor.sink.yield(.frame(pane: 4, bytes: Fixture.frame(pane: 4, seq: 1, flags: 1)))
        actor.sink.yield(.palette(pane: 4, palette: Fixture.palette))
        await actor.settle()
        let feed = await actor.paneFeed(pane: 4)
        actor.sink.yield(.paneGone(pane: 4))
        var received: [PaneFeedEvent] = []
        for await event in feed { received.append(event) }
        #expect(briefs(received) == briefs([.gone]))
    }

    @Test func storesGetNamesTitlesAndState() async {
        await started()
        actor.sink.yield(.title(pane: 2, title: "π ⠹ Fix codec gate"))
        await actor.settle()
        let names = stores.model.workspaces(host: Fixture.host).map(\.name)
        #expect(names == ["default", "iWez"])
        #expect(stores.model.location(of: PaneRef(host: Fixture.host, pane: 2))?.pane.title == "π ⠹ Fix codec gate")
        #expect(stores.hosts.chip(for: Fixture.host) == .live)

        // A newer model replaces the title overlay.
        actor.sink.yield(.model(generation: 2, workspaces: Fixture.workspaces))
        await actor.settle()
        #expect(stores.model.location(of: PaneRef(host: Fixture.host, pane: 2))?.pane.title == "pane 2")
    }

    @Test func activityRollsUpAndClears() async {
        await started()
        actor.sink.yield(.activity(PaneActivity(pane: 2, bell: true, notification: nil, progress: .none, newOutput: false)))
        actor.sink.yield(.activity(PaneActivity(pane: 3, bell: false, notification: "build done", progress: .percent(40), newOutput: true)))
        actor.sink.yield(.activity(PaneActivity(pane: 5, bell: false, notification: nil, progress: .none, newOutput: true)))
        await actor.settle()
        let iwez = stores.model.workspaces(host: Fixture.host).first { $0.name == "iWez" }!
        #expect(stores.activity.marks(for: iwez.tabs[1]) == ActivityMarks(bell: true, notification: "build done", progress: .percent(40), newOutput: true))
        #expect(stores.activity.marks(for: iwez.tabs[0]).isEmpty)
        #expect(stores.activity.marks(for: iwez) == ActivityMarks(bell: true, notification: "build done", progress: .percent(40), newOutput: true))

        await actor.markSeen(pane: 2, viewer: viewer)
        await actor.settle()
        #expect(factory.core.log == ["markSeen 2"])
        #expect(stores.activity.marks(for: PaneRef(host: Fixture.host, pane: 2)).isEmpty)
        #expect(!stores.activity.marks(for: iwez.tabs[1]).bell)

        // A cleared snapshot from the core removes the pane's marks.
        actor.sink.yield(.activity(PaneActivity(pane: 5, bell: false, notification: nil, progress: .none, newOutput: false)))
        await actor.settle()
        #expect(stores.activity.marks(for: PaneRef(host: Fixture.host, pane: 5)).isEmpty)

        actor.sink.yield(.marksDropped)
        await actor.settle()
        #expect(stores.activity.panes.isEmpty)
    }

    /// §4.7, §7.7: a pane shown in several windows counts as viewed while any of them views it.
    @Test func marksOnAPaneAnyViewerViewsAreClearedAtOnce() async {
        await started()
        let other = ViewerID()
        let bell = PaneActivity(pane: 2, bell: true, notification: nil, progress: .none, newOutput: false)
        await actor.markSeen(pane: 2, viewer: viewer)
        await actor.markSeen(pane: 2, viewer: other)
        factory.core.clearLog()
        actor.sink.yield(.activity(PaneActivity(pane: 2, bell: true, notification: nil, progress: .none, newOutput: true)))
        await actor.settle()
        #expect(factory.core.log == ["markSeen 2"])
        #expect(stores.activity.panes.isEmpty)

        await actor.stoppedViewing(pane: 2, viewer: viewer)
        actor.sink.yield(.activity(bell))
        await actor.settle()
        #expect(stores.activity.panes.isEmpty, "the other viewer still views the pane")

        await actor.stoppedViewing(pane: 2, viewer: other)
        actor.sink.yield(.activity(bell))
        await actor.settle()
        #expect(stores.activity.marks(for: PaneRef(host: Fixture.host, pane: 2)).bell)
    }

    @Test func anEndedViewerStopsViewingItsPanes() async {
        await started()
        await actor.show(viewer: viewer, panes: [2])
        await actor.markSeen(pane: 2, viewer: viewer)
        await actor.endViewer(viewer)
        actor.sink.yield(.activity(PaneActivity(pane: 2, bell: true, notification: nil, progress: .none, newOutput: false)))
        await actor.settle()
        #expect(stores.activity.marks(for: PaneRef(host: Fixture.host, pane: 2)).bell)
    }

    @Test func bannersOnlyForNotificationsFromPanesNotShown() async {
        await started()
        await actor.show(viewer: viewer, panes: [1])
        actor.sink.yield(.alert(PaneAlert(pane: 1, tsMs: 1_000, kind: .notification(title: nil, body: "shown pane"))))
        actor.sink.yield(.alert(PaneAlert(pane: 3, tsMs: 2_000, kind: .bell)))
        actor.sink.yield(.alert(PaneAlert(pane: 3, tsMs: 3_000, kind: .notification(title: "t", body: "other pane"))))
        await actor.settle()
        #expect(stores.alerts.queue.map(\.body) == ["other pane"])
        #expect(stores.alerts.current?.pane == PaneRef(host: Fixture.host, pane: 3))
        #expect(stores.alerts.current?.date == Date(timeIntervalSince1970: 3))
        await actor.markSeen(pane: 3, viewer: viewer)
        await actor.settle()
        #expect(stores.alerts.queue.isEmpty)
    }

    /// §4.9: the store holds the newest request (the program was run again), for its host's pane,
    /// and forgets it with the host.
    @Test func theNewestOpenURLRequestWaitsForTheLoginController() async {
        await started()
        let ports: [UInt16] = [38965, 41657]
        actor.sink.yield(.openURL(OpenURLRequest(pane: 2, tsMs: 1_000, url: "https://a.example/old", callbackPorts: [])))
        actor.sink.yield(.openURL(OpenURLRequest(pane: 3, tsMs: 2_000, url: "https://a.example/new", callbackPorts: ports)))
        await actor.settle()
        let pending = stores.browserLogins.pending
        #expect(pending?.pane == PaneRef(host: Fixture.host, pane: 3))
        #expect(pending?.url == "https://a.example/new")
        #expect(pending?.callbackPorts == ports)
        #expect(pending?.date == Date(timeIntervalSince1970: 2))
        #expect(stores.browserLogins.take() == pending)
        #expect(stores.browserLogins.pending == nil)

        actor.sink.yield(.openURL(OpenURLRequest(pane: 3, tsMs: 3_000, url: "https://a.example/again", callbackPorts: [])))
        await actor.settle()
        stores.sync(records: [])
        #expect(stores.browserLogins.pending == nil)
    }

    @Test func paneGoneLeavesTheModelAndEndsSubscriptions() async {
        await started()
        await actor.show(viewer: viewer, panes: [2])
        factory.core.clearLog()
        actor.sink.yield(.paneGone(pane: 2))
        await actor.settle()
        #expect(factory.core.log == ["cancel 2", "cancel 1", "cancel 3"])
        #expect(stores.model.location(of: PaneRef(host: Fixture.host, pane: 2)) == nil)
        #expect(stores.model.location(of: PaneRef(host: Fixture.host, pane: 3)) != nil)
    }

    @Test func aClosedNeighbourIsNotSubscribedAgain() async {
        await started()
        await actor.show(viewer: viewer, panes: [2])
        factory.core.clearLog()
        // The core reports the pane gone before the model without it.
        var workspaces = Fixture.workspaces
        workspaces[0].tabs[1].panes.removeAll { $0.paneID == 3 }
        actor.sink.yield(.paneGone(pane: 3))
        actor.sink.yield(.model(generation: 2, workspaces: workspaces))
        await actor.settle()
        #expect(factory.core.log == ["cancel 3", "subscribe 4 full 2.0"])
    }

    @Test func debugScreenGetsIngestAndLog() async {
        await started()
        let sample = IngestSample(bytesPerS: 1200, messagesPerS: 3, tcpBytesPerS: 1500, topPanes: [IngestPane(pane: 2, bytesPerS: 900)])
        actor.sink.yield(.ingest(sample))
        actor.sink.yield(.sshEvent("rekey done"))
        actor.sink.yield(.warning("skipped 3 undecodable frames (ident 58)"))
        actor.sink.yield(.resume(.alive(rttMs: 12.5)))
        await actor.settle()
        #expect(stores.ingest.latest[Fixture.host] == sample)
        let log = stores.ingest.log(for: Fixture.host).filter { $0.kind != .state }
        #expect(log.map(\.message) == ["rekey done", "skipped 3 undecodable frames (ident 58)", "alive(rttMs: 12.5)"])
        #expect(stores.hosts.status(of: Fixture.host)?.lastResume == .alive(rttMs: 12.5))
    }

    @Test func closerClosesTheCoreAndStartReopensIt() async {
        await started()
        factory.core.clearLog()
        #expect(actor.closer.close())
        #expect(actor.closer.waitUntilClosed(deadline: .now + .seconds(5)))
        #expect(factory.core.log == ["disconnect"])
        await actor.settle()
        #expect(stores.hosts.chip(for: Fixture.host) == .disconnected)
        await actor.start()
        #expect(actor.closer.phase == .open)
        #expect(factory.core.log == ["disconnect", "connect"])
    }

    @Test func aNetworkChangeAfterTheCloseDoesNotReachTheCore() async {
        await started()
        #expect(actor.closer.close())
        await actor.networkChanged()
        #expect(factory.core.log == ["disconnect"])
        await actor.start()
        await actor.networkChanged()
        #expect(factory.core.log == ["disconnect", "connect", "networkChanged"])
    }

    @Test func aShutDownHostIsFreed() async throws {
        let factory = FakeFactory()
        weak var core: FakeCore?
        weak var closer: HostConnectionCloser?
        weak var sink: HostEventSink?
        do {
            let actor = HostActor(record: Fixture.record(), factory: factory, stores: stores)
            await actor.start()
            actor.sink.yield(.state(.live(weztermVersion: "v", codec: 45, via: "devhost", transport: "streamlocal", connectMs: 1)))
            await actor.show(viewer: ViewerID(), panes: [1])
            await actor.settle()
            await actor.shutdown()
            core = factory.core
            closer = actor.closer
            sink = actor.sink
        }
        factory.made.withLock { $0.removeAll() }
        // Tasks that ran on the actor may release it just after they finish.
        let deadline = ContinuousClock.now + .seconds(2)
        while core != nil || closer != nil || sink != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(core == nil)
        #expect(closer == nil)
        #expect(sink == nil)
    }

    @Test func shutdownFlushesTheLastBatch() async {
        await started()
        actor.sink.yield(.title(pane: 1, title: "last"))
        await actor.shutdown()
        #expect(stores.model.location(of: PaneRef(host: Fixture.host, pane: 1))?.pane.title == "last")
    }
}
