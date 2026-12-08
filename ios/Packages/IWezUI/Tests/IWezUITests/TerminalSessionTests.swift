import Foundation
import IWezInput
import IWezModel
import IWezRender
import Synchronization
import Testing
@testable import IWezUI

/// Records the calls the model makes into the core.
private final class TerminalTestCore: HostCore {
    let calls = Mutex<[String]>([])
    let sink: HostEventSink

    init(sink: HostEventSink) {
        self.sink = sink
    }

    var log: [String] { calls.withLock { $0 } }
    func record(_ call: String) { calls.withLock { $0.append(call) } }

    func connect() { record("connect") }
    func resume() {}
    func networkChanged() {}
    func disconnect() { sink.yield(.state(.closed)) }
    func markSeen(pane: UInt64) { record("markSeen \(pane)") }
    func requestImage(pane: UInt64, id: UInt64) { record("requestImage \(pane) \(id)") }
    func armInput(pane: UInt64, reason: String) { record("arm \(pane)") }
    func disarmInput(pane: UInt64, reason: String) { record("disarm \(pane)") }
    func disarmAllInput(reason: String) { record("disarm all") }
    func upload(_ data: Data, fileName: String, directory: String) async -> UploadOutcome { .failed(message: "test") }
    func forwardLoopback(
        ports: [UInt16], events: @escaping @Sendable (LoopbackForwardEvent) -> Void
    ) -> any LoopbackForwardHandle { NoLoopbackForward() }
    func listPlaces(program: String) async -> PlacesOutcome { .failed(message: "test") }
    func send(_ item: InputItem, pane: UInt64) -> Bool {
        record("send \(pane) \(item)")
        return true
    }
    func sendOnce(_ items: [InputItem], pane: UInt64) -> Bool {
        record("sendOnce \(pane) \(items)")
        return true
    }
    func perform(_ action: PaneAction) -> UInt64 {
        record("perform \(action)")
        return 1
    }
    func subscribe(pane: UInt64, lod: Lod, maxHz: Float) -> any PaneSubscriptionHandle {
        record("subscribe \(pane) \(maxHz)")
        return Subscription(pane: pane, core: self)
    }

    final class Subscription: PaneSubscriptionHandle {
        let pane: UInt64
        let core: TerminalTestCore

        init(pane: UInt64, core: TerminalTestCore) {
            self.pane = pane
            self.core = core
        }

        func update(lod: Lod, maxHz: Float) { core.record("update \(pane) \(maxHz)") }
        func fetchScrollback(beforeRow: Int64, count: UInt16) { core.record("scrollback \(pane) \(beforeRow) \(count)") }
        func cancel() { core.record("cancel \(pane)") }
    }
}

private final class TerminalTestCoreFactory: HostCoreFactory {
    let made = Mutex<[UUID: TerminalTestCore]>([:])

    func core(_ host: UUID) -> TerminalTestCore? { made.withLock { $0[host] } }

    func makeHost(config: HostConnectionConfig, events: HostEventSink) -> any HostCore {
        let core = TerminalTestCore(sink: events)
        made.withLock { $0[UUID(uuidString: config.hostID)!] = core }
        return core
    }

    func testConnection(config: HostConnectionConfig) async -> TestResult {
        .failed(stage: "test", reason: "not connected")
    }
}

/// PaneFrame v3 bytes (DESIGN §5): one row of plain text per entry of `lines`, from `top`.
private func frameBytes(pane: UInt64, seq: UInt32, full: Bool, top: Int64 = 0, lines: [String]) -> Data {
    var data = Data()
    func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    put(pane)
    put(seq)
    put(UInt8(full ? 1 : 0))
    put(UInt16(80))  // cols
    put(UInt16(lines.count))  // rows
    put(top)
    put(UInt16(0))  // cursor_x
    put(top)  // cursor_row
    put(UInt8(1))  // cursor_visible
    put(UInt8(0))  // cursor_shape
    put(UInt8(0))  // mode_bits
    put(UInt32(1))  // layout_epoch
    put(Int64(0))  // scrollback_top
    put(UInt64(0))  // input_serial
    put(UInt16(0))  // n_inval
    put(UInt16(lines.count))
    for (index, line) in lines.enumerated() {
        let text = Array(line.utf8)
        put(top + Int64(index))
        put(UInt8(0))
        put(UInt32(text.count))
        data.append(contentsOf: text)
        put(UInt16(text.isEmpty ? 0 : 1))
        if !text.isEmpty {
            put(UInt16(text.count))  // bytes
            put(UInt16(text.count))  // cols
            put(UInt32(0))
            put(UInt32(0))
            put(UInt32(0))
            put(UInt16(0))  // attrs
            put(UInt16(0))  // link
        }
    }
    return data
}

private let palette = PanePalette(
    fg: 0xFFFFFF, bg: 0x101010, cursorFg: 0, cursorBg: 0xFFFFFF, cursorBorder: 0xFFFFFF, selectionFg: 0,
    selectionBg: 0x444444, colors: Array(repeating: 0x123456, count: 256))

private func pane(_ id: UInt64, left: UInt16 = 0) -> MuxPane {
    MuxPane(paneID: id, title: "pane \(id)", cwd: nil, cols: 80, rows: 24, left: left, top: 0, isActive: true, isZoomed: false)
}

