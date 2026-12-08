import CoreGraphics
import IWezRender
import Testing
@testable import IWezUI

@Suite struct TerminalViewportTests {
    /// An 80×40 grid of 10×20 pt cells (800×800) in a 400×600 view, with 100 scrollback rows.
    private func tallViewport() -> TerminalViewport {
        var viewport = TerminalViewport()
        viewport.update(
            viewSize: CGSize(width: 400, height: 600), contentSize: CGSize(width: 800, height: 800), cellWidth: 10,
            cellHeight: 20, maxScrollbackRows: 100)
        return viewport
    }

    @Test func opensAtTheLiveBottomLeft() {
        let viewport = tallViewport()
        #expect(viewport.surfaceOrigin == CGPoint(x: 0, y: -200))
        #expect(viewport.isLive)
        #expect(viewport.canPanHorizontally)
    }

    @Test func scrollingUpPansTheGridThenEntersScrollbackByWholeRows() {
        var viewport = tallViewport()
        viewport.scroll(by: 150)
        #expect(viewport.surfaceOrigin.y == -50)
        #expect(viewport.scrollbackRows == 0)

        viewport.scroll(by: 50 + 3 * 20 + 4)
        #expect(viewport.surfaceOrigin.y == 0)
        #expect(viewport.scrollbackRows == 3)

        viewport.scroll(by: 100_000)
        #expect(viewport.scrollbackRows == 100)
        #expect(viewport.distanceFromBottom == viewport.maxDistance)

        viewport.scroll(by: -100_000)
        #expect(viewport.isLive)
        #expect(viewport.surfaceOrigin.y == -200)
    }

    @Test func aGridShorterThanTheViewSitsAtTheTop() {
        var viewport = TerminalViewport()
        viewport.update(
            viewSize: CGSize(width: 400, height: 600), contentSize: CGSize(width: 400, height: 300), cellWidth: 5,
            cellHeight: 20, maxScrollbackRows: 10)
        #expect(viewport.surfaceOrigin == .zero)
        #expect(!viewport.canPanHorizontally)
        viewport.scroll(by: 40)
        #expect(viewport.scrollbackRows == 2)
        #expect(viewport.surfaceOrigin == .zero)
    }

    @Test func panningStaysInsideTheGrid() {
        var viewport = tallViewport()
        viewport.pan(by: -250)
        #expect(viewport.surfaceOrigin.x == -250)
        viewport.pan(by: -1000)
        #expect(viewport.surfaceOrigin.x == -400)
        viewport.pan(by: 5000)
        #expect(viewport.surfaceOrigin.x == 0)
    }

    @Test func followingTheCursorPansTheLeastWithAMargin() {
        var viewport = tallViewport()
        // Column 60 (600–610 pt) is off the right edge of the 0–400 view: pan so it ends 40 pt in.
        viewport.reveal(column: 60, row: 39)
        #expect(viewport.x == 250)
        #expect(viewport.surfaceOrigin.y == -200)
        // Back to column 2: the margin clamps at the grid's left edge.
        viewport.reveal(column: 2, row: 39)
        #expect(viewport.x == 0)
        // A cursor on row 3 (60–80 pt) is above the shown 200–800 pt: scroll up to it.
        viewport.reveal(column: 0, row: 3)
        #expect(viewport.surfaceOrigin.y == -60)
        #expect(viewport.isLive)
    }

    @Test func followingTheCursorNeverLeavesScrollback() {
        var viewport = tallViewport()
        viewport.scroll(by: 200 + 10 * 20)
        viewport.reveal(column: 0, row: 39)
        #expect(viewport.scrollbackRows == 10)
    }

    /// The stable row (with a fraction for a partly shown row) at the view's top edge, for a live
    /// viewport starting at stable row `liveTop`.
    private func rowAtViewTop(_ viewport: TerminalViewport, liveTop: Int64) -> CGFloat {
        CGFloat(liveTop - Int64(viewport.scrollbackRows)) + -viewport.surfaceOrigin.y / viewport.cellHeight
    }

