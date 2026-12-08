import CoreGraphics
import IWezRender

/// Where the view looks into a pane's grid (DESIGN §7.3 content gestures), in points.
///
/// The grid (the pane's `cols × rows` at the current font) can be wider and taller than the view.
/// Vertically, one position covers both the part of the grid below the view and the local
/// scrollback above the grid: ``distanceFromBottom`` is 0 at the live bottom, grows through the
/// grid's vertical slack, then through scrollback rows. Scrollback is shown in whole rows (the
/// renderer's scroll offset); while the view is in scrollback the grid's top is at the view's top.
///
/// The live bottom is the bottom of the lowest row in use (``rowsInUse``: text or the cursor), not
/// of the grid: blank rows below a pane's output never push its first rows out of a view shorter
/// than the grid (fit-width on iPad, §7.4, or the soft keyboard up). While the rows in use fit in
/// the view, the grid's top is at the view's top.
///
/// Three states decide what new output does to the view:
/// - following the cursor (1:1, §7.4): the view keeps the cursor cell in sight;
/// - at the live bottom: the view stays there;
/// - scrolled away from the live bottom: the view stays on the same stable rows while the live
///   bottom moves on (``liveViewportMoved(byRows:)``).
struct TerminalViewport: Equatable {
    private(set) var viewSize: CGSize = .zero
    private(set) var contentSize: CGSize = .zero
    private(set) var cellWidth: CGFloat = 1
    private(set) var cellHeight: CGFloat = 1
    private(set) var maxScrollbackRows = 0
    /// Grid rows from the top through the lowest row in use; nil counts every row.
    private(set) var rowsInUse: Int?
    /// The view's left edge in grid points.
    private(set) var x: CGFloat = 0
    /// How far the view's bottom edge is above the live bottom, in points.
    private(set) var distanceFromBottom: CGFloat = 0
    /// The zoom mode follows the cursor (1:1, §7.4).
    private(set) var cursorFollowingMode = false
    /// The view follows the cursor now: the mode follows it, and the user has not scrolled away
    /// from the live bottom or panned since the mode was chosen or the view came back to the bottom.
    private(set) var followsCursor = false

    /// Grid slack distances below this count as the live bottom.
    private static let bottomTolerance: CGFloat = 0.5

    /// Grid width that does not fit in the view.
    var horizontalSlack: CGFloat { max(0, contentSize.width - viewSize.width) }
    /// Height of the grid's rows in use that does not fit in the view.
    var verticalSlack: CGFloat {
        let usedHeight = rowsInUse.map { min(contentSize.height, CGFloat($0) * cellHeight) } ?? contentSize.height
        return max(0, usedHeight - viewSize.height)
    }
    var maxDistance: CGFloat { verticalSlack + CGFloat(maxScrollbackRows) * cellHeight }

    /// A horizontal drag pans (instead of paging) when the grid is wider than the view.
    var canPanHorizontally: Bool { horizontalSlack >= 0.5 }

    /// Rows shown above the live viewport (the renderer's scroll offset).
    var scrollbackRows: Int {
        let rows = ((distanceFromBottom - verticalSlack) / cellHeight).rounded()
        return Int(min(max(rows, 0), CGFloat(maxScrollbackRows)))
    }

    /// Showing the live viewport, not scrollback.
    var isLive: Bool { scrollbackRows == 0 }

    /// The view shows the live bottom, judged as the view and the renderer show it: the grid sits
    /// at its bottom position (within half a point) and no whole scrollback row is shown. A
    /// distance of less than half a row past the grid's slack still shows the live rows, because
    /// scrollback is shown in whole rows.
    var isAtLiveBottom: Bool {
        min(distanceFromBottom, verticalSlack) < Self.bottomTolerance && scrollbackRows == 0
    }

    /// Where the grid's top-left corner sits in the view.
    var surfaceOrigin: CGPoint {
        let y = distanceFromBottom >= verticalSlack ? 0 : -(verticalSlack - distanceFromBottom)
        return CGPoint(x: -x, y: y)
    }