/// Waits until `condition` holds, polling every 10 ms. The 30 s bound only ends a wait whose
/// condition never comes true: a passing wait returns as soon as the condition holds, and a
/// loaded shared Mac can delay the actors' hops (and the 1.5 s viewed delay) by several seconds.
@MainActor
private func eventually(_ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

@MainActor
private final class TerminalHarness {
    let stores = IWezStores()
    let factory = TerminalTestCoreFactory()
    let registry = TerminalSnapshotRegistry()
    var actors: [UUID: HostActor] = [:]
    let first = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    let second = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!

    init() async {
        let records = [first, second].enumerated().map { index, id in
            HostRecord(id: id, alias: "host\(index)", sshHost: "h\(index).example", user: "alice", socketPath: "/tmp/sock")
        }
        stores.sync(records: records)
        for record in records {
            let actor = HostActor(record: record, factory: factory, stores: stores)
            actors[record.id] = actor
            await actor.start()
        }
        // Host A: workspace "w" with tab 10 = [1], tab 11 = [2 | 3]; host B: workspace "x" with [7].
        actors[first]!.sink.yield(.model(generation: 1, workspaces: [
            MuxWorkspace(name: "w", tabs: [
                MuxTab(tabID: 10, windowID: 1, title: "one", panes: [pane(1)]),
                MuxTab(tabID: 11, windowID: 1, title: "two", panes: [pane(2), pane(3, left: 100)]),
            ]),
        ]))
        actors[second]!.sink.yield(.model(generation: 1, workspaces: [
            MuxWorkspace(name: "x", tabs: [MuxTab(tabID: 20, windowID: 1, title: "seven", panes: [pane(7)])]),
        ]))
        _ = await eventually { self.stores.model.workspaces(host: self.first).count == 1 && self.stores.model.workspaces(host: self.second).count == 1 }
    }

    func ref(_ id: UInt64, host: UUID? = nil) -> PaneRef { PaneRef(host: host ?? first, pane: id) }

    func session(at pane: UInt64, tracker: ViewedTracker = ViewedTracker(), closedPaneDelay: Duration = .milliseconds(1200)) -> TerminalSession {
        TerminalSession(
            pane: ref(pane), stores: stores, hostActor: { [self] in self.actors[$0] }, registry: registry, tracker: tracker,
            closedPaneDelay: closedPaneDelay)
    }

    func subscriptions(_ host: UUID) async -> [UInt64: SubscriptionParams] {
        await actors[host]!.subscribedPanes()
    }

    func goLive(_ host: UUID) async {
        actors[host]!.sink.yield(.state(.live(weztermVersion: "test", codec: 45, via: "ssh", transport: "streamlocal", connectMs: 1)))
        _ = await eventually { self.stores.hosts.isLive(host) }
    }

    func goOffline(_ host: UUID) async {
        actors[host]!.sink.yield(.state(.offline(reason: "r", sinceUnixMs: 1, willRetry: true, tailscaleDown: false)))
        _ = await eventually { !self.stores.hosts.isLive(host) }
    }

    func inputController() -> TerminalInputController {
        TerminalInputController(stores: stores, hostActor: { [self] in self.actors[$0] })
    }

    /// The input calls (arm, disarm, send, sendOnce) the host's core received, in order.
    func inputLog(_ host: UUID? = nil) -> [String] {
        (factory.core(host ?? first)?.log ?? []).filter { $0.hasPrefix("arm ") || $0.hasPrefix("disarm") || $0.hasPrefix("send") }
    }

    /// Waits until every host call queued so far has run.
    func hostCallsDone() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            registry.enqueueHostCall { done.resume() }
        }
    }
}