    /// New output moved the live viewport down `rows` rows: the scrollback grew by as much.
    private func advance(_ viewport: inout TerminalViewport, rows: Int, scrollback: inout Int) {
        scrollback += rows
        viewport.update(
            viewSize: viewport.viewSize, contentSize: viewport.contentSize, cellWidth: viewport.cellWidth,
            cellHeight: viewport.cellHeight, maxScrollbackRows: scrollback)
        viewport.liveViewportMoved(byRows: rows)
    }

    @Test func aViewScrolledUpInsideTheGridStaysOnItsRowsWhileOutputArrives() {
        var viewport = tallViewport()
        viewport.setCursorFollowingMode(true)
        var liveTop: Int64 = 3000
        var scrollback = 100
        viewport.scroll(by: 100)
        let shown = rowAtViewTop(viewport, liveTop: liveTop)
        #expect(shown == 3005)
        for _ in 0..<4 {
            liveTop += 3
            advance(&viewport, rows: 3, scrollback: &scrollback)
            #expect(rowAtViewTop(viewport, liveTop: liveTop) == shown)
        }
        // The view crossed from the grid into scrollback, still on the same rows.
        #expect(viewport.scrollbackRows == 7)
        #expect(!viewport.followsCursor)
    }

    @Test func aViewInScrollbackStaysOnItsRowsWhileOutputArrives() {
        var viewport = tallViewport()
        var liveTop: Int64 = 3000
        var scrollback = 100
        viewport.scroll(by: 200 + 10 * 20)
        #expect(rowAtViewTop(viewport, liveTop: liveTop) == 2990)
        for rows in [1, 7, 20] {
            liveTop += Int64(rows)
            advance(&viewport, rows: rows, scrollback: &scrollback)
            #expect(rowAtViewTop(viewport, liveTop: liveTop) == 2990)
        }
    }

    @Test func atTheLiveBottomTheViewFollowsTheOutput() {
        var viewport = tallViewport()
        var scrollback = 100
        advance(&viewport, rows: 5, scrollback: &scrollback)
        #expect(viewport.isAtLiveBottom)
        #expect(viewport.surfaceOrigin.y == -200)
    }

    @Test func aViewFollowingTheCursorIsPlacedByTheCursorNotByTheRows() {
        var viewport = tallViewport()
        viewport.setCursorFollowingMode(true)
        viewport.reveal(column: 0, row: 3)
        let distance = viewport.distanceFromBottom
        var scrollback = 100
        advance(&viewport, rows: 4, scrollback: &scrollback)
        #expect(viewport.distanceFromBottom == distance)
        #expect(viewport.followsCursor)
    }

    @Test func scrollingAwayStopsFollowingAndComingBackResumesIt() {
        var viewport = tallViewport()
        viewport.setCursorFollowingMode(true)
        #expect(viewport.followsCursor)
        viewport.scroll(by: 30)
        #expect(!viewport.followsCursor)
        viewport.scroll(by: -10)
        #expect(!viewport.followsCursor)
        viewport.scroll(by: -100)
        #expect(viewport.isAtLiveBottom)
        #expect(viewport.followsCursor)
        // Dragging further down at the bottom changes nothing.
        viewport.scroll(by: -50)
        #expect(viewport.followsCursor)
    }

    @Test func panningStopsFollowingUntilTheViewComesBackToTheBottom() {
        var viewport = tallViewport()
        viewport.setCursorFollowingMode(true)
        viewport.pan(by: 50)
        // At the left edge already: nothing moved, still following.
        #expect(viewport.followsCursor)
        viewport.pan(by: -50)
        #expect(!viewport.followsCursor)
        viewport.scroll(by: 40)
        viewport.scroll(by: -40)
        #expect(viewport.followsCursor)
    }

    @Test func onlyAModeThatFollowsTheCursorResumesFollowing() {
        var viewport = tallViewport()
        viewport.setCursorFollowingMode(false)
        viewport.scroll(by: 40)
        viewport.scroll(by: -40)
        #expect(!viewport.followsCursor)

        viewport.setCursorFollowingMode(true)
        viewport.stopFollowingCursor()
        #expect(!viewport.followsCursor)
        viewport.showBottomLeft()
        #expect(viewport.followsCursor)
    }

