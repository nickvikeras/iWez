import CoreGraphics
import IWezRender
import Testing
@testable import IWezUI

/// The m2 exercise's "dictation at the cursor" judgement (§10.5), on the pane view's own geometry.
@Suite struct ExerciseCaretPlacementTests {
    private static let cell = CellMetrics(fontSize: 12, scale: 3)

    /// A pane of `rows` rows, 80 columns, with the cursor on its last row.
    private static func store(rows: Int) -> PaneRowStore {
        var store = PaneRowStore()
        store.apply(PaneFrame(
            pane: 7, seq: 1, flags: PaneFrame.frameFull, cols: 80, rows: UInt16(rows), top: 0, cursorX: 3,
            cursorRow: Int64(rows - 1), cursorVisible: true, cursorShape: 0, modeBits: 0, layoutEpoch: 1,
            scrollbackTop: 0, inputSerial: 0, invalidations: [], rowsData: []))
        return store
    }

    /// The cursor's cell where the pane view draws it: the grid at the live bottom of a view of
    /// `size`, as `TerminalPaneUIView` lays it out.
    private static func cursorRect(in size: CGSize, store: PaneRowStore) -> CGRect? {
        var viewport = TerminalViewport()
        viewport.update(
            viewSize: size, contentSize: cell.contentSize(columns: store.cols, rows: store.rows),
            cellWidth: cell.cellWidth, cellHeight: cell.cellHeight, maxScrollbackRows: 0)
        viewport.setRowsInUse(TerminalViewport.rowsInUse(of: store))
        viewport.returnToLiveBottom()
        let geometry = TerminalSelectionGeometry(
            origin: viewport.surfaceOrigin, cellWidth: cell.cellWidth, cellHeight: cell.cellHeight,
            displayTop: store.top, viewSize: size)
        return geometry.cursorRect(of: store)
    }

    /// An iPhone at 1:1: the grid is taller than the view, so the cursor's row sits flush with the
    /// view's bottom edge. Every such layout has the caret at the cursor, inside the pane.
    @Test func aCursorFlushWithThePanesBottomEdgeIsInThePane() {
        var judged = 0
        for rows in 24...64 {
            let store = Self.store(rows: rows)
            for pixels in 1200...1900 {
                let size = CGSize(width: 402, height: CGFloat(pixels) / 3)
                guard CGFloat(rows) * Self.cell.cellHeight > size.height,
                      let cursor = Self.cursorRect(in: size, store: store)
                else { continue }
                let placement = ExerciseCaretPlacement(
                    marked: cursor, caret: CGRect(x: cursor.minX, y: cursor.minY, width: 0, height: cursor.height),
                    cursor: cursor, pane: CGRect(origin: .zero, size: size), cell: Self.cell)
                judged += 1
                guard placement.atCursor else {
                    Issue.record("rows=\(rows) height=\(size.height) cursor=\(cursor): \(placement.details)")
                    return
                }
            }
        }
        #expect(judged > 1000)
    }

    /// The edge tolerance is for rounding only: a cursor cut by the pane's edge is not in it.
    @Test func aCursorPartlyOutsideThePaneIsNot() {
        let pane = CGRect(x: 0, y: 0, width: 402, height: 400)
        let cursor = CGRect(
            x: 10, y: pane.maxY - Self.cell.cellHeight / 2, width: Self.cell.cellWidth, height: Self.cell.cellHeight)
        let placement = ExerciseCaretPlacement(marked: cursor, caret: cursor, cursor: cursor, pane: pane, cell: Self.cell)
        #expect(placement.inPane == false)
        #expect(placement.oneCell == true)
        #expect(!placement.atCursor)
    }

    /// Without a cursor on screen there is nothing to be at.
    @Test func noCursorIsNotAtTheCursor() {
        let caret = CGRect(x: 10, y: 10, width: 0, height: Self.cell.cellHeight)
        let placement = ExerciseCaretPlacement(
            marked: caret, caret: caret, cursor: nil, pane: CGRect(x: 0, y: 0, width: 402, height: 400), cell: Self.cell)
        #expect(!placement.atCursor)
        #expect(placement.inPane == nil)
        #expect(placement.oneCell == nil)
    }
}