@MainActor
@Suite struct TerminalSessionTests {
    @Test func showingAPaneSubscribesItAndItsNeighbours() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 2)
        session.appear()
        #expect(await eventually {
            await harness.subscriptions(harness.first) == [2: .viewed, 1: .neighbour, 3: .neighbour]
        })
        session.disappear()
        #expect(await eventually { await harness.subscriptions(harness.first).isEmpty })
    }

    @Test func pagingFollowsTheTabMajorSequenceWithAStrongerHapticAcrossTabs() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 1)
        session.appear()
        #expect(session.page(.previous) == nil)
        #expect(session.page(.next) == .boundary)
        #expect(session.current == harness.ref(2))
        #expect(session.page(.next) == .pane)
        #expect(session.current == harness.ref(3))
        #expect(session.page(.next) == nil)
        #expect(await eventually {
            await harness.subscriptions(harness.first) == [3: .viewed, 2: .neighbour]
        })
    }

    @Test func aPrefetchedNeighbourShowsRowsAsSoonAsItIsPagedTo() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 1)
        session.appear()
        #expect(await eventually { await harness.subscriptions(harness.first)[2] == .neighbour })
        let sink = harness.actors[harness.first]!.sink
        sink.yield(.palette(pane: 2, palette: palette))
        sink.yield(.frame(pane: 2, bytes: frameBytes(pane: 2, seq: 1, full: true, lines: ["neighbour", "$"])))
        #expect(await eventually { session.feed(for: harness.ref(2)).hasFrame })

        _ = session.page(.next)
        #expect(session.currentFeed.hasFrame)
        #expect(session.currentFeed.store.row(0)?.text == "neighbour")
        #expect(session.currentFeed.palette.bg == 0x101010)
    }

    @Test func theHeaderSwipeMovesToTheNextWorkspaceOnAnotherHost() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 3)
        session.appear()
        #expect(session.switchWorkspace(.previous) == nil)
        #expect(session.switchWorkspace(.next) == .boundary)
        #expect(session.current == harness.ref(7, host: harness.second))
        #expect(await eventually {
            let first = await harness.subscriptions(harness.first)
            let second = await harness.subscriptions(harness.second)
            return first.isEmpty && second == [7: .viewed]
        })
    }

    @Test func aReplacedHostActorGetsTheShownPane() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 1)
        session.appear()
        #expect(await eventually { await harness.subscriptions(harness.first)[1] == .viewed })

        let old = harness.actors[harness.first]!
        await old.shutdown()
        let record = HostRecord(id: harness.first, alias: "host0", sshHost: "h0.example", user: "alice", socketPath: "/tmp/sock")
        let replacement = HostActor(record: record, factory: harness.factory, stores: harness.stores)
        harness.actors[harness.first] = replacement
        await replacement.start()
        session.hostActorChanged()
        #expect(await eventually { await replacement.subscribedPanes()[1] == .viewed })

        replacement.sink.yield(.frame(pane: 1, bytes: frameBytes(pane: 1, seq: 1, full: true, lines: ["after"])))
        #expect(await eventually { session.currentFeed.store.row(0)?.text == "after" })
    }

    @Test func aScreenLeavingAfterItsReplacementAppearedLeavesTheNewPaneShown() async {
        let harness = await TerminalHarness()
        let old = harness.session(at: 1)
        old.appear()
        #expect(await eventually { await harness.subscriptions(harness.first)[1] == .viewed })
        // A palette jump builds a new screen, which appears before the old one disappears.
        let new = harness.session(at: 2)
        new.appear()
        old.disappear()
        #expect(await eventually {
            await harness.subscriptions(harness.first) == [2: .viewed, 1: .neighbour, 3: .neighbour]
        })
        // Both screens used pane 2's feed; the new screen still receives it.
        harness.actors[harness.first]!.sink.yield(.frame(pane: 2, bytes: frameBytes(pane: 2, seq: 1, full: true, lines: ["still here"])))
        #expect(await eventually { new.currentFeed.store.row(0)?.text == "still here" })
    }

    @Test func aClosedPaneFollowUpOnTheLeavingScreenLeavesTheNewPaneShown() async {
        let harness = await TerminalHarness()
        let old = harness.session(at: 2, closedPaneDelay: .milliseconds(20))
        old.appear()
        _ = old.currentFeed
        #expect(await eventually { await harness.subscriptions(harness.first)[2] == .viewed })
        // A palette jump builds a new screen, which appears before the old one disappears; the old
        // screen's pane closes in between, so its closed-pane follow-up runs while it is leaving.
        let new = harness.session(at: 1)
        new.appear()
        harness.actors[harness.first]!.sink.yield(.paneGone(pane: 2))
        #expect(await eventually { old.current == harness.ref(3) })
        old.disappear()
        await harness.hostCallsDone()
        #expect(await harness.subscriptions(harness.first)[1] == .viewed)
        #expect(new.current == harness.ref(1))
    }

    @Test func viewingThePaneMarksItSeen() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 1, tracker: ViewedTracker(dwell: .zero))
        session.appear()
        #expect(await eventually { harness.factory.core(harness.first)?.log.contains("markSeen 1") == true })
    }

    @Test func aPaneCoveredByASheetIsNotViewed() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 1, tracker: ViewedTracker(dwell: .zero))
        session.setCovered(.palette, true)
        session.appear()
        #expect(await eventually { await harness.subscriptions(harness.first)[1] == .viewed })
        try? await Task.sleep(for: .milliseconds(50))
        await harness.hostCallsDone()
        #expect(harness.factory.core(harness.first)?.log.contains("markSeen 1") == false)
        session.setCovered(.palette, false)
        #expect(await eventually { harness.factory.core(harness.first)?.log.contains("markSeen 1") == true })
    }

    /// The workspace overview covers the whole screen: a mark arriving for the screen's pane while
    /// it is up stays for the overview's cards and the Board (§4.7, §7.8), also after the palette
    /// opened and closed over it; the pane counts as viewed again once the overview goes.
    @Test func aMarkArrivingUnderTheWorkspaceOverviewStays() async {
        let harness = await TerminalHarness()
        let core = harness.factory.core(harness.first)!
        let seenCount = { core.log.filter { $0 == "markSeen 1" }.count }
        let session = harness.session(at: 1, tracker: ViewedTracker(dwell: .zero))
        session.appear()
        #expect(await eventually { seenCount() == 1 })

        let overview = WorkspaceOverviewModel(
            session: session, stores: harness.stores, hostActor: { [harness] in harness.actors[$0] }, registry: harness.registry)
        overview.appear()
        session.setCovered(.palette, true)
        session.setCovered(.palette, false)
        await harness.hostCallsDone()
        harness.actors[harness.first]!.sink.yield(
            .activity(PaneActivity(pane: 1, bell: true, notification: nil, progress: .none, newOutput: true)))
        #expect(await eventually { harness.stores.activity.marks(for: harness.ref(1)).bell })
        #expect(seenCount() == 1)

        overview.disappear()
        #expect(await eventually { seenCount() == 2 })
    }

    @Test func aClosedPanePagesToItsNeighbour() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 2, closedPaneDelay: .milliseconds(20))
        session.appear()
        _ = session.currentFeed
        #expect(await eventually { await harness.subscriptions(harness.first)[2] == .viewed })
        harness.actors[harness.first]!.sink.yield(.paneGone(pane: 2))
        #expect(await eventually { session.current == harness.ref(3) })
        #expect(session.lastPageDirection == .next)
        #expect(!session.wantsDismiss)
    }

    @Test func aPaneClosingWithItsNeighbourPagesToTheNearestOpenPane() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 2, closedPaneDelay: .milliseconds(20))
        session.appear()
        #expect(await eventually { await harness.subscriptions(harness.first)[2] == .viewed })
        // The desktop closes tab 11 ([2 | 3]): both panes go in one model update.
        let sink = harness.actors[harness.first]!.sink
        sink.yield(.paneGone(pane: 2))
        sink.yield(.paneGone(pane: 3))
        sink.yield(.model(generation: 2, workspaces: [
            MuxWorkspace(name: "w", tabs: [MuxTab(tabID: 10, windowID: 1, title: "one", panes: [pane(1)])]),
        ]))
        #expect(await eventually { session.current == harness.ref(1) })
        #expect(session.lastPageDirection == .previous)
        #expect(!session.wantsDismiss)
        #expect(await eventually { await harness.subscriptions(harness.first) == [1: .viewed] })
    }

    @Test func aPaneClosingWithEveryOtherPaneGoesBack() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 2, closedPaneDelay: .milliseconds(20))
        session.appear()
        #expect(await eventually { await harness.subscriptions(harness.first)[2] == .viewed })
        let sink = harness.actors[harness.first]!.sink
        for id: UInt64 in [1, 2, 3] { sink.yield(.paneGone(pane: id)) }
        sink.yield(.model(generation: 2, workspaces: []))
        #expect(await eventually { session.wantsDismiss })
        #expect(session.current == harness.ref(2))
    }

    @Test func aLostScrollbackReplyIsRequestedAgainAfterAFullFrameOrATimeout() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 1)
        session.appear()
        let feed = session.currentFeed
        let sink = harness.actors[harness.first]!.sink
        #expect(await eventually { await harness.subscriptions(harness.first)[1] == .viewed })
        sink.yield(.frame(pane: 1, bytes: frameBytes(pane: 1, seq: 1, full: true, top: 100, lines: ["a"])))
        #expect(await eventually { feed.store.seq == 1 })
        let core = harness.factory.core(harness.first)!
        func requests() -> Int { core.log.filter { $0 == "scrollback 1 100 50" }.count }
        feed.fetchScrollback(beforeRow: 100, count: 50)
        feed.fetchScrollback(beforeRow: 100, count: 50)
        #expect(await eventually { requests() == 1 })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(requests() == 1)
        // The reply was purged by a resubscribe; the new subscription starts with a FULL frame.
        sink.yield(.frame(pane: 1, bytes: frameBytes(pane: 1, seq: 2, full: true, top: 100, lines: ["b"])))
        #expect(await eventually { feed.store.seq == 2 })
        feed.fetchScrollback(beforeRow: 100, count: 50)
        #expect(await eventually { requests() == 2 })
        // Without a FULL frame, the same request waits for the retry interval.
        feed.fetchScrollback(beforeRow: 100, count: 50)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(requests() == 2)
        feed.scrollbackRetryInterval = .zero
        feed.fetchScrollback(beforeRow: 100, count: 50)
        #expect(await eventually { requests() == 3 })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(requests() == 3)
    }

    @Test func aClosedPaneWithoutNeighboursGoesBack() async {
        let harness = await TerminalHarness()
        let session = TerminalSession(
            pane: harness.ref(7, host: harness.second), stores: harness.stores,
            hostActor: { [harness] in harness.actors[$0] }, registry: harness.registry,
            closedPaneDelay: .milliseconds(20))
        session.appear()
        #expect(await eventually { await harness.subscriptions(harness.second)[7] == .viewed })
        harness.actors[harness.second]!.sink.yield(.paneGone(pane: 7))
        #expect(await eventually { session.wantsDismiss })
    }

    @Test func thePaneOnScreenKeepsItsLiveRowsForTheSnapshotCache() async throws {
        let harness = await TerminalHarness()
        let session = harness.session(at: 1)
        session.appear()
        #expect(await eventually { await harness.subscriptions(harness.first)[1] == .viewed })
        let sink = harness.actors[harness.first]!.sink
        sink.yield(.palette(pane: 1, palette: palette))
        sink.yield(.frame(pane: 1, bytes: frameBytes(pane: 1, seq: 1, full: true, lines: ["viewed"])))
        sink.yield(.frame(pane: 2, bytes: frameBytes(pane: 2, seq: 1, full: true, lines: ["neighbour"])))
        #expect(await eventually { harness.registry.rows(for: harness.ref(1)) != nil })
        let blob = try #require(harness.registry.rows(for: harness.ref(1)))
        #expect(try PaneRowStore(snapshot: blob).row(0)?.text == "viewed")
        #expect(harness.registry.rows(for: harness.ref(2)) == nil)
    }

    @Test func aColdStartShowsTheCachedRowsUntilTheFirstLiveFrame() async throws {
        let harness = await TerminalHarness()
        var cached = PaneRowStore()
        cached.apply(try PaneFrame(decoding: frameBytes(pane: 7, seq: 1, full: true, lines: ["from the cache"])))
        let ref = harness.ref(7, host: harness.second)
        harness.stores.restore(AppSnapshot(
            savedAt: Date(timeIntervalSinceNow: -180), hosts: [],
            panes: [AppSnapshot.Pane(pane: ref, palette: palette, rows: try cached.snapshot())]))
        let session = TerminalSession(
            pane: ref, stores: harness.stores, hostActor: { [harness] in harness.actors[$0] },
            registry: harness.registry)
        let feed = session.currentFeed
        #expect(feed.isRestored)
        #expect(feed.store.row(0)?.text == "from the cache")

        session.appear()
        #expect(await eventually { await harness.subscriptions(harness.second)[7] == .viewed })
        harness.actors[harness.second]!.sink.yield(.frame(pane: 7, bytes: frameBytes(pane: 7, seq: 2, full: true, lines: ["live"])))
        #expect(await eventually { !feed.isRestored })
        #expect(feed.store.row(0)?.text == "live")
    }

    /// §7.7 splits, §7.10: the focused split is the most recently viewed pane, whatever its place
    /// in the layout, so "the current pane" of the Board and the windows is the one in use.
    @Test func theFocusedSplitIsTheMostRecentlyViewedPane() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 2)
        session.appear()
        session.showSplits([harness.ref(2), harness.ref(3)])
        #expect(await eventually { harness.stores.recentPanes.panes.prefix(2) == [harness.ref(2), harness.ref(3)] })
        session.go(to: harness.ref(3))
        #expect(await eventually { harness.stores.recentPanes.panes.prefix(2) == [harness.ref(3), harness.ref(2)] })
    }

    /// §7.3: a tab page slides the new pane in from the side its direction names.
    @Test func aTabPageSetsItsDirectionForTheTransition() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 2)
        session.appear()
        #expect(session.pageTab(.previous) == .boundary)
        #expect(session.current == harness.ref(1))
        #expect(session.lastPageDirection == .previous)
        #expect(session.pageTab(.previous) == nil)
        #expect(session.pageTab(.next) == .boundary)
        #expect(session.current == harness.ref(2))
        #expect(session.lastPageDirection == .next)
    }

    /// §7.8, §4.7: while the app stays open, a screen whose scene is in the background has nothing
    /// on screen: its panes are not subscribed and their notifications show as banners.
    @Test func aScreenInABackgroundSceneSubscribesNothingAndHoldsBackNoBanner() async {
        let harness = await TerminalHarness()
        let session = harness.session(at: 1)
        session.appear()
        #expect(await eventually { await harness.subscriptions(harness.first) == [1: .viewed, 2: .neighbour] })
        session.setSceneVisible(false)
        #expect(await eventually { await harness.subscriptions(harness.first).isEmpty })
        harness.actors[harness.first]!.sink.yield(.alert(PaneAlert(
            pane: 1, tsMs: 1_000, kind: .notification(title: nil, body: "background window"))))
        #expect(await eventually { harness.stores.alerts.queue.map(\.body) == ["background window"] })
        session.setSceneVisible(true)
        #expect(await eventually { await harness.subscriptions(harness.first) == [1: .viewed, 2: .neighbour] })

        let hidden = TerminalSession(
            pane: harness.ref(7, host: harness.second), stores: harness.stores,
            hostActor: { [harness] in harness.actors[$0] }, registry: harness.registry)
        hidden.setSceneVisible(false)
        hidden.appear()
        await harness.hostCallsDone()
        #expect(await harness.subscriptions(harness.second).isEmpty, "a screen appearing in the background")
    }
}

