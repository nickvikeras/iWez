import CoreGraphics
import IWezRender

/// Where the pane view draws the rows (DESIGN §7.3 content gestures, §7.4 zoom), for mapping view
/// points to text positions and back: the displayed top row's top-left corner, the cell size on
/// screen (the renderer's metrics times a pinch's live scale) and the view's size. Column ↔ x
/// mappings take the pane's rows, because the renderer draws `DOUBLE_WIDTH` and double-height
/// rows with each cell two cell widths wide (§6.5, `RowScale`).
struct TerminalSelectionGeometry: Equatable, Sendable {
    /// The view point of column 0 of ``displayTop``.
    var origin: CGPoint
    var cellWidth: CGFloat
    var cellHeight: CGFloat
    /// The stable row drawn at ``origin`` (the renderer's `displayTop`).
    var displayTop: Int64
    var viewSize: CGSize

    /// The stable row under the view's `y`.
    func row(atY y: CGFloat) -> Int64 {
        displayTop + Int64(((y - origin.y) / max(cellHeight, 0.01)).rounded(.down))
    }

    /// How the renderer lays out one row's columns (§6.5).
    private struct RowColumns {
        /// One column's width in the view.
        var width: CGFloat
        /// How many columns the renderer shows: `cols / 2` on a doubled row, nil (no limit) on
        /// the others.
        var drawn: Int?

        func clamped(_ column: Int) -> Int { drawn.map { min(column, $0) } ?? column }
    }

    private func columns(of row: Int64, in store: PaneRowStore) -> RowColumns {
        let scale = RowScale(rowBits: store.row(row)?.bits ?? 0).x
        return RowColumns(width: cellWidth * scale, drawn: scale > 1 ? store.cols / Int(scale) : nil)
    }

    /// The view's `x` in `columns` from column 0, at most the row's drawn columns.
    private func columnOffset(atX x: CGFloat, _ columns: RowColumns) -> Double {
        let offset = Double((x - origin.x) / max(columns.width, 0.01))
        return columns.drawn.map { min(offset, Double($0)) } ?? offset
    }

    /// The top of `row` in the view.
    func top(of row: Int64) -> CGFloat {
        origin.y + CGFloat(row - displayTop) * cellHeight
    }

    /// The cells `columns` of `row` where the renderer draws them.
    func rect(row: Int64, columns range: Range<Int>, in store: PaneRowStore) -> CGRect {
        let columns = columns(of: row, in: store)
        let lower = columns.clamped(range.lowerBound)
        let upper = columns.clamped(range.upperBound)
        return CGRect(
            x: origin.x + CGFloat(lower) * columns.width, y: top(of: row),
            width: CGFloat(upper - lower) * columns.width, height: cellHeight)
    }

    /// A zero-width caret at `position`, a row tall.
    func caretRect(for position: TerminalTextPosition, in store: PaneRowStore) -> CGRect {
        let columns = columns(of: position.row, in: store)
        return CGRect(
            x: origin.x + CGFloat(columns.clamped(position.column)) * columns.width, y: top(of: position.row),
            width: 0, height: cellHeight)
    }

    /// The stable rows that intersect the view.
    var shownRows: ClosedRange<Int64> {
        row(atY: 0)...row(atY: max(viewSize.height, 0.01) - 0.01)
    }

    /// The position nearest to the view point `point`.
    func position(at point: CGPoint, in grid: TerminalTextGrid) -> TerminalTextPosition {
        let row = row(atY: point.y)
        return grid.position(row: row, columnOffset: columnOffset(atX: point.x, columns(of: row, in: grid.store)))
    }

    /// The row and column of the cell under `point` (not rounded to the nearer edge); on a doubled
    /// row, at most its last drawn column.
    func cell(at point: CGPoint, in store: PaneRowStore) -> (row: Int64, column: Int) {
        let row = row(atY: point.y)
        let columns = columns(of: row, in: store)
        let column = Int(columnOffset(atX: point.x, columns).rounded(.down))
        return (row, columns.drawn.map { min(column, max($0 - 1, 0)) } ?? column)
    }

