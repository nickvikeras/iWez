import CoreGraphics
import IWezRender
import Testing
@testable import IWezUI

// MARK: Fixtures

/// A row whose cells are `cells` in order: each cell its own run, 2 columns wide when `wide`,
/// with a cluster length when its text is more than one scalar; `bits` are extra `ROW_*` bits.
private func row(
    _ index: Int64, cells: [(text: String, wide: Bool)], wrapped: Bool = false, bits: UInt8 = 0
) -> PaneFrame.Row {
    let runs = cells.map { cell -> PaneFrame.Run in
        let bytes = cell.text.utf8.count
        let isCluster = cell.text.unicodeScalars.count > 1
        var attrs: UInt16 = cell.wide ? PaneFrame.attrWide : 0
        if isCluster { attrs |= PaneFrame.attrClusters }
        return PaneFrame.Run(
            bytes: UInt16(bytes), cols: cell.wide ? 2 : 1, fg: 0,
            // Styled background, so trailing blanks stay in the row as the server sends them.
            bg: PaneFrame.colorIndex(1), ulColor: 0, attrs: attrs, link: 0,
            clusters: isCluster ? [UInt8(bytes)] : nil)
    }
    return PaneFrame.Row(
        row: index, bits: (wrapped ? PaneFrame.rowWrapped : 0) | bits, text: cells.map(\.text).joined(), runs: runs)
}

/// A row of narrow cells, one per character.
private func row(_ index: Int64, _ text: String, wrapped: Bool = false, bits: UInt8 = 0) -> PaneFrame.Row {
    row(index, cells: text.map { (String($0), false) }, wrapped: wrapped, bits: bits)
}

private func frame(
    flags: UInt8 = PaneFrame.frameFull, cols: UInt16, rows: UInt16, top: Int64, scrollbackTop: Int64 = 0,
    epoch: UInt32 = 1, cursor: (x: UInt16, row: Int64)? = nil, data: [PaneFrame.Row]
) -> PaneFrame {
    PaneFrame(
        pane: 7, seq: 1, flags: flags, cols: cols, rows: rows, top: top, cursorX: cursor?.x ?? 0,
        cursorRow: cursor?.row ?? top, cursorVisible: true, cursorShape: 0, modeBits: 0, layoutEpoch: epoch,
        scrollbackTop: scrollbackTop, inputSerial: 0, invalidations: [], rowsData: data)
}

private func store(_ frames: PaneFrame...) -> PaneRowStore {
    var store = PaneRowStore()
    for frame in frames { store.apply(frame) }
    return store
}

private func at(_ row: Int64, _ column: Int) -> TerminalTextPosition {
    TerminalTextPosition(row: row, column: column)
}

private func range(_ start: TerminalTextPosition, _ end: TerminalTextPosition) -> TerminalTextRange {
    TerminalTextRange(start, end)
}

/// Viewport rows 100…103 (10 columns) over cached scrollback rows 96…99.
private func scrolledPane() -> PaneRowStore {
    store(
        frame(cols: 10, rows: 4, top: 100, scrollbackTop: 90, data: [
            row(100, "$ ls"), row(101, "a b"), row(102, "$"), row(103, ""),
        ]),
        frame(flags: PaneFrame.frameScrollback, cols: 10, rows: 4, top: 100, scrollbackTop: 90, data: [
            row(96, "one"), row(97, "two-wrappe", wrapped: true), row(98, "d"), row(99, "three"),
        ]))
}

// MARK: Position mapping

@Suite struct TerminalSelectionPositionTests {
    private let grid = TerminalTextGrid(store: scrolledPane())