@MainActor
@Suite struct TerminalSnapshotRegistryTests {
    private func store(pane: UInt64) throws -> PaneRowStore {
        var store = PaneRowStore()
        store.apply(try PaneFrame(decoding: frameBytes(pane: pane, seq: 1, full: true, lines: ["pane \(pane)"])))
        return store
    }

    @Test func keepsTheRowsOfTheMostRecentPanesOnly() throws {
        let registry = TerminalSnapshotRegistry()
        let host = UUID()
        for id in UInt64(1)...UInt64(AppSnapshot.paneLimit + 1) {
            registry.record(try store(pane: id), for: PaneRef(host: host, pane: id))
        }
        #expect(registry.rows(for: PaneRef(host: host, pane: 1)) == nil)
        let newest = try #require(registry.rows(for: PaneRef(host: host, pane: UInt64(AppSnapshot.paneLimit + 1))))
        #expect(try PaneRowStore(snapshot: newest).row(0)?.text == "pane \(AppSnapshot.paneLimit + 1)")
    }

    @Test func ignoresStoresWithoutRowsAndForgetsClosedPanes() throws {
        let registry = TerminalSnapshotRegistry()
        let ref = PaneRef(host: UUID(), pane: 4)
        registry.record(PaneRowStore(), for: ref)
        #expect(registry.rows(for: ref) == nil)
        registry.record(try store(pane: 4), for: ref)
        #expect(registry.rows(for: ref) != nil)
        registry.forget(ref)
        #expect(registry.rows(for: ref) == nil)
    }
}

