import Foundation
import IWezModel
import IWezRender
import Testing
@testable import IWezUI

@Suite @MainActor struct ComposerDraftsTests {
    private let suiteName = "iwez-composer-tests-\(UUID().uuidString)"
    private let first = PaneRef(host: UUID(), pane: 3)
    private let second = PaneRef(host: UUID(), pane: 3)

    private func withDefaults(_ body: (UserDefaults) -> Void) {
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        body(defaults)
    }

    @Test func draftsAreKeptPerPaneAndSurviveARelaunch() {
        withDefaults { defaults in
            let drafts = ComposerDrafts(defaults: defaults)
            drafts.setDraft("fix the tests", for: first)
            drafts.setDraft("second pane", for: second)
            #expect(drafts.draft(for: PaneRef(host: first.host, pane: 4)) == "")

            let relaunched = ComposerDrafts(defaults: defaults)
            #expect(relaunched.draft(for: first) == "fix the tests")
            #expect(relaunched.draft(for: second) == "second pane")
        }
    }

    @Test func clearingRemovesOnlyThatPanesDraftForGood() {
        withDefaults { defaults in
            let drafts = ComposerDrafts(defaults: defaults)
            drafts.setDraft("sent", for: first)
            drafts.setDraft("kept", for: second)
            drafts.clear(first)
            #expect(drafts.draft(for: first) == "")

            let relaunched = ComposerDrafts(defaults: defaults)
            #expect(relaunched.draft(for: first) == "")
            #expect(relaunched.draft(for: second) == "kept")
            #expect(defaults.object(forKey: ComposerDrafts.key(for: first)) == nil)
        }
    }

    @Test func emptyTextRemovesTheDraft() {
        withDefaults { defaults in
            let drafts = ComposerDrafts(defaults: defaults)
            drafts.setDraft("x", for: first)
            drafts.setDraft("", for: first)
            #expect(defaults.object(forKey: ComposerDrafts.key(for: first)) == nil)
        }
    }

    @Test func malformedKeysUnderThePrefixAreIgnored() {
        withDefaults { defaults in
            defaults.set("no pane", forKey: ComposerDrafts.keyPrefix + first.host.uuidString)
            defaults.set("bad host", forKey: ComposerDrafts.keyPrefix + "host.3")
            defaults.set("good", forKey: ComposerDrafts.key(for: first))
            let drafts = ComposerDrafts(defaults: defaults)
            #expect(drafts.draft(for: first) == "good")
        }
    }
}

@Suite struct ComposerSendTests {
    @Test func sendPastesThenPressesEnterAndInsertOnlyPastes() {
        let text = "line one\nline two"
        #expect(ComposerSend.send.items(for: text) == [.paste(text), .key(.enter, [])])
        #expect(ComposerSend.insert.items(for: text) == [.paste(text)])
    }

    @Test func sendingNeedsALiveHostThePaneAndText() {
        #expect(ComposerSend.unavailableReason(isLive: false, paneExists: true, text: "hi") != nil)
        #expect(ComposerSend.unavailableReason(isLive: true, paneExists: false, text: "hi") != nil)
        #expect(ComposerSend.unavailableReason(isLive: true, paneExists: true, text: "") != nil)
        #expect(ComposerSend.unavailableReason(isLive: true, paneExists: true, text: " ") == nil)
    }

    @MainActor @Test func aSendThatFailsKeepsTheDraftAndOneThatSucceedsClearsIt() {
        let suiteName = "iwez-composer-send-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let drafts = ComposerDrafts(defaults: defaults)
        let pane = PaneRef(host: UUID(), pane: 1)
        drafts.setDraft("make test", for: pane)

        var sent: [[InputItem]] = []
        let refused = ComposerSend.send.deliver(
            "make test", isLive: true, paneExists: true, pane: pane, drafts: drafts,
            send: { sent.append($0); return false })
        #expect(refused != nil)
        #expect(drafts.draft(for: pane) == "make test")

        let offline = ComposerSend.insert.deliver(
            "make test", isLive: false, paneExists: true, pane: pane, drafts: drafts,
            send: { sent.append($0); return true })
        #expect(offline != nil)
        #expect(sent.count == 1)

        let delivered = ComposerSend.insert.deliver(
            "make test", isLive: true, paneExists: true, pane: pane, drafts: drafts,
            send: { sent.append($0); return true })
        #expect(delivered == nil)
        #expect(sent.last == [.paste("make test")])
        #expect(ComposerDrafts(defaults: defaults).draft(for: pane) == "")
    }