    /// Fit-width: the 40-row grid (5×10 pt cells) fits in the 400×600 view, with 100 scrollback rows.
    private func fitWidthViewport() -> TerminalViewport {
        var viewport = TerminalViewport()
        viewport.update(
            viewSize: CGSize(width: 400, height: 600), contentSize: CGSize(width: 400, height: 400), cellWidth: 5,
            cellHeight: 10, maxScrollbackRows: 100)
        viewport.setCursorFollowingMode(false)
        return viewport
    }

    @Test func fitWidthAtTheLiveBottomStaysThereWhileOutputAdvances() {
        var viewport = fitWidthViewport()
        var scrollback = 100
        for rows in [1, 3, 12] {
            advance(&viewport, rows: rows, scrollback: &scrollback)
            #expect(viewport.isAtLiveBottom)
            #expect(viewport.scrollbackRows == 0)
            #expect(viewport.visibleRows == 0..<40)
        }
    }

    @Test func aSubRowOffsetPastTheGridStillShowsTheLiveBottom() {
        var viewport = fitWidthViewport()
        var scrollback = 100
        // Less than half a row: the renderer shows no scrollback row, so the view is live.
        viewport.scroll(by: 4)
        #expect(viewport.isAtLiveBottom)
        advance(&viewport, rows: 5, scrollback: &scrollback)
        #expect(viewport.scrollbackRows == 0)
        viewport.settle()
        #expect(viewport.distanceFromBottom == 0)
        // Half a row or more shows a scrollback row: the view is scrolled back and anchored.
        viewport.scroll(by: 6)
        #expect(!viewport.isAtLiveBottom)
        #expect(viewport.scrollbackRows == 1)
        advance(&viewport, rows: 5, scrollback: &scrollback)
        #expect(viewport.scrollbackRows == 6)
    }

    @Test func aSubRowOffsetInsideTheGridIsAPixelShiftAndStaysAnchored() {
        var viewport = tallViewport()
        var scrollback = 100
        viewport.scroll(by: 4)
        #expect(!viewport.isAtLiveBottom)
        advance(&viewport, rows: 2, scrollback: &scrollback)
        #expect(viewport.distanceFromBottom == 44)
    }

    @Test func slowDragsPastTheGridAddUp() {
        var viewport = fitWidthViewport()
        for _ in 0..<4 { viewport.scroll(by: 3) }
        #expect(viewport.scrollbackRows == 1)
    }

    @Test func doubleTappingToFitWidthAndBackRestoresTheSameRows() {
        var viewport = tallViewport()
        viewport.setCursorFollowingMode(true)
        viewport.showBottomLeft()
        let oneToOneRows = viewport.visibleRows
        #expect(oneToOneRows == 10..<40)

        viewport.update(
            viewSize: viewport.viewSize, contentSize: CGSize(width: 400, height: 400), cellWidth: 5, cellHeight: 10,
            maxScrollbackRows: 100)
        viewport.setCursorFollowingMode(false)
        viewport.showBottomLeft()
        #expect(viewport.isAtLiveBottom)
        #expect(viewport.visibleRows == 0..<40)
        var scrollback = 100
        advance(&viewport, rows: 3, scrollback: &scrollback)
        #expect(viewport.isAtLiveBottom)

        viewport.update(
            viewSize: viewport.viewSize, contentSize: CGSize(width: 800, height: 800), cellWidth: 10, cellHeight: 20,
            maxScrollbackRows: scrollback)
        viewport.setCursorFollowingMode(true)
        viewport.showBottomLeft()
        #expect(viewport.isAtLiveBottom)
        #expect(viewport.visibleRows == oneToOneRows)
    }

    @Test func aNewLayoutReturnsToTheLiveBottom() {
        var viewport = tallViewport()
        viewport.setCursorFollowingMode(true)
        viewport.scroll(by: 300)
        viewport.returnToLiveBottom()
        #expect(viewport.isAtLiveBottom)
        #expect(viewport.followsCursor)
    }