/// §6.6 arming, sending, key row, paste and composer through `TerminalInputController`, against
/// the host's `HostCommands` and a recording core.
@MainActor
@Suite struct TerminalInputControllerTests {
    private let a = InputItem.key(.character("a"), [])
    private let enter = InputItem.key(.enter, [])
    /// Keyboard frame heights: an iPad's soft keyboard with the accessory bar, and a hardware
    /// keyboard's input-assistant strip.
    private let softKeyboard: CGFloat = 346
    private let assistantStrip: CGFloat = 55

    /// A live host, the scene in the foreground, pane `pane` on screen.
    private func ready(_ harness: TerminalHarness, pane: UInt64 = 1) async -> TerminalInputController {
        await harness.goLive(harness.first)
        let input = harness.inputController()
        input.setSceneForeground(true)
        input.show(pane: harness.ref(pane))
        return input
    }

    @Test func theSoftKeyboardArmsTheFocusedPaneAndKeysGoOutInOrder() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        input.input([a])
        #expect(harness.inputLog().isEmpty, "browsing sends nothing")

        input.setTerminalFocused(true)
        input.setKeyboardFrameHeight(softKeyboard)
        input.input([a, enter])
        input.input([.paste("xyz")])
        input.setKeyboardFrameHeight(0)
        input.input([a])
        #expect(harness.inputLog() == [
            "arm 1", "send 1 \(a)", "send 1 \(enter)", "send 1 \(InputItem.paste("xyz"))", "disarm 1",
        ])
    }

    @Test func aKeyboardRaisedForAnotherFieldDoesNotArm() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        input.setKeyboardFrameHeight(softKeyboard)
        input.input([a])
        #expect(input.armedPane == nil)
        #expect(harness.inputLog().isEmpty)
    }

    @Test func theDockedAccessoryBarArmsWithoutTheKeyboardAndHidesForAHardwareKeyboard() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        input.setAccessoryBarRequested(true)
        #expect(input.isAccessoryBarDocked)
        #expect(input.armedPane == harness.ref(1))
        input.setHardwareKeyboardAttached(true)
        #expect(!input.isAccessoryBarDocked)
        #expect(harness.inputLog() == ["arm 1", "disarm 1"])
    }

    @Test func theFirstHardwareKeyArmsAndIsSentAndAPageNeedsAFreshKey() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        input.setHardwareKeyboardAttached(true)
        input.setTerminalFocused(true)
        #expect(input.armedPane == nil)
        input.hardwareKeyPressed()
        input.input([a])
        input.show(pane: harness.ref(2))
        input.input([a])
        input.hardwareKeyPressed()
        input.input([enter])
        #expect(harness.inputLog() == ["arm 1", "send 1 \(a)", "disarm 1", "arm 2", "send 2 \(enter)"])
    }

    /// A hardware keyboard the system reports late and then not at all, with keyboard frames coming
    /// and going between presses: every press is sent under one grant, and only the terminal
    /// losing focus disarms.
    @Test func hardwareKeysStayArmedWhileReportsAndKeyboardFramesChange() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        let backspace = InputItem.key(.backspace, [])
        input.setTerminalFocused(true)
        input.setKeyboardFrameHeight(assistantStrip)
        input.hardwareKeyPressed()
        input.input([a])
        input.setKeyboardFrameHeight(0)
        input.setKeyboardFrameHeight(assistantStrip)
        input.setHardwareKeyboardAttached(true)
        input.hardwareKeyPressed()
        input.input([a])
        input.setHardwareKeyboardAttached(false)
        input.setKeyboardFrameHeight(0)
        input.hardwareKeyPressed()
        input.input([backspace])
        input.setKeyboardFrameHeight(assistantStrip)
        input.hardwareKeyPressed()
        input.input([enter])
        #expect(input.isHardwareKeyboardAttached)
        #expect(!input.isSoftKeyboardUp, "the frame over a hardware keyboard is not the soft keyboard")
        input.setTerminalFocused(false)
        #expect(harness.inputLog() == [
            "arm 1", "send 1 \(a)", "send 1 \(a)", "send 1 \(backspace)", "send 1 \(enter)", "disarm 1",
        ])
    }

    /// iPadOS and the simulator can show the soft keyboard's keys while a hardware keyboard is
    /// reported: that frame arms input like any soft keyboard, the input-assistant strip does not
    /// (§6.6, §7.3).
    @Test func aSoftKeyboardBesideAHardwareKeyboardArmsButItsAssistantStripDoesNot() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        input.setHardwareKeyboardAttached(true)
        input.setTerminalFocused(true)
        input.setKeyboardFrameHeight(TerminalInputController.softKeyboardMinimumHeight - 1)
        #expect(!input.isSoftKeyboardUp)
        #expect(input.chipText == nil)
        input.setKeyboardFrameHeight(TerminalInputController.softKeyboardMinimumHeight)
        #expect(input.isSoftKeyboardUp)
        #expect(input.chipText?.hasPrefix("⌨︎ typing into") == true)
        input.input([a])
        input.setKeyboardFrameHeight(assistantStrip)
        input.input([a])
        #expect(harness.inputLog() == ["arm 1", "send 1 \(a)", "disarm 1"])
    }

    /// No keyboard is ever reported (the `hardwareKeyboard NO` launch option): the keyboard frame
    /// going down disarms, and the next hardware press arms again and is sent.
    @Test func aHardwarePressArmsWithoutAKeyboardReport() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        input.setTerminalFocused(true)
        input.setKeyboardFrameHeight(assistantStrip)
        input.setKeyboardFrameHeight(0)
        input.input([a])
        input.hardwareKeyPressed()
        input.input([enter])
        input.setKeyboardFrameHeight(assistantStrip)
        input.setKeyboardFrameHeight(0)
        input.hardwareKeyPressed()
        input.input([a])
        #expect(input.isHardwareKeyboardAttached)
        #expect(harness.inputLog() == ["arm 1", "disarm 1", "arm 1", "send 1 \(enter)", "send 1 \(a)"])
    }

    @Test func aPageMovesTheGrantAndTheScreenLeavingDropsIt() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        input.setTerminalFocused(true)
        input.setKeyboardFrameHeight(softKeyboard)
        input.show(pane: harness.ref(3))
        input.input([a])
        input.show(pane: nil)
        input.input([a])
        #expect(harness.inputLog() == ["arm 1", "disarm 1", "arm 3", "send 3 \(a)", "disarm 3"])
    }

    @Test func theSceneLeavingTheForegroundDisarmsUntilItReturns() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        input.setTerminalFocused(true)
        input.setKeyboardFrameHeight(softKeyboard)
        input.setSceneForeground(false)
        input.input([a])
        input.setSceneForeground(true)
        input.input([enter])
        #expect(harness.inputLog() == ["arm 1", "disarm 1", "arm 1", "send 1 \(enter)"])
    }

    @Test func nothingIsSentWhileTheHostIsNotLive() async {
        let harness = await TerminalHarness()
        let input = harness.inputController()
        input.setSceneForeground(true)
        input.show(pane: harness.ref(1))
        input.setTerminalFocused(true)
        input.setKeyboardFrameHeight(softKeyboard)
        input.input([a])
        input.keyRowTapped(.enter)
        input.paste("text")
        #expect(input.chipText == TerminalInputText.notLiveChip)
        #expect(harness.inputLog().isEmpty)

        await harness.goLive(harness.first)
        input.refreshLive()
        input.input([a])
        await harness.goOffline(harness.first)
        input.refreshLive()
        input.input([enter])
        #expect(harness.inputLog() == ["arm 1", "send 1 \(a)", "disarm 1"])
    }

    @Test func aKeyRowTapTakesAOneShotGrantUnlessInputIsArmed() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        let mapped = KeyMapping(chord: KeyChord(key: .escape), bytes: Data([0x1B, 0x1B]), label: "double escape")
        input.keyMappings = [mapped]
        input.keyRowTapped(.digit1)
        #expect(input.armedPane == nil, "a tap never arms")
        input.setAccessoryBarRequested(true)
        input.keyRowTapped(.enter)
        input.keyRowTapped(.escape)
        #expect(harness.inputLog() == [
            "sendOnce 1 \([InputItem.key(.character("1"), [])])", "arm 1", "send 1 \(enter)",
            "send 1 \(InputItem.write(Data([0x1B, 0x1B])))",
        ])

        input.keyRowTapped(.composer)
        #expect(input.composerPane == harness.ref(1))
    }

    @Test func aLongPasteWaitsForConfirmation() async throws {
        let harness = await TerminalHarness()
        let input = await ready(harness, pane: 2)
        let five = "1\n2\n3\n4\n5\n"
        let six = "1\n2\n3\n4\n5\n6"
        input.paste(five)
        #expect(input.pendingPaste == nil)

        input.paste(six)
        let pending = try #require(input.pendingPaste)
        let tab = try #require(harness.stores.model.location(of: harness.ref(2))?.tab.name)
        #expect(pending.title == "Paste 6 lines into \(tab)?")
        input.cancelPaste()
        #expect(harness.inputLog() == ["sendOnce 2 \([InputItem.paste(five)])"])

        input.setAccessoryBarRequested(true)
        input.paste(String(repeating: "x", count: PasteGuard.maximumBytes + 1))
        let long = try #require(input.pendingPaste)
        #expect(long.title.hasPrefix("Paste 2.0 KB"))
        input.confirmPaste(long)
        #expect(input.pendingPaste == nil)
        #expect(harness.inputLog().suffix(2) == ["arm 2", "send 2 \(InputItem.paste(long.text))"])
    }

    /// A confirmed paste that cannot go out says so: the host stopped being live while the
    /// question was up (§4.6), so nothing is sent.
    @Test func aConfirmedPasteReportsWhetherItWentOut() async throws {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        let text = String(repeating: "x", count: PasteGuard.maximumBytes + 1)
        input.paste(text)
        #expect(input.confirmPaste(try #require(input.pendingPaste)))
        input.paste(text)
        let pending = try #require(input.pendingPaste)
        await harness.goOffline(harness.first)
        #expect(!input.confirmPaste(pending))
        #expect(harness.inputLog() == ["sendOnce 1 \([InputItem.paste(text)])"])
    }

    /// §6.6: the key row shows once the pane has been on screen for 0.5 s. The pane is not on
    /// screen while the app is in the background or the device is locked, so each return waits
    /// the 0.5 s again.
    @Test func theKeyRowWaitsHalfASecondAgainAfterTheBackgroundOrALock() async throws {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        let shown = { input.isKeyRowShown(visibility: .everyPane, foreground: true, unlocked: true) }
        let wait = KeyRowTapGate.minimumTimeOnScreen + .milliseconds(150)
        #expect(!shown())
        try await Task.sleep(for: wait)
        #expect(shown())

        input.setSceneForeground(false)
        input.setSceneForeground(true)
        #expect(!shown(), "back in the foreground")
        try await Task.sleep(for: wait)
        #expect(shown())

        input.deviceUnlocked()
        #expect(!shown(), "after an unlock")
        try await Task.sleep(for: wait)
        #expect(shown())

        input.setSceneForeground(true)
        #expect(shown(), "a foreground report while in the foreground changes nothing")
    }

    @Test func theComposerSendsUnderAOneShotGrantEvenWhileArmed() async {
        let harness = await TerminalHarness()
        let input = await ready(harness)
        input.setAccessoryBarRequested(true)
        input.openComposer()
        let pane = harness.ref(1)
        #expect(input.composerPane == pane)
        let items: [InputItem] = [.paste("hello"), enter]
        #expect(input.sendOnce(items, to: pane))
        #expect(harness.inputLog() == ["arm 1", "sendOnce 1 \(items)"])

        await harness.goOffline(harness.first)
        #expect(!input.sendOnce(items, to: pane))
    }

    @Test func leavingAPaneKeepsAnotherScreensGrantOnTheSameHost() async {
        let harness = await TerminalHarness()
        let first = await ready(harness, pane: 1)
        first.setAccessoryBarRequested(true)
        let second = harness.inputController()
        second.setSceneForeground(true)
        second.show(pane: harness.ref(2))
        second.setAccessoryBarRequested(true)
        first.show(pane: nil)
        second.input([a])
        #expect(harness.inputLog() == ["arm 1", "arm 2", "disarm 1", "send 2 \(a)"])
        #expect(Array(harness.actors[harness.first]!.commands.armedPanes.keys) == [2])
    }

    /// Two windows on one pane (§7.7): the last to arm types into it; the other stops, says so in
    /// its chip, and takes the pane back when the user types into it.
    @Test func anotherWindowArmingThePaneStopsThisOneUntilItsUserTypesAgain() async {
        let harness = await TerminalHarness()
        let first = await ready(harness, pane: 1)
        first.setAccessoryBarRequested(true)
        let second = harness.inputController()
        second.setSceneForeground(true)
        second.show(pane: harness.ref(1))
        second.setAccessoryBarRequested(true)
        #expect(await eventually { first.armedPane == nil })
        #expect(first.chipText == TerminalInputText.claimedElsewhereChip)
        #expect(second.armedPane == harness.ref(1))
        second.input([a])

        first.input([enter])
        #expect(first.armedPane == harness.ref(1))
        #expect(await eventually { second.armedPane == nil })
        #expect(harness.inputLog() == [
            "arm 1", "disarm 1", "arm 1", "send 1 \(a)", "disarm 1", "arm 1", "send 1 \(enter)",
        ])
    }

    /// §7.7: a key-row tap in a window that had the pane armed until another window claimed it
    /// claims it back before it sends, so it never types between the other window's keys.
    @Test func aKeyRowTapTakesThePaneBackFromTheWindowThatClaimedIt() async {
        let harness = await TerminalHarness()
        let commands = harness.actors[harness.first]!.commands
        let tapping = await ready(harness, pane: 1)
        tapping.setAccessoryBarRequested(true)
        let other = harness.inputController()
        other.setSceneForeground(true)
        other.show(pane: harness.ref(1))
        other.setAccessoryBarRequested(true)
        #expect(await eventually { tapping.armedPane == nil })

        tapping.keyRowTapped(.digit1)
        let one = InputItem.key(.character("1"), [])
        #expect(tapping.armedPane == harness.ref(1))
        #expect(commands.holder(of: 1) == tapping.holder)
        #expect(await eventually { other.chipText == TerminalInputText.claimedElsewhereChip })
        #expect(!commands.send(a, pane: 1, holder: other.holder))
        #expect(harness.inputLog() == ["arm 1", "disarm 1", "arm 1", "disarm 1", "arm 1", "sendOnce 1 \([one])"])
    }

    /// §7.7: a window that never armed a pane sends nothing into it while another window types
    /// into it, and the typing window keeps it; an unlocked pane takes the one-shot as before.
    @Test func aOneShotSendToAPaneAnotherWindowHoldsIsRefused() async {
        let harness = await TerminalHarness()
        let commands = harness.actors[harness.first]!.commands
        let typing = await ready(harness, pane: 1)
        typing.setAccessoryBarRequested(true)
        let other = harness.inputController()
        other.setSceneForeground(true)
        other.show(pane: harness.ref(1))
        let items: [InputItem] = [.paste("hello"), enter]

        other.keyRowTapped(.enter)
        #expect(!other.sendOnce(items, to: harness.ref(1)))
        #expect(other.sendOnce(items, to: harness.ref(2)))
        typing.input([a])
        #expect(commands.holder(of: 1) == typing.holder)
        #expect(typing.armedPane == harness.ref(1))
        #expect(harness.inputLog() == ["arm 1", "sendOnce 2 \(items)", "send 1 \(a)"])
    }

    /// §7.7: the composer takes the terminal's focus, which disarms its pane; its Send still takes
    /// the pane back from the window that claimed it, when the composer opened on the pane this
    /// window typed into, and holds the lock for that send only: the other window then has it back.
    @Test func theComposerSendTakesBackThePaneItOpenedForWhileArmed() async {
        let harness = await TerminalHarness()
        let commands = harness.actors[harness.first]!.commands
        let composing = await ready(harness, pane: 1)
        composing.setTerminalFocused(true)
        composing.setKeyboardFrameHeight(softKeyboard)
        let other = harness.inputController()
        other.setSceneForeground(true)
        other.show(pane: harness.ref(1))
        other.setAccessoryBarRequested(true)
        #expect(await eventually { composing.armedPane == nil })

        composing.openComposer()
        composing.setTerminalFocused(false)
        let items: [InputItem] = [.paste("hello"), enter]
        #expect(composing.sendOnce(items, to: harness.ref(1)))
        #expect(commands.holder(of: 1) == nil)
        #expect(await eventually { commands.holder(of: 1) == other.holder })
        #expect(other.armedPane == harness.ref(1))
        #expect(other.chipText != TerminalInputText.claimedElsewhereChip)
        #expect(harness.inputLog() == [
            "arm 1", "disarm 1", "arm 1", "disarm 1", "arm 1", "sendOnce 1 \(items)", "disarm 1", "arm 1",
        ])

        // Opened while input was not armed here, the composer sends nothing into a held pane.
        composing.composerPane = nil
        other.input([a])
        composing.openComposer()
        #expect(!composing.sendOnce(items, to: harness.ref(1)))
        #expect(commands.holder(of: 1) == other.holder)
    }

    /// §7.7: a window that lost its pane to another window takes it back once that window lets go
    /// of it, while input is still armed for the pane here: its chip and keys follow at once.
    @Test func aWindowTakesItsPaneBackWhenTheWindowThatClaimedItLetsGo() async {
        let harness = await TerminalHarness()
        let commands = harness.actors[harness.first]!.commands
        let first = await ready(harness, pane: 1)
        first.setAccessoryBarRequested(true)
        let second = harness.inputController()
        second.setSceneForeground(true)
        second.show(pane: harness.ref(1))
        second.setAccessoryBarRequested(true)
        #expect(await eventually { first.chipText == TerminalInputText.claimedElsewhereChip })

        second.show(pane: harness.ref(2))
        #expect(await eventually { first.armedPane == harness.ref(1) })
        #expect(commands.holder(of: 1) == first.holder)
        #expect(first.chipText != TerminalInputText.claimedElsewhereChip)
        first.input([a])
        #expect(harness.inputLog() == [
            "arm 1", "disarm 1", "arm 1", "disarm 1", "arm 2", "arm 1", "send 1 \(a)",
        ])
    }
}