    /// The core accepts input for a pane id the mux no longer has, so `send` reports success.
    @MainActor @Test func aSendToAPaneThatClosedKeepsTheDraftAndSendsNothing() {
        let suiteName = "iwez-composer-send-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let drafts = ComposerDrafts(defaults: defaults)
        let pane = PaneRef(host: UUID(), pane: 1)
        drafts.setDraft("make test", for: pane)

        var sent: [[InputItem]] = []
        let reason = ComposerSend.send.deliver(
            "make test", isLive: true, paneExists: false, pane: pane, drafts: drafts,
            send: { sent.append($0); return true })
        #expect(reason == "The pane has closed. The text stays here as a draft.")
        #expect(sent.isEmpty)
        #expect(ComposerDrafts(defaults: defaults).draft(for: pane) == "make test")
    }
}

/// One row of a test frame: runs of narrow or wide cells, optionally `ROW_WRAPPED`.
private struct TestRow {
    var row: Int64
    var wrapped = false
    var runs: [(text: String, wide: Bool)]

    init(_ row: Int64, _ text: String, wrapped: Bool = false) {
        self.row = row
        self.wrapped = wrapped
        self.runs = text.isEmpty ? [] : [(text, false)]
    }

    init(_ row: Int64, runs: [(text: String, wide: Bool)], wrapped: Bool = false) {
        self.row = row
        self.wrapped = wrapped
        self.runs = runs
    }
}

/// PaneFrame v3 bytes (DESIGN §5) for pane 7, layout epoch 1.
private func frameBytes(
    flags: UInt8, cols: UInt16, rows: UInt16, top: Int64, scrollbackTop: Int64, data: [TestRow]
) -> Data {
    var bytes = Data()
    func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
    put(UInt64(7))  // pane
    put(UInt32(1))  // seq
    put(flags)
    put(cols)
    put(rows)
    put(top)
    put(UInt16(0))  // cursor_x
    put(top)  // cursor_row
    put(UInt8(1))  // cursor_visible
    put(UInt8(0))  // cursor_shape
    put(UInt8(0))  // mode_bits
    put(UInt32(1))  // layout_epoch
    put(scrollbackTop)
    put(UInt64(0))  // input_serial
    put(UInt16(0))  // n_inval
    put(UInt16(data.count))
    for row in data {
        let text = Array(row.runs.map(\.text).joined().utf8)
        put(row.row)
        put(row.wrapped ? PaneFrame.rowWrapped : 0)
        put(UInt32(text.count))
        bytes.append(contentsOf: text)
        put(UInt16(row.runs.count))
        for run in row.runs {
            put(UInt16(run.text.utf8.count))
            put(UInt16(run.text.unicodeScalars.count * (run.wide ? 2 : 1)))
            put(UInt32(0))  // fg
            put(PaneFrame.colorIndex(1))  // bg: styled, so trailing blanks survive encoding
            put(UInt32(0))  // ul_color
            put(run.wide ? PaneFrame.attrWide : 0)
            put(UInt16(0))  // link
        }
    }
    return bytes
}

private func store(_ frames: [Data]) throws -> PaneRowStore {
    var store = PaneRowStore()
    for bytes in frames { store.apply(try PaneFrame(decoding: bytes)) }
    return store
}