    @Test(arguments: [
        // Font sizes (cell sizes), horizontal pans and vertical slack, scrolled back or live.
        (CGFloat(6.6), CGFloat(13), CGPoint.zero, Int64(100)),
        (CGFloat(7.8), CGFloat(16.5), CGPoint(x: -23.4, y: -8), Int64(100)),
        (CGFloat(13.2), CGFloat(26), CGPoint(x: -52.8, y: 0), Int64(96)),
    ])
    func pointsMapToPositionsAndBack(cellWidth: CGFloat, cellHeight: CGFloat, origin: CGPoint, displayTop: Int64) {
        let geometry = TerminalSelectionGeometry(
            origin: origin, cellWidth: cellWidth, cellHeight: cellHeight, displayTop: displayTop,
            viewSize: CGSize(width: 400, height: 300))
        for position in [at(96, 0), at(96, 2), at(97, 9), at(99, 4), at(100, 3), at(101, 1), at(102, 1)] {
            let caret = geometry.caretRect(for: position, in: grid.store)
            #expect(caret.minX == origin.x + CGFloat(position.column) * cellWidth)
            #expect(caret.minY == origin.y + CGFloat(position.row - displayTop) * cellHeight)
            // A point a little either side of the boundary lands on it.
            for dx in [-0.3, 0.3] as [CGFloat] {
                let point = CGPoint(x: caret.minX + dx * cellWidth, y: caret.midY)
                #expect(geometry.position(at: point, in: grid) == position)
            }
        }
    }

    @Test func aPointPastTheLastCellLandsAtTheRowsEnd() {
        let geometry = TerminalSelectionGeometry(
            origin: .zero, cellWidth: 8, cellHeight: 16, displayTop: 100, viewSize: CGSize(width: 400, height: 64))
        // "a b" ends at column 3, however far right the point is.
        #expect(geometry.position(at: CGPoint(x: 8 * 3.6, y: 16 * 1.5), in: grid) == at(101, 3))
        #expect(geometry.position(at: CGPoint(x: 390, y: 16 * 1.5), in: grid) == at(101, 3))
        // An empty row has only its start; a wrapped row runs to the pane's width.
        #expect(geometry.position(at: CGPoint(x: 200, y: 16 * 3.5), in: grid) == at(103, 0))
        #expect(grid.position(row: 97, columnOffset: 30) == at(97, 10))
        // Above and below the document: its start and end.
        #expect(grid.position(row: 50, columnOffset: 4) == at(96, 0))
        #expect(grid.position(row: 104, columnOffset: 0) == at(103, 0))
        #expect(grid.position(row: 102, columnOffset: -3) == at(102, 0))
    }

    @Test func wideCellsAreNeverSplit() {
        let grid = TerminalTextGrid(store: store(frame(cols: 8, rows: 1, top: 0, data: [
            row(0, cells: [("a", false), ("日", true), ("b", false)]),
        ])))
        // 日 covers columns 1 and 2: the nearer of its edges wins, never column 2.
        #expect(grid.position(row: 0, columnOffset: 1.9) == at(0, 1))
        #expect(grid.position(row: 0, columnOffset: 2.1) == at(0, 3))
        #expect(grid.clamped(at(0, 2)) == at(0, 1))
        let geometry = TerminalSelectionGeometry(
            origin: .zero, cellWidth: 10, cellHeight: 20, displayTop: 0, viewSize: CGSize(width: 80, height: 20))
        #expect(geometry.caretRect(for: at(0, 3), in: grid.store).minX == 30)
    }

    @Test func offsetsStepOverCellsAndRowBreaks() {
        let start = at(96, 1)
        let end = at(101, 2)
        let steps = grid.offset(from: start, to: end)
        #expect(grid.position(start, offsetBy: steps) == end)
        #expect(grid.position(end, offsetBy: -steps) == start)
        #expect(grid.offset(from: end, to: start) == -steps)
        // "one" then the break: column 3 of row 96 is two steps from column 1, the next row's start three.
        #expect(grid.position(start, offsetBy: 2) == at(96, 3))
        #expect(grid.position(start, offsetBy: 3) == at(97, 0))
        #expect(grid.position(grid.endOfDocument, offsetBy: 1) == nil)
        #expect(grid.position(grid.startOfDocument, offsetBy: -1) == nil)
    }