/// §6.6: with a hardware keyboard the terminal takes focus by itself only while the user types
/// nowhere else, so keys meant for another field never reach the pane.
@Suite struct HardwareKeyboardAutoFocusTests {
    private func focus(
        attached: Bool = true, inWindow: Bool = true, focused: Bool = false, presentation: Bool = false,
        otherField: Bool = false, covered: Bool = false
    ) -> HardwareKeyboardAutoFocus {
        HardwareKeyboardAutoFocus(
            hardwareKeyboardAttached: attached, terminalInWindow: inWindow, terminalFocused: focused,
            presentationShown: presentation, otherTextInputFocused: otherField, coveredByAppLock: covered)
    }

    /// The composer or the jump palette is up with its field focused, a presentation has no field
    /// focused yet, or the iPad sidebar's host setup has a field focused: a keyboard reported then
    /// (docking, a Bluetooth reconnect, the first key press), or the app lock lifting, leaves the
    /// focus where it is.
    @Test func aKeyboardReportedWhileTheUserTypesElsewhereLeavesTheFocusAlone() {
        for occasion in [HardwareKeyboardAutoFocus.Occasion.keyboardAttached, .terminalAppeared, .appLockLifted] {
            #expect(!focus(presentation: true, otherField: true).takesFocus(on: occasion))
            #expect(!focus(presentation: true).takesFocus(on: occasion))
            #expect(!focus(otherField: true).takesFocus(on: occasion))
        }
    }