/// Viewport rows 100…103 over scrollback rows 96…99 (the server holds rows from 90):
/// `one`, `two-wrapped` (wrapped at 10 columns across 97/98), `three`, `$ ls`, `a b`, `$`, blank.
private func scrollbackFrames(scrollbackRows: [TestRow]? = nil, scrollbackTop: Int64 = 90) -> [Data] {
    let live = frameBytes(
        flags: PaneFrame.frameFull, cols: 10, rows: 4, top: 100, scrollbackTop: scrollbackTop,
        data: [TestRow(100, "$ ls"), TestRow(101, "a b"), TestRow(102, "$"), TestRow(103, "")])
    let older = frameBytes(
        flags: PaneFrame.frameScrollback, cols: 10, rows: 4, top: 100, scrollbackTop: scrollbackTop,
        data: scrollbackRows ?? [
            TestRow(96, "one"), TestRow(97, "two-wrappe", wrapped: true), TestRow(98, "d"), TestRow(99, "three"),
        ])
    return [live, older]
}

/// The live viewport's rows as logical lines.
private func viewportText(_ store: PaneRowStore) -> CopyText.Copied {
    CopyText.visibleText(store: store, top: store.top, rowCount: store.rows)
}

@Suite struct CopyTextTests {
    private func scrollbackStore(scrollbackRows: [TestRow]? = nil, scrollbackTop: Int64 = 90) throws -> PaneRowStore {
        try store(scrollbackFrames(scrollbackRows: scrollbackRows, scrollbackTop: scrollbackTop))
    }

    @Test func visibleTextJoinsWrappedRowsAndTrimsTrailingBlanks() throws {
        let rows = [
            TestRow(0, "hello", wrapped: true),
            TestRow(1, "world"),
            TestRow(2, "ab  "),
            TestRow(3, runs: [("日本", true), ("x", false)], wrapped: true),
            TestRow(4, "y"),
            TestRow(5, "  "),
            TestRow(6, ""),
        ]
        let store = try store([frameBytes(
            flags: PaneFrame.frameFull, cols: 6, rows: 7, top: 0, scrollbackTop: 0, data: rows)])
        let copied = viewportText(store)
        // The wide cells cover 4 columns, so one blank pads the wrapped row to 6 columns.
        #expect(copied.lines == ["hello world", "ab", "日本x y"])
        #expect(copied.text == "hello world\nab\n日本x y")
    }

    @Test func visibleTextReadsAMissingRowAsBlankAndEndsOnAWrappedRow() throws {
        let store = try store([frameBytes(
            flags: 0, cols: 6, rows: 3, top: 0, scrollbackTop: 0,
            data: [TestRow(0, "a"), TestRow(2, "c", wrapped: true)])])
        #expect(viewportText(store).lines == ["a", "", "c"])
    }

    @Test func aMissingRowAfterAWrappedRowIsABlankLineOfItsOwn() throws {
        let store = try store([frameBytes(
            flags: 0, cols: 6, rows: 3, top: 0, scrollbackTop: 0,
            data: [TestRow(0, "a", wrapped: true), TestRow(2, "b")])])
        #expect(viewportText(store).lines == ["a", "", "b"])
    }