    @Test func theCursorRectIsNilOffScreen() {
        let pane = store(frame(cols: 10, rows: 4, top: 100, cursor: (x: 3, row: 102), data: [row(100, "$ ls")]))
        let shown = TerminalSelectionGeometry(
            origin: CGPoint(x: -8, y: 0), cellWidth: 8, cellHeight: 16, displayTop: 100,
            viewSize: CGSize(width: 80, height: 64))
        #expect(shown.cursorRect(of: pane) == CGRect(x: 16, y: 32, width: 8, height: 16))
        // Scrolled back far enough that the cursor's row is below the view.
        var scrolledBack = shown
        scrolledBack.displayTop = 90
        #expect(scrolledBack.cursorRect(of: pane) == nil)
        #expect(shown.cursorRect(of: PaneRowStore()) == nil)
    }
}

// MARK: Doubled rows

/// The renderer draws `DOUBLE_WIDTH` and double-height rows with each cell two cell widths wide,
/// showing their first `cols / 2` columns (DESIGN §6.5); selection follows what is drawn.
@Suite struct TerminalSelectionDoubledRowTests {
    /// 20 columns of 8×16 points: row 0 is DECDWL, row 1 plain, row 2 the top half of DECDHL.
    private let pane = store(frame(cols: 20, rows: 3, top: 0, cursor: (x: 3, row: 0), data: [
        row(0, "ab cd ef gh ij", bits: PaneFrame.rowDoubleWidth),
        row(1, "ab cd ef gh ij"),
        row(2, "ab cd", bits: PaneFrame.rowDoubleHeightTop),
    ]))
    private let geometry = TerminalSelectionGeometry(
        origin: .zero, cellWidth: 8, cellHeight: 16, displayTop: 0, viewSize: CGSize(width: 160, height: 48))

    private func pressedWord(at point: CGPoint) -> String? {
        let grid = TerminalTextGrid(store: pane)
        let cell = geometry.cell(at: point, in: pane)
        return grid.word(row: cell.row, column: cell.column).map { grid.text(in: $0) }
    }

    @Test func aPressOnADoubledRowSelectsTheWordDrawnThere() {
        // "cd" covers columns 3…4: x 48…80 on the doubled rows. On the plain row x 60 is column 7.
        #expect(pressedWord(at: CGPoint(x: 60, y: 8)) == "cd")
        #expect(pressedWord(at: CGPoint(x: 60, y: 40)) == "cd")
        #expect(pressedWord(at: CGPoint(x: 60, y: 24)) == "ef")
        // The doubled row shows columns 0…9 only: a point past them lands on the last drawn cell,
        // never on the hidden "ij".
        #expect(geometry.cell(at: CGPoint(x: 300, y: 8), in: pane).column == 9)
        #expect(geometry.position(at: CGPoint(x: 300, y: 8), in: TerminalTextGrid(store: pane)) == at(0, 10))
        // Positions map back to the drawn x.
        #expect(geometry.position(at: CGPoint(x: 50, y: 8), in: TerminalTextGrid(store: pane)) == at(0, 3))
        #expect(geometry.caretRect(for: at(0, 3), in: pane).minX == 48)
    }

    @Test func highlightsOnADoubledRowAreTwiceAsWide() {
        let word = geometry.selectionRects(for: range(at(0, 3), at(0, 5)), in: pane)
        #expect(word.map(\.rect) == [CGRect(x: 48, y: 0, width: 32, height: 16)])
        // A selection continuing onto the next row runs to the pane's right edge, as drawn.
        let across = geometry.selectionRects(for: range(at(0, 3), at(1, 5)), in: pane).map(\.rect)
        #expect(across == [CGRect(x: 48, y: 0, width: 112, height: 16), CGRect(x: 0, y: 16, width: 40, height: 16)])
    }

    @Test func theCursorRectOnADoubledRowIsWhereItIsDrawn() {
        #expect(geometry.cursorRect(of: pane) == CGRect(x: 48, y: 0, width: 16, height: 16))
    }
}

// MARK: Selected text