    @Test func withNothingElseToTypeIntoTheTerminalTakesFocus() {
        #expect(focus().takesFocus(on: .keyboardAttached))
        #expect(focus().takesFocus(on: .terminalAppeared))
        #expect(focus().takesFocus(on: .appLockLifted))
        #expect(!focus(focused: true).takesFocus(on: .keyboardAttached))
        #expect(!focus(attached: false).takesFocus(on: .terminalAppeared))
        #expect(!focus(inWindow: false).takesFocus(on: .keyboardAttached))
    }

    /// §6.3: under the app lock's cover the mounted terminal must not take the keyboard, or Cmd+C
    /// and Cmd+V would act on a locked app; nothing that asks overrides it.
    @Test func underTheAppLockCoverTheTerminalNeverTakesFocus() {
        let occasions: [HardwareKeyboardAutoFocus.Occasion] = [
            .keyboardAttached, .terminalAppeared, .ownPresentationClosed, .appLockLifted,
        ]
        for occasion in occasions {
            #expect(!focus(covered: true).takesFocus(on: occasion))
            #expect(!focus(presentation: true, covered: true).takesFocus(on: occasion))
        }
    }

    /// The paste question, the composer and the copy sheet give the terminal focus back while they
    /// animate away, unless another field has it.
    @Test func theTerminalsOwnPresentationGivesFocusBackAsItCloses() {
        #expect(focus(presentation: true).takesFocus(on: .ownPresentationClosed))
        #expect(!focus(presentation: true, otherField: true).takesFocus(on: .ownPresentationClosed))
        #expect(!focus(attached: false).takesFocus(on: .ownPresentationClosed))
    }
}