    @Test func visibleRowsAreTheRowsIntersectingTheView() {
        var viewport = tallViewport()
        #expect(viewport.visibleRows == 10..<40)
        viewport.scroll(by: 110)
        #expect(viewport.visibleRows == 4..<35)
    }

    @Test func pinchKeepsThePointUnderTheFingers() {
        var viewport = tallViewport()
        viewport.pan(by: -100)
        let focal = CGPoint(x: 200, y: 300)
        let gridPointBefore = CGPoint(x: focal.x - viewport.surfaceOrigin.x, y: focal.y - viewport.surfaceOrigin.y)
        viewport.rescale(
            by: 1.5, around: focal, contentSize: CGSize(width: 1200, height: 1200), cellWidth: 15, cellHeight: 30,
            maxScrollbackRows: 100)
        let gridPointAfter = CGPoint(x: focal.x - viewport.surfaceOrigin.x, y: focal.y - viewport.surfaceOrigin.y)
        #expect(gridPointAfter.x == gridPointBefore.x * 1.5)
        #expect(gridPointAfter.y == gridPointBefore.y * 1.5)
    }

    @Test func pinchInScrollbackKeepsTheScrollbackRows() {
        var viewport = tallViewport()
        viewport.scroll(by: 200 + 7 * 20)
        viewport.rescale(
            by: 2, around: CGPoint(x: 10, y: 10), contentSize: CGSize(width: 1600, height: 1600), cellWidth: 20,
            cellHeight: 40, maxScrollbackRows: 100)
        #expect(viewport.scrollbackRows == 7)
    }

    // MARK: Rows in use

    /// Fit-width beside the iPad sidebar (§7.4, §7.7): `cols × rows` cells of `cell` points in an
    /// 890-point-wide view `viewHeight` tall, following no cursor, at the live bottom.
    private func padFitWidth(cols: Int, rows: Int, cell: CGSize, viewHeight: CGFloat, scrollback: Int = 0) -> TerminalViewport {
        var viewport = TerminalViewport()
        viewport.update(
            viewSize: CGSize(width: 890, height: viewHeight),
            contentSize: CGSize(width: CGFloat(cols) * cell.width, height: CGFloat(rows) * cell.height),
            cellWidth: cell.width, cellHeight: cell.height, maxScrollbackRows: scrollback)
        viewport.setCursorFollowingMode(false)
        viewport.showBottomLeft()
        return viewport
    }

    @Test func blankRowsBelowTheOutputNeverPushItsFirstRowsOutOfTheView() {
        // A 40×16 pane printing six rows: 16 rows of 42 pt are taller than the 595 pt view.
        var pane = padFitWidth(cols: 40, rows: 16, cell: CGSize(width: 22, height: 42), viewHeight: 595)
        pane.setRowsInUse(6)
        #expect(pane.surfaceOrigin.y == 0)
        #expect(pane.visibleRows == 0..<15)
        #expect(pane.isAtLiveBottom)

        // An 80×24 shell with three rows in use, in the 150 pt left above the soft keyboard.
        var typing = padFitWidth(cols: 80, rows: 24, cell: CGSize(width: 11, height: 21), viewHeight: 150)
        typing.setRowsInUse(3)
        #expect(typing.visibleRows == 0..<8)
    }

    @Test func atTheLiveBottomTheLowestRowInUseStaysInSight() {
        var viewport = padFitWidth(cols: 80, rows: 24, cell: CGSize(width: 11, height: 21), viewHeight: 150)
        viewport.setRowsInUse(3)
        viewport.setRowsInUse(20)
        // The bottom of row 19 (420 pt) at the view's bottom edge (150 pt).
        #expect(viewport.surfaceOrigin.y == -270)
        #expect(viewport.visibleRows.upperBound == 20)
        viewport.setRowsInUse(24)
        #expect(viewport.surfaceOrigin.y == -354)
        // Clearing the pane brings its first rows back.
        viewport.setRowsInUse(1)
        #expect(viewport.surfaceOrigin.y == 0)
    }

