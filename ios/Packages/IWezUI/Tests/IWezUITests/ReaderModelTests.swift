import Foundation
import IWezModel
import IWezRender
import Synchronization
import Testing
@testable import IWezUI

// The Reader's state for a live pane (DESIGN §10.5 "Reading", §7.3 local scrollback): what it
// fetches when it opens, how it follows the pane, and when it is unavailable.

/// Records the scrollback requests the Reader's pane makes.
private final class ReaderTestCore: HostCore {
    let calls = Mutex<[String]>([])
    let sink: HostEventSink

    init(sink: HostEventSink) {
        self.sink = sink
    }

    var log: [String] { calls.withLock { $0 } }
    var scrollbackRequests: [String] { log.filter { $0.hasPrefix("scrollback ") } }
    func record(_ call: String) { calls.withLock { $0.append(call) } }

    func connect() {}
    func resume() {}
    func networkChanged() {}
    func disconnect() { sink.yield(.state(.closed)) }
    func markSeen(pane: UInt64) {}
    func requestImage(pane: UInt64, id: UInt64) {}
    func armInput(pane: UInt64, reason: String) {}
    func disarmInput(pane: UInt64, reason: String) {}
    func disarmAllInput(reason: String) {}
    func upload(_ data: Data, fileName: String, directory: String) async -> UploadOutcome { .failed(message: "test") }
    func forwardLoopback(
        ports: [UInt16], events: @escaping @Sendable (LoopbackForwardEvent) -> Void
    ) -> any LoopbackForwardHandle { NoLoopbackForward() }
    func listPlaces(program: String) async -> PlacesOutcome { .failed(message: "test") }
    func send(_ item: InputItem, pane: UInt64) -> Bool { true }
    func sendOnce(_ items: [InputItem], pane: UInt64) -> Bool { true }
    func perform(_ action: PaneAction) -> UInt64 { 1 }
    func subscribe(pane: UInt64, lod: Lod, maxHz: Float) -> any PaneSubscriptionHandle {
        Subscription(pane: pane, core: self)
    }

    final class Subscription: PaneSubscriptionHandle {
        let pane: UInt64
        let core: ReaderTestCore

        init(pane: UInt64, core: ReaderTestCore) {
            self.pane = pane
            self.core = core
        }

        func update(lod: Lod, maxHz: Float) {}
        func fetchScrollback(beforeRow: Int64, count: UInt16) { core.record("scrollback \(pane) \(beforeRow) \(count)") }
        func cancel() {}
    }
}

private final class ReaderTestCoreFactory: HostCoreFactory {
    let made = Mutex<ReaderTestCore?>(nil)

    var core: ReaderTestCore? { made.withLock { $0 } }

    func makeHost(config: HostConnectionConfig, events: HostEventSink) -> any HostCore {
        let core = ReaderTestCore(sink: events)
        made.withLock { $0 = core }
        return core
    }

    func testConnection(config: HostConnectionConfig) async -> TestResult {
        .failed(stage: "test", reason: "not connected")
    }
}

/// One row of a test frame: plain text in the default colors, one cell per character.
private struct TestRow {
    var row: Int64
    var text: String
    var wrapped = false
}