    /// Grid rows (0-based from the displayed top row) that intersect the view.
    var visibleRows: Range<Int> {
        let rows = Int((contentSize.height / cellHeight).rounded())
        let top = -surfaceOrigin.y
        let first = Int((top / cellHeight).rounded(.down))
        let last = Int(((top + viewSize.height) / cellHeight).rounded(.up))
        let lower = min(max(first, 0), rows)
        return lower..<min(max(last, lower), rows)
    }

    mutating func update(viewSize: CGSize, contentSize: CGSize, cellWidth: CGFloat, cellHeight: CGFloat, maxScrollbackRows: Int) {
        self.viewSize = viewSize
        self.contentSize = contentSize
        self.cellWidth = max(cellWidth, 0.01)
        self.cellHeight = max(cellHeight, 0.01)
        self.maxScrollbackRows = max(maxScrollbackRows, 0)
        clamp()
    }

    /// The grid's rows in use changed (output or the cursor reached a lower row, or rows were
    /// cleared). At the live bottom the view follows the lowest row in use; scrolled away from it,
    /// the view stays on the same rows.
    mutating func setRowsInUse(_ rows: Int) {
        guard rows != rowsInUse else { return }
        let wasAtBottom = isAtLiveBottom
        let slackBefore = verticalSlack
        rowsInUse = rows
        if !wasAtBottom { distanceFromBottom += verticalSlack - slackBefore }
        clamp()
    }

    /// The live grid's rows in use: through the lowest viewport row holding text (styled blanks
    /// count, plain blanks do not), or through the cursor's row when that is lower.
    static func rowsInUse(of store: PaneRowStore) -> Int {
        let throughCursor = min(max(Int(clamping: store.cursor.row &- store.top &+ 1), 0), store.rows)
        var rows = store.rows
        while rows > throughCursor, store.row(store.top + Int64(rows - 1))?.text.isEmpty ?? true {
            rows -= 1
        }
        return rows
    }

    /// The user moved the content right by `dx` points. Panning the grid stops following the
    /// cursor.
    mutating func pan(by dx: CGFloat) {
        let before = x
        x -= dx
        clamp()
        if x != before { followsCursor = false }
    }

    /// The user moved the content down by `dy` points (towards older rows). Leaving the live
    /// bottom stops following the cursor; coming back to it resumes following in a mode that
    /// follows the cursor. Call ``settle()`` when the drag and its momentum end.
    mutating func scroll(by dy: CGFloat) {
        let wasAtBottom = isAtLiveBottom
        distanceFromBottom += dy
        clamp()
        if isAtLiveBottom {
            if !wasAtBottom { followsCursor = cursorFollowingMode }
        } else if dy != 0 {
            followsCursor = false
        }
    }

    /// A scroll ended: a view showing the live bottom lands exactly on it.
    mutating func settle() {
        if isAtLiveBottom { distanceFromBottom = 0 }
    }

    /// The zoom mode changed: whether it follows the cursor, which also starts or stops following.
    mutating func setCursorFollowingMode(_ follows: Bool) {
        cursorFollowingMode = follows
        followsCursor = follows
    }

    /// A pinch stops following the cursor until the mode is chosen again.
    mutating func stopFollowingCursor() {
        followsCursor = false
    }

    /// Takes back `saved`'s position and cursor following (a pinch that opened the overview,
    /// §7.3), keeping this viewport's current sizes. Rows that arrived since shift a view scrolled
    /// back into the scrollback by as many rows.
    mutating func restorePosition(from saved: TerminalViewport) {
        x = saved.x
        distanceFromBottom = saved.distanceFromBottom
        cursorFollowingMode = saved.cursorFollowingMode
        followsCursor = saved.followsCursor
        clamp()
    }

    /// The live bottom, left edge: the bottom-left corner of the grid's rows in use (§7.4 iPhone
    /// default).
    mutating func showBottomLeft() {
        x = 0
        distanceFromBottom = 0
        followsCursor = cursorFollowingMode
    }

    /// The pane's layout changed (new epoch): the rows the view was on are gone, so it goes back
    /// to the live bottom.
    mutating func returnToLiveBottom() {
        distanceFromBottom = 0
        followsCursor = cursorFollowingMode
        clamp()
    }