    @Test func aViewScrolledAwayStaysOnItsRowsWhileTheRowsInUseChange() {
        var viewport = padFitWidth(
            cols: 80, rows: 24, cell: CGSize(width: 11, height: 21), viewHeight: 150, scrollback: 100)
        viewport.setRowsInUse(20)
        viewport.scroll(by: 102)
        let insideGrid = rowAtViewTop(viewport, liveTop: 0)
        #expect(insideGrid == 8)
        viewport.setRowsInUse(24)
        #expect(rowAtViewTop(viewport, liveTop: 0) == insideGrid)
        #expect(!viewport.isAtLiveBottom)

        viewport.scroll(by: viewport.verticalSlack - viewport.distanceFromBottom + 5 * 21)
        #expect(viewport.scrollbackRows == 5)
        viewport.setRowsInUse(12)
        #expect(viewport.scrollbackRows == 5)
    }

    /// One live frame of `rows` rows from stable row 100 holding `texts` by viewport row, the
    /// cursor on viewport row `cursorRow`.
    private func store(rows: Int, cursorRow: Int, texts: [Int: String]) -> PaneRowStore {
        let top: Int64 = 100
        var store = PaneRowStore()
        store.apply(PaneFrame(
            pane: 1, seq: 1, flags: PaneFrame.frameFull, cols: 10, rows: UInt16(rows), top: top, cursorX: 0,
            cursorRow: top + Int64(cursorRow), cursorVisible: true, cursorShape: 0, modeBits: 0, layoutEpoch: 1,
            scrollbackTop: 0, inputSerial: 0, invalidations: [],
            rowsData: texts.sorted { $0.key < $1.key }.map {
                PaneFrame.Row(row: top + Int64($0.key), bits: 0, text: $0.value, runs: [])
            }))
        return store
    }

    @Test func rowsInUseReachTheLowestTextRowOrTheCursorRow() {
        // Styled blanks keep their text; plain blank rows arrive empty.
        let texts = [0: "$ echo ui", 1: "ui", 2: "$", 3: "", 4: "  ", 5: ""]
        #expect(TerminalViewport.rowsInUse(of: store(rows: 8, cursorRow: 2, texts: texts)) == 5)
        #expect(TerminalViewport.rowsInUse(of: store(rows: 8, cursorRow: 6, texts: texts)) == 7)
        #expect(TerminalViewport.rowsInUse(of: store(rows: 8, cursorRow: 7, texts: [7: "last"])) == 8)
        #expect(TerminalViewport.rowsInUse(of: store(rows: 8, cursorRow: 0, texts: [:])) == 1)
        #expect(TerminalViewport.rowsInUse(of: PaneRowStore()) == 0)
    }

    /// Cell width and height snap to whole pixels separately, so a pinch scales them by different
    /// factors (here 1.5 and 1.25).
    @Test func pinchWithUnequalCellRatiosKeepsTheScrollbackRows() {
        var viewport = tallViewport()
        viewport.scroll(by: 200 + 50 * 20)
        viewport.rescale(
            by: 1.5, around: CGPoint(x: 10, y: 10), contentSize: CGSize(width: 1200, height: 1000), cellWidth: 15,
            cellHeight: 25, maxScrollbackRows: 100)
        #expect(viewport.scrollbackRows == 50)
    }

    @Test func pinchWithUnequalCellRatiosKeepsThePointUnderTheFingers() {
        var viewport = tallViewport()
        viewport.pan(by: -100)
        let focal = CGPoint(x: 200, y: 300)
        let gridPointBefore = CGPoint(x: focal.x - viewport.surfaceOrigin.x, y: focal.y - viewport.surfaceOrigin.y)
        viewport.rescale(
            by: 1.5, around: focal, contentSize: CGSize(width: 1200, height: 1000), cellWidth: 15, cellHeight: 25,
            maxScrollbackRows: 100)
        let gridPointAfter = CGPoint(x: focal.x - viewport.surfaceOrigin.x, y: focal.y - viewport.surfaceOrigin.y)
        #expect(gridPointAfter.x == gridPointBefore.x * 1.5)
        #expect(gridPointAfter.y == gridPointBefore.y * 1.25)
    }
}

