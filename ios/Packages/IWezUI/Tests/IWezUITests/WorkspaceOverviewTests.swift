import CoreGraphics
import Foundation
import IWezModel
import IWezRender
import Synchronization
import Testing
@testable import IWezUI

/// Records the calls the model makes into the core.
private final class OverviewTestCore: HostCore {
    let calls = Mutex<[String]>([])
    let sink: HostEventSink

    init(sink: HostEventSink) {
        self.sink = sink
    }

    var log: [String] { calls.withLock { $0 } }
    func record(_ call: String) { calls.withLock { $0.append(call) } }

    func connect() {}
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
        record("send \(pane)")
        return true
    }
    func sendOnce(_ items: [InputItem], pane: UInt64) -> Bool {
        record("sendOnce \(pane)")
        return true
    }
    func perform(_ action: PaneAction) -> UInt64 {
        record("perform \(action)")
        return 1
    }
    func subscribe(pane: UInt64, lod: Lod, maxHz: Float) -> any PaneSubscriptionHandle {
        Subscription()
    }

    final class Subscription: PaneSubscriptionHandle {
        func update(lod: Lod, maxHz: Float) {}
        func fetchScrollback(beforeRow: Int64, count: UInt16) {}
        func cancel() {}
    }
}

private final class OverviewTestCoreFactory: HostCoreFactory {
    let made = Mutex<[UUID: OverviewTestCore]>([:])

    func core(_ host: UUID) -> OverviewTestCore? { made.withLock { $0[host] } }

    func makeHost(config: HostConnectionConfig, events: HostEventSink) -> any HostCore {
        let core = OverviewTestCore(sink: events)
        made.withLock { $0[UUID(uuidString: config.hostID)!] = core }
        return core
    }

    func testConnection(config: HostConnectionConfig) async -> TestResult {
        .failed(stage: "test", reason: "not connected")
    }
}