/// PaneFrame v3 bytes (DESIGN §5) for pane 1, 4 columns wide.
private func frameBytes(
    seq: UInt32, flags: UInt8, rows: UInt16 = 2, top: Int64 = 100, scrollbackTop: Int64 = 90, modeBits: UInt8 = 0,
    epoch: UInt32 = 1, data: [TestRow]
) -> Data {
    var bytes = Data()
    func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
    put(UInt64(1))  // pane
    put(seq)
    put(flags)
    put(UInt16(4))  // cols
    put(rows)
    put(top)
    put(UInt16(0))  // cursor_x
    put(top)  // cursor_row
    put(UInt8(1))  // cursor_visible
    put(UInt8(0))  // cursor_shape
    put(modeBits)
    put(epoch)
    put(scrollbackTop)
    put(UInt64(0))  // input_serial
    put(UInt16(0))  // n_inval
    put(UInt16(data.count))
    for row in data {
        let text = Array(row.text.utf8)
        put(row.row)
        put(row.wrapped ? PaneFrame.rowWrapped : 0)
        put(UInt32(text.count))
        bytes.append(contentsOf: text)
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
    return bytes
}

/// The viewport of the tests' pane: rows 100 and 101, a line that wraps from the first into the
/// second, with the server holding scrollback from row 90.
private let viewport = [TestRow(row: 100, text: "ijkl", wrapped: true), TestRow(row: 101, text: "mn")]

/// Rows 90…99 of the scrollback; rows 98 and 99 wrap into the viewport's first line.
private let scrollback = (90..<97).map { TestRow(row: Int64($0), text: "r\($0)") } + [
    TestRow(row: 97, text: "zz"), TestRow(row: 98, text: "abcd", wrapped: true), TestRow(row: 99, text: "efgh", wrapped: true),
]

/// Waits (up to `seconds`) until `condition` holds.
@MainActor
private func eventually(seconds: Double = 3, _ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

@MainActor
private final class ReaderHarness {
    let stores = IWezStores()
    let factory = ReaderTestCoreFactory()
    let registry = TerminalSnapshotRegistry()
    let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000C3")!
    let actor: HostActor
    let session: TerminalSession

    var core: ReaderTestCore { factory.core! }
    var feed: TerminalPaneFeed { session.currentFeed }

    /// A live host with one workspace of one pane (1), shown by a terminal screen.
    init() async {
        let record = HostRecord(id: host, alias: "reader", sshHost: "r.example", user: "alice", socketPath: "/tmp/sock")
        stores.sync(records: [record])
        actor = HostActor(record: record, factory: factory, stores: stores)
        await actor.start()
        actor.sink.yield(.state(.live(weztermVersion: "test", codec: 45, via: "ssh", transport: "streamlocal", connectMs: 1)))
        actor.sink.yield(.model(generation: 1, workspaces: [
            MuxWorkspace(name: "w", tabs: [MuxTab(tabID: 10, windowID: 1, title: "one", panes: [
                MuxPane(paneID: 1, title: "pane 1", cwd: nil, cols: 4, rows: 2, left: 0, top: 0, isActive: true, isZoomed: false),
            ])]),
        ]))
        let stores = stores
        let host = host
        let actor = actor
        _ = await eventually { stores.hosts.isLive(host) && stores.model.workspaces(host: host).count == 1 }
        session = TerminalSession(
            pane: PaneRef(host: host, pane: 1), stores: stores, hostActor: { _ in actor }, registry: registry)
        session.appear()
        _ = await eventually { await actor.subscribedPanes()[1] != nil }
    }

    func yield(_ bytes: Data) {
        actor.sink.yield(.frame(pane: 1, bytes: bytes))
    }

    /// Yields the FULL frame and waits until the screen's feed holds it.
    func showViewport(epoch: UInt32 = 1, seq: UInt32 = 1, modeBits: UInt8 = 0, scrollbackTop: Int64 = 90) async {
        yield(frameBytes(seq: seq, flags: PaneFrame.frameFull, scrollbackTop: scrollbackTop, modeBits: modeBits, epoch: epoch, data: viewport))
        _ = await eventually { self.feed.hasFrame && self.feed.store.modeBits == modeBits && self.feed.store.row(101) != nil }
    }

    func replyWithScrollback(seq: UInt32 = 2, epoch: UInt32 = 1) {
        yield(frameBytes(seq: seq, flags: PaneFrame.frameScrollback, epoch: epoch, data: scrollback))
    }
}

@MainActor
private func texts(_ model: ReaderModel) -> [String] {
    model.lines.map { String($0.text.characters) }
}

@MainActor
@Suite struct ReaderModelTests {
    @Test func openingFetchesTheScrollbackAboveTheViewportAndJoinsItsWrappedLine() async {
        let harness = await ReaderHarness()
        await harness.showViewport()
        let model = ReaderModel(feed: harness.feed, title: "reader · w › one")
        model.open()

        // The viewport shows at once; the ten rows the server holds above it are asked for once.
        #expect(texts(model) == ["ijklmn"])
        #expect(model.status == .fetching(have: 0, want: 10))
        #expect(await eventually { harness.core.scrollbackRequests == ["scrollback 1 100 10"] })

        harness.replyWithScrollback()
        #expect(await eventually { model.status == .complete })
        #expect(texts(model) == ["r90", "r91", "r92", "r93", "r94", "r95", "r96", "zz", "abcdefghijklmn"])
        #expect(model.lines.last?.firstRow == 98)
        #expect(harness.core.scrollbackRequests == ["scrollback 1 100 10"], "rows already cached are not asked for again")
        model.close()
    }

    @Test func aPaneWithoutScrollbackIsCompleteAtOnceAndAsksForNothing() async {
        let harness = await ReaderHarness()
        await harness.showViewport(scrollbackTop: 100)
        let model = ReaderModel(feed: harness.feed, title: "reader · w › one")
        model.open()
        #expect(model.status == .complete)
        #expect(texts(model) == ["ijklmn"])
        try? await Task.sleep(for: .milliseconds(200))
        #expect(harness.core.scrollbackRequests.isEmpty)
        model.close()
    }

    @Test func newOutputWhileOpenShowsInTheReader() async {
        let harness = await ReaderHarness()
        await harness.showViewport()
        let model = ReaderModel(feed: harness.feed, title: "reader · w › one")
        model.open()
        harness.replyWithScrollback()
        #expect(await eventually { model.status == .complete })
        let revision = model.revision

        // The line in the viewport grows: row 101 now wraps into row 102, which scrolled in.
        harness.yield(frameBytes(seq: 3, flags: PaneFrame.frameFull, top: 101, data: [
            TestRow(row: 101, text: "mnop", wrapped: true), TestRow(row: 102, text: "q"),
        ]))
        #expect(await eventually { texts(model).last == "abcdefghijklmnopq" })
        #expect(model.revision != revision)
        model.close()
    }

    @Test func scrollbackThatNeverArrivesLeavesTheReaderIncompleteShowingTheViewport() async {
        let harness = await ReaderHarness()
        await harness.showViewport()
        let model = ReaderModel(feed: harness.feed, title: "reader · w › one")
        model.open()
        #expect(model.status == .fetching(have: 0, want: 10))
        // ReaderModel.fetchTimeout (5 s), with room for a loaded machine.
        #expect(await eventually(seconds: 10) { model.status == .incomplete })
        #expect(texts(model) == ["ijklmn"])

        // Rows that arrive late still show.
        harness.replyWithScrollback()
        #expect(await eventually { texts(model).last == "abcdefghijklmn" })
        model.close()
    }

    @Test func aLayoutChangeFetchesTheScrollbackAgain() async {
        let harness = await ReaderHarness()
        await harness.showViewport()
        let model = ReaderModel(feed: harness.feed, title: "reader · w › one")
        model.open()
        harness.replyWithScrollback()
        #expect(await eventually { model.status == .complete })

        // The pane resized: a new layout epoch drops every cached row, so the same rows are needed again.
        await harness.showViewport(epoch: 2, seq: 3)
        #expect(await eventually {
            harness.core.scrollbackRequests == ["scrollback 1 100 10", "scrollback 1 100 10"]
        })
        #expect(await eventually { model.status == .fetching(have: 0, want: 10) })
        #expect(texts(model) == ["ijklmn"])

        harness.replyWithScrollback(seq: 4, epoch: 2)
        #expect(await eventually { model.status == .complete })
        #expect(texts(model).last == "abcdefghijklmn")
        model.close()
    }

    /// Output that ran past the viewport between two frames leaves a hole above it (§7.3): the
    /// lines above the hole stay, the hole reads as empty lines, and its rows are fetched.
    @Test func aHoleThatOpensWhileOpenKeepsTheLinesAboveItAndIsFetched() async {
        let harness = await ReaderHarness()
        await harness.showViewport()
        let model = ReaderModel(feed: harness.feed, title: "reader · w › one")
        model.open()
        harness.replyWithScrollback()
        #expect(await eventually { model.status == .complete })
        let before = ["r90", "r91", "r92", "r93", "r94", "r95", "r96", "zz", "abcdefghijklmn"]

        // Rows 102 and 103 scrolled through between two frames: the viewport jumps to row 104.
        harness.yield(frameBytes(seq: 3, flags: PaneFrame.frameFull, top: 104, data: [
            TestRow(row: 104, text: "st"), TestRow(row: 105, text: "uv"),
        ]))
        #expect(await eventually { texts(model) == before + ["", "", "st", "uv"] })
        #expect(await eventually {
            harness.core.scrollbackRequests == ["scrollback 1 100 10", "scrollback 1 104 2"]
        })

        harness.yield(frameBytes(seq: 4, flags: PaneFrame.frameScrollback, top: 104, data: [
            TestRow(row: 102, text: "op"), TestRow(row: 103, text: "qr"),
        ]))
        #expect(await eventually { model.status == .complete })
        #expect(texts(model) == before + ["op", "qr", "st", "uv"])
        model.close()
    }

    @Test func aClosedPaneKeepsItsLines() async {
        let harness = await ReaderHarness()
        await harness.showViewport(scrollbackTop: 100)
        let model = ReaderModel(feed: harness.feed, title: "reader · w › one")
        model.open()
        #expect(!model.isGone)
        harness.actor.sink.yield(.paneGone(pane: 1))
        #expect(await eventually { model.isGone })
        #expect(texts(model) == ["ijklmn"])
        model.close()
    }
}