@Suite struct TerminalSelectionTextTests {
    @Test func wrappedRowsJoinWithoutANewlineAndOthersBreak() {
        let grid = TerminalTextGrid(store: store(frame(cols: 6, rows: 4, top: 0, data: [
            row(0, "hello", wrapped: true), row(1, "world"), row(2, "ab  "), row(3, "cd"),
        ])))
        // The blank at the wrap point (column 5) belongs to the line.
        #expect(grid.text(in: range(at(0, 0), at(1, 5))) == "hello world")
        #expect(grid.text(in: range(at(0, 2), at(3, 1))) == "llo world\nab\nc")
        #expect(grid.text(in: range(at(1, 3), at(2, 6))) == "ld\nab")
    }

    @Test func trailingBlanksAreTrimmedPerLine() {
        let grid = TerminalTextGrid(store: store(frame(cols: 8, rows: 3, top: 0, data: [
            row(0, "ab    "), row(1, "  "), row(2, "c d  "),
        ])))
        #expect(grid.text(in: range(at(0, 0), at(2, 8))) == "ab\n\nc d")
        // Styled trailing blanks are not selectable either: the row ends after "ab".
        #expect(grid.layout(of: 0).end == 2)
    }

    @Test func wideAndClusterCellsAreCopiedWhole() {
        let grid = TerminalTextGrid(store: store(frame(cols: 8, rows: 1, top: 0, data: [
            row(0, cells: [("日", true), ("本", true), ("x", false), ("e\u{301}", false)]),
        ])))
        #expect(grid.text(in: range(at(0, 2), at(0, 6))) == "本xe\u{301}")
        #expect(grid.text(in: range(at(0, 5), at(0, 6))) == "e\u{301}")
        // A point in the left half of a wide cell lands on its start.
        let start = grid.position(row: 0, columnOffset: 2.8)
        #expect(grid.text(in: range(start, at(0, 4))) == "本")
    }

    @Test func aSelectionSpansScrollbackAndViewport() {
        let grid = TerminalTextGrid(store: scrolledPane())
        #expect(grid.rows == 96..<104)
        #expect(grid.text(in: range(at(97, 4), at(101, 1))) == "wrapped\nthree\n$ ls\na")
        #expect(grid.text(in: range(grid.startOfDocument, grid.endOfDocument)) == "one\ntwo-wrapped\nthree\n$ ls\na b\n$\n")
    }

    @Test func missingRowsReadAsEmptyLines() {
        let grid = TerminalTextGrid(store: store(frame(flags: 0, cols: 6, rows: 3, top: 0, data: [
            row(0, "a", wrapped: true), row(2, "b"),
        ])))
        #expect(grid.text(in: range(at(0, 0), at(2, 1))) == "a\n\nb")
    }
}

// MARK: Words

@Suite struct TerminalSelectionWordTests {
    private let line = #"ls /usr/bin (foo) "bar"  end"#
    private var grid: TerminalTextGrid {
        TerminalTextGrid(store: store(frame(cols: 40, rows: 4, top: 0, data: [
            row(0, line), row(1, ""), row(2, "abc def", wrapped: true), row(3, "ghi jk"),
        ])))
    }

    private func word(_ row: Int64, _ column: Int) -> String? {
        grid.word(row: row, column: column).map { grid.text(in: $0) }
    }

    @Test func wordCharactersRunTogetherPunctuationIncluded() {
        #expect(word(0, 0) == "ls")
        // Slashes and dots are word characters: a path selects whole.
        #expect(word(0, 6) == "/usr/bin")
        #expect(word(0, 13) == "foo")
    }

    @Test func bracketsAndQuotesAreSelectedAlone() {
        #expect(word(0, 12) == "(")
        #expect(word(0, 16) == ")")
        #expect(word(0, 18) == "\"")
        #expect(word(0, 20) == "bar")
    }

    @Test func blanksSelectTheirRun() {
        let blanks = grid.word(row: 0, column: 24)
        #expect(blanks == range(at(0, 23), at(0, 25)))
    }

    @Test func pastTheRowsEndTheLastWordIsSelected() {
        #expect(word(0, 39) == "end")
        #expect(grid.word(row: 1, column: 3) == nil)
        #expect(grid.word(row: 9, column: 0) == nil)
    }