    @Test func visibleTextReadsTheRowsFromTheDisplayedTopRow() throws {
        let store = try scrollbackStore()
        // Scrolled back three rows: the wrapped line starts on the top row.
        #expect(CopyText.visibleText(store: store, top: 97, rowCount: 4).lines == ["two-wrapped", "three", "$ ls"])
        // Rows above the server's oldest row and below the viewport are left out; rows the cache
        // lacks (90…95) read as blank lines.
        #expect(CopyText.visibleText(store: store, top: 80, rowCount: 40).lines
            == ["", "", "", "", "", "", "one", "two-wrapped", "three", "$ ls", "a b", "$"])
        #expect(CopyText.visibleText(store: store, top: 97, rowCount: 0).lines.isEmpty)
    }

    @Test func nothingIsCopiedBeforeTheFirstFrame() {
        let empty = PaneRowStore()
        #expect(viewportText(empty).lines.isEmpty)
        #expect(CopyText.lastLines(50, store: empty).lines.isEmpty)
        #expect(CopyText.missingRows(forLast: 50, store: empty) == nil)
    }

    @Test func lastLinesEndAtTheLiveBottomAndReachIntoCachedScrollback() throws {
        let store = try scrollbackStore()
        #expect(CopyText.lastLines(3, store: store).lines == ["$ ls", "a b", "$"])
        #expect(CopyText.lastLines(5, store: store).lines == ["two-wrapped", "three", "$ ls", "a b", "$"])
        #expect(CopyText.lastLines(50, store: store).lines == ["one", "two-wrapped", "three", "$ ls", "a b", "$"])
        #expect(CopyText.lastLines(0, store: store).lines.isEmpty)
    }

    @Test func missingRowsAsksForAtLeastAScreenfulUpToTheServersOldestRow() throws {
        let store = try scrollbackStore()
        // Six lines are cached; five of them are complete because a sixth line precedes them.
        #expect(CopyText.missingRows(forLast: 5, store: store) == nil)
        // The oldest cached line may continue row 95, so six complete lines need row 95; the
        // request takes a screenful (4 rows).
        #expect(CopyText.missingRows(forLast: 6, store: store).map { [$0.beforeRow, Int64($0.count)] } == [96, 4])
        // Only rows 90…95 are older.
        #expect(CopyText.missingRows(forLast: 50, store: store).map { [$0.beforeRow, Int64($0.count)] } == [96, 6])
    }

    @Test func missingRowsIsNilOnceTheServersOldestRowIsCached() throws {
        let store = try scrollbackStore(scrollbackTop: 96)
        #expect(CopyText.missingRows(forLast: 50, store: store) == nil)
        #expect(CopyText.lastLines(50, store: store).lines.count == 6)
    }

    @Test func aGapInTheCacheEndsTheLinesAndIsRequested() throws {
        // Row 97 is not cached, so row 96 does not count and the oldest line is `d`.
        let store = try scrollbackStore(scrollbackRows: [TestRow(96, "one"), TestRow(98, "d"), TestRow(99, "three")])
        #expect(CopyText.lastLines(50, store: store).lines == ["d", "three", "$ ls", "a b", "$"])
        #expect(CopyText.missingRows(forLast: 5, store: store).map { [$0.beforeRow, Int64($0.count)] } == [98, 4])
    }
}

/// A pane as the copy sheet sees it: its rows, the renderer showing them (whose `displayTop` the
/// pane view reports), the host's scrollback answers and the pasteboard.
@MainActor
private final class CopyPane {
    private(set) var store = PaneRowStore()
    let renderer = MetalAtlasRenderer(fontSize: 12, displayScale: 2)
    /// Rows the host answers scrollback requests from; empty means it never answers.
    var hostRows: [TestRow] = []
    private(set) var requests: [Int64] = []
    private(set) var pasteboard: [String] = []
    private(set) lazy var model = CopySheetModel(
        store: { [unowned self] in self.store },
        rowsOnScreen: { [unowned self] in (self.renderer.displayTop, self.store.rows) },
        fetchScrollback: { [unowned self] beforeRow, count in self.fetch(beforeRow: beforeRow, count: count) },
        writePasteboard: { [unowned self] in self.pasteboard.append($0) })

    init(frames: [Data]) throws {
        for bytes in frames { show(try PaneFrame(decoding: bytes)) }
    }

    private func show(_ frame: PaneFrame) {
        let changes = store.apply(frame)
        renderer.update(store: store, changes: changes)
    }

    private func fetch(beforeRow: Int64, count: UInt16) {
        requests.append(beforeRow)
        let rows = hostRows.filter { $0.row < beforeRow && $0.row >= beforeRow - Int64(count) }
        guard !rows.isEmpty else { return }
        let bytes = frameBytes(
            flags: PaneFrame.frameScrollback, cols: 10, rows: 4, top: 100, scrollbackTop: 90, data: rows)
        if let frame = try? PaneFrame(decoding: bytes) { show(frame) }
    }
}