    /// One highlight rectangle per shown row of `range`: from the range's start (or the row's
    /// left edge) to its end on the last row, or to the pane's right edge on rows whose line
    /// continues. Rows off screen get none.
    func selectionRects(for range: TerminalTextRange, in store: PaneRowStore) -> [SelectionRect] {
        let cols = store.cols
        let shown = shownRows
        let first = max(range.start.row, shown.lowerBound)
        let last = min(range.end.row, shown.upperBound)
        guard first <= last else { return [] }
        return (first...last).map { row in
            let lower = row == range.start.row ? range.start.column : 0
            let upper = row == range.end.row ? range.end.column : max(cols, lower)
            return SelectionRect(
                rect: rect(row: row, columns: lower..<max(upper, lower), in: store),
                containsStart: row == range.start.row, containsEnd: row == range.end.row)
        }
    }

    /// The cursor's cell (one column of its stable row), nil before the first frame or while
    /// no part of it is in the view.
    func cursorRect(of store: PaneRowStore) -> CGRect? {
        guard store.hasFrame else { return nil }
        let cell = rect(row: store.cursor.row, columns: store.cursor.x..<(store.cursor.x + 1), in: store)
        let view = CGRect(origin: .zero, size: viewSize)
        return cell.intersects(view) ? cell : nil
    }

    struct SelectionRect: Equatable, Sendable {
        var rect: CGRect
        var containsStart: Bool
        var containsEnd: Bool
    }

    /// The selection's two ends, where the system draws its handles: the start's knob above the
    /// caret, the end's below.
    enum Handle: Sendable, Equatable {
        case start
        case end
    }

    /// How far from a caret's edge a touch still takes its handle, in points (half of Apple's
    /// 44 pt minimum touch target).
    static let handleReach: CGFloat = 22

    /// The handle of `range` whose touch area holds `point` (the nearer one when both do): a
    /// column around each end's caret, stretched towards its knob.
    func handle(near point: CGPoint, range: TerminalTextRange, in store: PaneRowStore) -> Handle? {
        let reach = Self.handleReach
        let start = caretRect(for: range.start, in: store)
        let end = caretRect(for: range.end, in: store)
        let startArea = CGRect(
            x: start.minX - reach, y: start.minY - reach - 8, width: 2 * reach, height: start.height + reach + 8)
        let endArea = CGRect(x: end.minX - reach, y: end.minY, width: 2 * reach, height: end.height + reach + 8)
        switch (startArea.contains(point), endArea.contains(point)) {
        case (true, true):
            return hypot(point.x - start.minX, point.y - start.midY) <= hypot(point.x - end.minX, point.y - end.midY)
                ? .start : .end
        case (true, false): return .start
        case (false, true): return .end
        case (false, false): return nil
        }
    }
}

/// A selection over a pane's rows (DESIGN §10.5). It holds stable rows, so live output that moves
/// the viewport leaves it on the same text; a new layout epoch or another pane ends it (§5: rows
/// of another epoch are stale), as does its rows leaving the server's scrollback.
struct TerminalSelection: Equatable, Sendable {
    var range: TerminalTextRange
    let pane: UInt64
    let layoutEpoch: UInt32

    init(range: TerminalTextRange, store: PaneRowStore) {
        self.range = range
        pane = store.pane
        layoutEpoch = store.layoutEpoch
    }

    /// The selection once `store` holds the pane's rows; nil when the selected rows are gone.
    func following(_ store: PaneRowStore) -> TerminalSelection? {
        guard store.hasFrame, store.pane == pane, store.layoutEpoch == layoutEpoch,
              range.start.row >= store.scrollbackTop, range.end.row < store.viewport.upperBound
        else { return nil }
        return self
    }
}