@Suite struct TerminalInputTextTests {
    @Test func theChipNamesHostWorkspaceAndTab() {
        #expect(TerminalInputText.chip(host: "mac", workspace: "app", tab: "tests") == "⌨︎ typing into mac › app › tests")
        #expect(TerminalInputText.chip(host: "mac", workspace: nil, tab: nil) == "⌨︎ typing into mac")
    }

    @Test func pasteLinesIgnoreAFinalLineBreak() {
        #expect(PasteGuard.lineCount("a\nb\n") == 2)
        #expect(PasteGuard.lineCount("a\nb\n\n") == 3)
        #expect(PasteGuard.lineCount("") == 1)
        #expect(TerminalInputText.pastePreview("1\n2\n3\n4") == "1\n2\n3\n…")
        #expect(TerminalInputText.pastePreview("1\n2\n3\n") == "1\n2\n3")
    }

    @Test func fontStepsGoToTheNextWholePointWithinThePinchLimits() {
        #expect(TerminalZoom.steppedFontSize(8.4, larger: true) == 9)
        #expect(TerminalZoom.steppedFontSize(8.4, larger: false) == 8)
        #expect(TerminalZoom.steppedFontSize(12, larger: true) == 13)
        #expect(TerminalZoom.steppedFontSize(12, larger: false) == 11)
        #expect(TerminalZoom.steppedFontSize(TerminalZoom.maximumFontSize, larger: true) == TerminalZoom.maximumFontSize)
        #expect(TerminalZoom.steppedFontSize(TerminalZoom.minimumFontSize, larger: false) == TerminalZoom.minimumFontSize)
    }
}

/// Real splits on iPad (§7.7): every split is shown, focus is local.
@MainActor
@Suite struct TerminalSplitSessionTests {
    @Test func everySplitStreamsAndATapOnAnotherMovesFocusAndInputLocally() async {
        let harness = await TerminalHarness()
        await harness.goLive(harness.first)
        let session = harness.session(at: 2)
        session.appear()
        session.showSplits([harness.ref(2), harness.ref(3)])
        #expect(session.shownPanes == [harness.ref(2), harness.ref(3)])
        #expect(await eventually {
            await harness.subscriptions(harness.first) == [2: .viewed, 3: .viewed, 1: .neighbour]
        })

        let input = harness.inputController()
        input.setSceneForeground(true)
        input.show(pane: session.current)
        input.setTerminalFocused(true)
        input.setKeyboardFrameHeight(346)
        // A tap on the other split: the screen focuses it and shows it to its input controller.
        session.go(to: harness.ref(3))
        input.show(pane: session.current)
        input.input([.key(.character("a"), [])])

        #expect(input.armedPane == harness.ref(3))
        #expect(harness.inputLog() == ["arm 2", "disarm 2", "arm 3", "send 3 \(InputItem.key(.character("a"), []))"])
        #expect(harness.factory.core(harness.first)?.log.contains { $0.hasPrefix("perform") } == false, "never SetFocusedPane")
        #expect(session.shownPanes == [harness.ref(2), harness.ref(3)])
        #expect(await eventually {
            await harness.subscriptions(harness.first) == [2: .viewed, 3: .viewed, 1: .neighbour]
        })

        // Leaving the splits (the tab no longer fits) shows the focused pane alone.
        session.showSplits([])
        #expect(await eventually {
            await harness.subscriptions(harness.first) == [3: .viewed, 2: .neighbour]
        })
    }
}