@Suite struct ScrollbackPlannerTests {
    private func frame(
        flags: UInt8, top: Int64, scrollbackTop: Int64 = 0, invalidations: [PaneFrame.RowRange] = [], rows: Range<Int64>
    ) -> PaneFrame {
        PaneFrame(
            pane: 1, seq: 1, flags: flags, cols: 10, rows: 24, top: top, cursorX: 0, cursorRow: top,
            cursorVisible: true, cursorShape: 0, modeBits: 0, layoutEpoch: 1, scrollbackTop: scrollbackTop,
            inputSerial: 0, invalidations: invalidations,
            rowsData: rows.map { PaneFrame.Row(row: $0, bits: 0, text: "r\($0)", runs: []) })
    }

    /// A store whose viewport starts at `top` and that caches `cached` (viewport and above).
    private func store(top: Int64, scrollbackTop: Int64 = 0, cached: Range<Int64>) -> PaneRowStore {
        var store = PaneRowStore()
        store.apply(frame(flags: PaneFrame.frameFull, top: top, scrollbackTop: scrollbackTop, rows: top..<(top + 24)))
        store.apply(frame(flags: PaneFrame.frameScrollback, top: top, scrollbackTop: scrollbackTop, rows: cached))
        return store
    }

    @Test func asksForOlderRowsWithinAScreenOfTheOldestCachedRow() {
        let request = ScrollbackPlanner.request(displayTop: 1030, visibleRows: 40, store: store(top: 1100, cached: 1000..<1100))
        #expect(request?.beforeRow == 1000)
        #expect(request?.count == 200)
    }

    @Test func waitsWhileTheCachedRowsReachFarEnough() {
        #expect(ScrollbackPlanner.request(displayTop: 1040, visibleRows: 40, store: store(top: 1100, cached: 1000..<1100)) == nil)
    }

    @Test func neverAsksPastTheServersOldestRow() {
        #expect(ScrollbackPlanner.request(displayTop: 10, visibleRows: 40, store: store(top: 100, cached: 0..<100)) == nil)
        let partial = store(top: 100, scrollbackTop: 20, cached: 50..<100)
        #expect(ScrollbackPlanner.request(displayTop: 60, visibleRows: 40, store: partial)?.count == 30)
        #expect(ScrollbackPlanner.request(displayTop: 60, visibleRows: 40, store: PaneRowStore()) == nil)
    }

    /// A burst of output left a hole: the store holds 0..<123 (fetched scrollback and the old
    /// viewport), then nothing until the new viewport 200..<224.
    private func storeWithAHole() -> PaneRowStore {
        var holed = store(top: 100, cached: 0..<100)
        holed.apply(frame(flags: 0, top: 200, invalidations: [PaneFrame.RowRange(start: 123, end: 200)], rows: 200..<224))
        return holed
    }

    @Test func fillsAHoleBetweenTwoCachedRanges() {
        var store = storeWithAHole()
        #expect(store.row(122) != nil && store.row(123) == nil && store.row(199) == nil && store.row(200) != nil)
        // Rows 150..<174 are on screen, inside the hole: the newest missing row on screen first.
        let inHole = ScrollbackPlanner.request(displayTop: 150, visibleRows: 24, store: store)
        #expect(inHole?.beforeRow == 174)
        #expect(inHole?.count == 174)
        // Rows 190..<214 are on screen: the hole's newest rows.
        let belowHole = ScrollbackPlanner.request(displayTop: 190, visibleRows: 24, store: store)
        #expect(belowHole?.beforeRow == 200)
        #expect(belowHole?.count == 200)
        // The reply fills the hole: nothing more to ask for there.
        store.apply(frame(flags: PaneFrame.frameScrollback, top: 200, rows: 0..<200))
        #expect(ScrollbackPlanner.request(displayTop: 150, visibleRows: 24, store: store) == nil)
        #expect(ScrollbackPlanner.request(displayTop: 190, visibleRows: 24, store: store) == nil)
    }
}