    /// The live viewport's top moved by `rows` stable rows (new output scrolled the pane). A view
    /// scrolled away from the live bottom and not following the cursor stays on the same stable
    /// rows; call after ``update(viewSize:contentSize:cellWidth:cellHeight:maxScrollbackRows:)``
    /// has the new scrollback depth.
    mutating func liveViewportMoved(byRows rows: Int) {
        guard rows != 0, !followsCursor, !isAtLiveBottom else { return }
        distanceFromBottom += CGFloat(rows) * cellHeight
        clamp()
    }

    /// Pans the least needed to show the cell at `column`, `row` (0-based in the live viewport),
    /// with a margin of up to four cells horizontally. Vertical movement stays within the live
    /// grid; in scrollback only the horizontal position follows.
    mutating func reveal(column: Int, row: Int) {
        let left = CGFloat(column) * cellWidth
        let right = left + cellWidth
        let margin = min(4 * cellWidth, viewSize.width / 4)
        if left < x + margin {
            x = left - margin
        } else if right > x + viewSize.width - margin {
            x = right - viewSize.width + margin
        }
        if isLive {
            let top = CGFloat(row) * cellHeight
            let bottom = top + cellHeight
            let shownTop = verticalSlack - min(distanceFromBottom, verticalSlack)
            if top < shownTop {
                distanceFromBottom = verticalSlack - top
            } else if bottom > shownTop + viewSize.height {
                distanceFromBottom = verticalSlack - (bottom - viewSize.height)
            }
            distanceFromBottom = min(max(distanceFromBottom, 0), verticalSlack)
        }
        clamp()
    }

    /// The font changed by `factor`, the cell width ratio (a pinch around `focal`, in view points):
    /// keeps the grid point under `focal` in place, and keeps the same scrollback rows when
    /// scrolled back. Cell widths and heights snap to pixels separately, so vertical positions
    /// scale by the cell height ratio instead.
    mutating func rescale(
        by factor: CGFloat, around focal: CGPoint, contentSize: CGSize, cellWidth: CGFloat, cellHeight: CGFloat,
        maxScrollbackRows: Int
    ) {
        let oldSlack = verticalSlack
        let oldDistance = distanceFromBottom
        let oldCellHeight = self.cellHeight
        let newX = (x + focal.x) * factor - focal.x
        let shownTop = oldSlack - oldDistance
        update(
            viewSize: viewSize, contentSize: contentSize, cellWidth: cellWidth, cellHeight: cellHeight,
            maxScrollbackRows: maxScrollbackRows)
        let verticalFactor = self.cellHeight / oldCellHeight
        x = newX
        if oldDistance <= oldSlack {
            distanceFromBottom = verticalSlack - ((shownTop + focal.y) * verticalFactor - focal.y)
        } else {
            distanceFromBottom = verticalSlack + (oldDistance - oldSlack) * verticalFactor
        }
        clamp()
    }

    private mutating func clamp() {
        x = min(max(x, 0), horizontalSlack)
        distanceFromBottom = min(max(distanceFromBottom, 0), maxDistance)
    }
}

/// When local scrollback asks the host for older rows (§7.3: `GetLines` via the pane's
/// subscription): once a row the store lacks is on screen or within one screen above it. The
/// cached rows can have holes (output that scrolled past between two frames arrives only as
/// invalidations), so the request ends at the newest missing row near the display.
enum ScrollbackPlanner {
    /// Rows asked for per request.
    static let pageRows: Int64 = 200

    static func request(displayTop: Int64, visibleRows: Int, store: PaneRowStore) -> (beforeRow: Int64, count: UInt16)? {
        let screen = Int64(max(visibleRows, 1))
        let (lower, lowerOverflow) = displayTop.subtractingReportingOverflow(screen)
        let (upper, upperOverflow) = displayTop.addingReportingOverflow(screen)
        let window = (lowerOverflow ? .min : lower)..<(upperOverflow ? .max : upper)
        guard let missing = store.highestMissingRow(in: window) else { return nil }
        let beforeRow = missing + 1
        let (span, spanOverflow) = beforeRow.subtractingReportingOverflow(store.scrollbackTop)
        return (beforeRow, UInt16(spanOverflow ? pageRows : min(pageRows, span)))
    }
}