@Suite @MainActor struct CopySheetModelTests {
    @Test func copyVisibleCopiesTheRowsOnScreenAfterScrollingBack() throws {
        let pane = try CopyPane(frames: scrollbackFrames())
        pane.model.copyVisible()
        #expect(pane.pasteboard == ["$ ls\na b\n$"])

        pane.renderer.setScrollOffset(rows: 3)
        pane.model.copyVisible()
        #expect(pane.pasteboard.last == "two-wrapped\nthree\n$ ls")
        #expect(pane.model.phase == .copied(lines: 3, wanted: nil, complete: true))
        // Cmd+C copies the same rows.
        #expect(pane.model.visibleText().text == "two-wrapped\nthree\n$ ls")
    }

    @Test func copyLastLinesFetchesTheScrollbackItLacksThenCopies() async throws {
        let pane = try CopyPane(frames: [scrollbackFrames()[0]])
        pane.hostRows = (90..<100).map { TestRow($0, "r\($0)") }
        pane.model.lineCount = 5
        await pane.model.copyLastLines().value
        #expect(pane.requests == [100])
        #expect(pane.pasteboard == ["r98\nr99\n$ ls\na b\n$"])
        #expect(pane.model.phase == .copied(lines: 5, wanted: 5, complete: true))
        #expect(pane.model.scrollbackRequests == 1)

        // More lines than the host holds: everything down to its oldest row.
        pane.model.lineCount = 50
        await pane.model.copyLastLines().value
        #expect(pane.requests == [100, 96])
        #expect(pane.pasteboard.last == ((90..<100).map { "r\($0)" } + ["$ ls", "a b", "$"]).joined(separator: "\n"))
        #expect(pane.model.confirmation == "Copied 13 lines: the pane holds no more.")
    }

    /// A line wrapped over rows 91…98 sits at the N boundary: each request brings a screenful of
    /// it, not one row.
    @Test func aWrappedLineAtTheBoundaryIsFetchedAScreenfulAtATime() async throws {
        let pane = try CopyPane(frames: [scrollbackFrames()[0]])
        pane.hostRows = [TestRow(90, "before")] + (91...98).map { TestRow($0, "aaaaaaaaaa", wrapped: true) }
            + [TestRow(99, "end")]
        pane.model.lineCount = 4
        await pane.model.copyLastLines().value
        #expect(pane.requests == [100, 96, 92])
        #expect(pane.pasteboard == [String(repeating: "a", count: 80) + "end\n$ ls\na b\n$"])
        #expect(pane.model.confirmation == "Copied 4 lines.")
    }

    /// All N lines are cached but the row above the oldest never arrives: that line may be cut.
    @Test func aCopyTheTimeoutCutShortSaysSoEvenWithAllLinesCopied() async throws {
        let pane = try CopyPane(frames: [scrollbackFrames()[0]])
        pane.hostRows = (96..<100).map { TestRow($0, "r\($0)") }
        pane.model.lineCount = 7
        await pane.model.copyLastLines().value
        #expect(pane.pasteboard == ["r96\nr97\nr98\nr99\n$ ls\na b\n$"])
        #expect(pane.model.phase == .copied(lines: 7, wanted: 7, complete: false))
        #expect(pane.model.confirmation == "Copied 7 lines: older rows did not arrive in time, so the first line may be cut.")
    }

    @Test func closingTheSheetStopsAPendingCopy() async throws {
        let pane = try CopyPane(frames: [scrollbackFrames()[0]])
        let task = pane.model.copyLastLines()
        try await Task.sleep(for: .milliseconds(120))
        #expect(pane.model.isFetching)
        pane.model.sheetClosed()
        await task.value
        #expect(pane.pasteboard.isEmpty)
        #expect(pane.model.phase == .idle)
    }

    @Test func thePickerAlwaysOffersTheSelectedCount() throws {
        let pane = try CopyPane(frames: scrollbackFrames())
        #expect(pane.model.lineCountOptions == CopySheetModel.lineCountChoices)
        pane.model.lineCount += CopySheetModel.lineCountStep
        #expect(pane.model.lineCountOptions == [50, 200, 250, 1000])
        pane.model.lineCount = CopySheetModel.lineCountRange.upperBound
        #expect(pane.model.lineCountOptions == [50, 200, 1000, 10_000])
    }
}