    @Test func aWordContinuesAcrossAWrap() {
        // In a pane 40 wide the wrapped row is padded with blanks after "abc def", so the word
        // stops at the row's text; in a pane 7 wide "def" runs into the next row.
        #expect(word(2, 5) == "def")
        let narrow = TerminalTextGrid(store: store(frame(cols: 7, rows: 2, top: 0, data: [
            row(0, "abc def", wrapped: true), row(1, "ghi jk"),
        ])))
        let wrappedWord = narrow.word(row: 1, column: 1)
        #expect(wrappedWord == range(at(0, 4), at(1, 3)))
        #expect(wrappedWord.map { narrow.text(in: $0) } == "defghi")
    }
}

// MARK: Live output

@Suite struct TerminalSelectionFollowTests {
    @Test func theSelectionStaysOnItsStableRowsAsOutputMovesTheViewport() {
        var pane = store(frame(cols: 10, rows: 4, top: 100, scrollbackTop: 90, data: [
            row(100, "$ ls"), row(101, "a b"), row(102, "$"), row(103, ""),
        ]))
        let selection = TerminalSelection(range: range(at(101, 0), at(102, 1)), store: pane)
        let geometry = TerminalSelectionGeometry(
            origin: .zero, cellWidth: 8, cellHeight: 16, displayTop: 100, viewSize: CGSize(width: 80, height: 64))
        #expect(geometry.selectionRects(for: selection.range, in: pane).first?.rect.minY == 16)

        // Two lines of output scroll the pane: rows 101 and 102 keep their text, now higher up.
        pane.apply(frame(cols: 10, rows: 4, top: 102, scrollbackTop: 90, data: [
            row(102, "$"), row(103, "x"), row(104, "y"), row(105, "$"),
        ]))
        let followed = selection.following(pane)
        #expect(followed == selection)
        #expect(TerminalTextGrid(store: pane).text(in: selection.range) == "a b\n$")
        var live = geometry
        live.displayTop = 102
        let rects = live.selectionRects(for: selection.range, in: pane)
        #expect(rects.map(\.rect.minY) == [0])
        #expect(rects.first?.containsEnd == true)
    }

    @Test func aNewLayoutEpochEndsTheSelection() {
        var pane = store(frame(cols: 10, rows: 4, top: 100, data: [row(100, "$ ls"), row(101, "a b")]))
        let selection = TerminalSelection(range: range(at(100, 0), at(101, 3)), store: pane)
        pane.apply(frame(cols: 12, rows: 4, top: 100, epoch: 2, data: [row(100, "$ ls"), row(101, "a b")]))
        #expect(selection.following(pane) == nil)
    }

    @Test func rowsLeavingTheScrollbackEndTheSelection() {
        var pane = scrolledPane()
        let selection = TerminalSelection(range: range(at(96, 0), at(100, 2)), store: pane)
        pane.apply(frame(cols: 10, rows: 4, top: 100, scrollbackTop: 97, data: [
            row(100, "$ ls"), row(101, "a b"), row(102, "$"), row(103, ""),
        ]))
        #expect(selection.following(pane) == nil)
    }
}

// MARK: Handles

@Suite struct TerminalSelectionHandleTests {
    @Test func aTouchNearAnEndTakesItsHandle() {
        let geometry = TerminalSelectionGeometry(
            origin: .zero, cellWidth: 8, cellHeight: 16, displayTop: 0, viewSize: CGSize(width: 400, height: 400))
        let selected = range(at(2, 4), at(5, 10))
        // The start's knob sits above its caret (x 32, rows 32…48), the end's below (x 80, 80…96).
        #expect(geometry.handle(near: CGPoint(x: 34, y: 22), range: selected, in: PaneRowStore()) == .start)
        #expect(geometry.handle(near: CGPoint(x: 78, y: 104), range: selected, in: PaneRowStore()) == .end)
        #expect(geometry.handle(near: CGPoint(x: 200, y: 60), range: selected, in: PaneRowStore()) == nil)
    }
}