@MainActor
@Suite struct ReaderEntryTests {
    /// The Reader is disabled for mouse-grabbed programs.
    @Test func theReaderOpensOnlyWhileThePaneDoesNotGrabTheMouse() async {
        let harness = await ReaderHarness()
        await harness.showViewport(modeBits: PaneFrame.modeMouseGrabbed)
        let entry = ReaderEntry()
        entry.track(harness.feed)
        #expect(entry.isMouseGrabbed)
        entry.open()
        #expect(entry.model == nil)

        await harness.showViewport(seq: 2, modeBits: 0)
        #expect(await eventually { !entry.isMouseGrabbed })
        entry.open()
        #expect(entry.model != nil)
        entry.model?.close()
        entry.untrack()
    }

    /// When its pane closes, the Reader names the pane it opened on, though the screen's title
    /// has moved on by then (§7.2 header naming).
    @Test func aClosedPanesMessageNamesThePaneTheReaderOpenedOn() async throws {
        let harness = await ReaderHarness()
        await harness.showViewport(scrollbackTop: 100)
        let entry = ReaderEntry()
        entry.track(harness.feed)
        entry.paneTitle = "reader · w › one"
        entry.open()
        let model = try #require(entry.model)
        model.open()
        #expect(model.closedMessage == nil)

        // The pane leaves the model (the title falls back to the host), then the screen pages on.
        entry.paneTitle = "reader"
        entry.paneTitle = "reader · w › two"
        harness.actor.sink.yield(.paneGone(pane: 1))
        #expect(await eventually { model.closedMessage == "reader · w › one: the pane closed." })
        model.close()
        entry.untrack()
    }
}