/// Waits (up to 3 s) until `condition` holds.
@MainActor
private func eventually(_ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(3)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// One host with workspace `w` (tab 10 = [1], tab 11 = [2 | 3], the mux listing 3 before 2) and
/// workspace `v` (tab 20 = [5]).
@MainActor
private final class OverviewHarness {
    let stores = IWezStores()
    let factory = OverviewTestCoreFactory()
    let registry = TerminalSnapshotRegistry()
    var actor: HostActor!
    let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000C3")!

    init() async {
        let record = HostRecord(id: host, alias: "mac", sshHost: "h.example", user: "alice", socketPath: "/tmp/sock")
        stores.sync(records: [record])
        actor = HostActor(record: record, factory: factory, stores: stores)
        await actor.start()
        actor.sink.yield(.model(generation: 1, workspaces: [
            MuxWorkspace(name: "w", tabs: [
                MuxTab(tabID: 10, windowID: 1, title: "one", panes: [Self.pane(1)]),
                MuxTab(tabID: 11, windowID: 1, title: "two", panes: [Self.pane(3, left: 81), Self.pane(2)]),
            ]),
            MuxWorkspace(name: "v", tabs: [MuxTab(tabID: 20, windowID: 1, title: "five", panes: [Self.pane(5)])]),
        ]))
        _ = await eventually { self.stores.model.workspaces(host: self.host).count == 2 }
    }

    private static func pane(_ id: UInt64, left: UInt16 = 0) -> MuxPane {
        MuxPane(paneID: id, title: "pane \(id)", cwd: nil, cols: 80, rows: 24, left: left, top: 0, isActive: true, isZoomed: false)
    }

    func ref(_ id: UInt64) -> PaneRef { PaneRef(host: host, pane: id) }

    func session(at pane: UInt64) -> TerminalSession {
        TerminalSession(pane: ref(pane), stores: stores, hostActor: { [self] _ in self.actor }, registry: registry)
    }

    func overview(of session: TerminalSession) -> WorkspaceOverviewModel {
        WorkspaceOverviewModel(session: session, stores: stores, hostActor: { [self] _ in self.actor }, registry: registry)
    }

    func subscriptions() async -> [UInt64: SubscriptionParams] {
        await actor.subscribedPanes()
    }
}

/// A mux pane of `cols × rows` cells at (`left`, `top`).
private func muxPane(_ id: UInt64, cols: UInt16, rows: UInt16, left: UInt16, top: UInt16) -> MuxPane {
    MuxPane(paneID: id, title: "pane \(id)", cwd: nil, cols: cols, rows: rows, left: left, top: top, isActive: false, isZoomed: false)
}

/// The shown tab (§7.1) of one mux tab holding `panes`.
private func tab(_ panes: [MuxPane]) -> ShownTab {
    let workspace = MuxWorkspace(name: "w", tabs: [MuxTab(tabID: 1, windowID: 1, title: "t", panes: panes)])
    return Names.shownWorkspaces(host: UUID(), workspaces: [workspace], prefix: nil)[0].tabs[0]
}

@Suite struct WorkspaceOverviewLayoutTests {
    private let scale: CGFloat = 2

    /// Every pane's font fits its columns into its rectangle, and one device pixel more per cell
    /// would not (fit-width, §7.4).
    private func expectFits(_ cells: [WorkspaceOverviewLayout.PaneCell], _ tab: ShownTab) {
        for cell in cells {
            let pane = tab.panes.first { $0.ref == cell.pane }!
            let metrics = CellMetrics(fontSize: cell.fontSize, scale: scale)
            #expect(metrics.cellWidth * CGFloat(pane.cols) <= cell.frame.width)
            #expect((metrics.cellWidth + 1 / scale) * CGFloat(pane.cols) > cell.frame.width)
        }
    }

    @Test func aSinglePaneFillsItsCard() {
        let single = tab([muxPane(1, cols: 80, rows: 24, left: 0, top: 0)])
        let size = CGSize(width: 400, height: 400 / WorkspaceOverviewLayout.aspectRatio(of: single))
        let cells = WorkspaceOverviewLayout.cells(for: single, in: size, scale: scale)
        #expect(cells.map(\.frame) == [CGRect(origin: .zero, size: size)])
        expectFits(cells, single)
    }

    @Test func sideBySidePanesKeepTheirWidthsAndTheDividerGap() {
        let split = tab([
            muxPane(1, cols: 80, rows: 24, left: 0, top: 0),
            muxPane(2, cols: 119, rows: 24, left: 81, top: 0),
        ])
        let cells = WorkspaceOverviewLayout.cells(for: split, in: CGSize(width: 400, height: 100), scale: scale)
        #expect(cells.map(\.pane.pane) == [1, 2])
        #expect(cells[0].frame == CGRect(x: 0, y: 0, width: 160, height: 100))
        #expect(cells[1].frame == CGRect(x: 162, y: 0, width: 238, height: 100))
        expectFits(cells, split)
    }

    @Test func stackedPanesShareTheWidth() {
        let split = tab([
            muxPane(1, cols: 100, rows: 30, left: 0, top: 0),
            muxPane(2, cols: 100, rows: 9, left: 0, top: 31),
        ])
        let cells = WorkspaceOverviewLayout.cells(for: split, in: CGSize(width: 300, height: 200), scale: scale)
        #expect(cells[0].frame == CGRect(x: 0, y: 0, width: 300, height: 150))
        #expect(cells[1].frame == CGRect(x: 0, y: 155, width: 300, height: 45))
        #expect(cells[0].fontSize == cells[1].fontSize)
        expectFits(cells, split)
    }

    @Test func threePanesFollowTheirGeometryInPaneOrder() {
        // A full-height left pane, and a right column split top and bottom.
        let split = tab([
            muxPane(1, cols: 100, rows: 41, left: 0, top: 0),
            muxPane(2, cols: 99, rows: 20, left: 101, top: 0),
            muxPane(3, cols: 99, rows: 20, left: 101, top: 21),
        ])
        #expect(WorkspaceOverviewLayout.aspectRatio(of: split) == 200 * WorkspaceOverviewLayout.cellAspect / 41)
        let cells = WorkspaceOverviewLayout.cells(for: split, in: CGSize(width: 400, height: 164), scale: scale)
        #expect(cells.map(\.pane.pane) == [1, 2, 3])
        #expect(cells[0].frame == CGRect(x: 0, y: 0, width: 200, height: 164))
        #expect(cells[1].frame == CGRect(x: 202, y: 0, width: 198, height: 80))
        #expect(cells[2].frame == CGRect(x: 202, y: 84, width: 198, height: 80))
        expectFits(cells, split)
    }

    @Test func aTabWithoutExtentHasNoCells() {
        let empty = tab([muxPane(1, cols: 0, rows: 0, left: 0, top: 0)])
        #expect(WorkspaceOverviewLayout.cells(for: empty, in: CGSize(width: 100, height: 100), scale: scale).isEmpty)
        #expect(WorkspaceOverviewLayout.aspectRatio(of: empty) == 1)
    }

    @Test func aPaneReadsAsTabPaneAndMarks() {
        #expect(WorkspaceOverviewLayout.paneLabel(tab: "relay", pane: "vim", marks: .none) == "relay › vim")
        let marks = ActivityMarks(bell: true, notification: nil, progress: .none, newOutput: true)
        #expect(WorkspaceOverviewLayout.paneLabel(tab: "relay", pane: "vim", marks: marks) == "relay › vim, bell, new output")
    }
}

@MainActor
@Suite struct WorkspaceOverviewModelTests {
    @Test func cardsFollowTheTabOrderAndPanesRunLeftToRight() async throws {
        let harness = await OverviewHarness()
        let overview = harness.overview(of: harness.session(at: 3))
        let workspace = try #require(overview.shownWorkspace)
        #expect(workspace.name == "w")
        #expect(workspace.tabs.map(\.tabID) == [10, 11])
        #expect(workspace.tabs[1].panes.map(\.ref.pane) == [2, 3])
        #expect(overview.current == harness.ref(3))
    }

    @Test func theOverviewListsEveryPaneOfTheWorkspaceAsThumbnailsUntilItCloses() async {
        let harness = await OverviewHarness()
        let session = harness.session(at: 1)
        session.appear()
        #expect(await eventually { await harness.subscriptions() == [1: .viewed, 2: .neighbour] })

        let overview = harness.overview(of: session)
        overview.appear()
        #expect(await eventually { await harness.subscriptions() == [1: .viewed, 2: .neighbour, 3: .thumbnail] })

        // The header moves to the host's other workspace (`v` sorts before `w`).
        #expect(overview.switchWorkspace(.next) == nil)
        #expect(overview.switchWorkspace(.previous) == .boundary)
        #expect(await eventually { await harness.subscriptions() == [1: .viewed, 2: .neighbour, 5: .thumbnail] })

        overview.disappear()
        #expect(await eventually { await harness.subscriptions() == [1: .viewed, 2: .neighbour] })
    }

    @Test func theOverviewAloneSubscribesOnlyThumbnails() async {
        let harness = await OverviewHarness()
        let overview = harness.overview(of: harness.session(at: 2))
        overview.appear()
        #expect(await eventually {
            await harness.subscriptions() == [1: .thumbnail, 2: .thumbnail, 3: .thumbnail]
        })
        overview.disappear()
        #expect(await eventually { await harness.subscriptions().isEmpty })
    }

    @Test func openingAPaneShowsItLocallyWithoutActions() async {
        let harness = await OverviewHarness()
        let session = harness.session(at: 1)
        session.appear()
        let overview = harness.overview(of: session)
        overview.appear()
        overview.open(harness.ref(3))
        overview.disappear()
        #expect(session.current == harness.ref(3))
        #expect(await eventually { await harness.subscriptions() == [3: .viewed, 2: .neighbour] })
        let log = harness.factory.core(harness.host)?.log ?? []
        #expect(!log.contains { $0.hasPrefix("perform") || $0.hasPrefix("arm") || $0.hasPrefix("send") })
    }
}
