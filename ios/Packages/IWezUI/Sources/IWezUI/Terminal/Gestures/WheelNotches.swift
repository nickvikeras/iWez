import CoreGraphics
import IWezModel

/// A 1-finger vertical drag turned into wheel notches for a pane that grabs the mouse (DESIGN
/// §7.3, §4.3 wheel-only `SendMouseEvent`): one notch per cell height of travel, with natural
/// scrolling, so a finger moving up moves the content up, which is the wheel turning down. The
/// travel short of a notch carries over to the next movement of the same drag.
struct WheelNotches: Sendable, Hashable {
    /// Travel (points, down positive) not yet turned into notches.
    private(set) var pending: CGFloat = 0

    /// Adds a finger movement of `travel` points (down positive) and returns the notches it
    /// completes, nil when it completes none.
    mutating func add(travel: CGFloat, cellHeight: CGFloat) -> (direction: WheelDirection, count: Int)? {
        guard cellHeight > 0 else { return nil }
        pending += travel
        let count = Int((abs(pending) / cellHeight).rounded(.down))
        guard count > 0 else { return nil }
        let fingerMovedDown = pending > 0
        pending -= (fingerMovedDown ? 1 : -1) * CGFloat(count) * cellHeight
        return (fingerMovedDown ? .up : .down, count)
    }

    /// The live-viewport cell (column, row with 0 = the live top row) of the cell at `stableRow`,
    /// `column` (what the view shows under the touch), clamped into the pane's `columns` × `rows`
    /// grid whose live top row is `liveTop`.
    static func liveCell(
        stableRow: Int64, column: Int, liveTop: Int64, columns: Int, rows: Int
    ) -> (column: UInt16, row: UInt16) {
        let maxColumn = max(min(columns, Int(UInt16.max) + 1) - 1, 0)
        let maxRow = max(min(rows, Int(UInt16.max) + 1) - 1, 0)
        let row = stableRow &- liveTop
        let clampedRow = row < 0 ? 0 : min(Int(clamping: row), maxRow)
        return (UInt16(min(max(column, 0), maxColumn)), UInt16(clampedRow))
    }

    /// `count` wheel items in `direction` at `cell`, without modifiers.
    static func items(_ direction: WheelDirection, count: Int, at cell: (column: UInt16, row: UInt16)) -> [InputItem] {
        Array(repeating: .wheel(direction, column: cell.column, row: cell.row, modifiers: []), count: max(count, 0))
    }
}
