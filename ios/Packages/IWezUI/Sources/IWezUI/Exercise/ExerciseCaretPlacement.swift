import CoreGraphics
import IWezRender

/// The m2 exercise's "dictation at the cursor" judgement (§10.5): the rects the key-input view
/// reports through `UITextInput` for the marked text and the caret, against the terminal cursor's
/// cell, all in the key-input view's coordinates.
struct ExerciseCaretPlacement: Equatable, Sendable {
    /// The cursor's rect is one cell of `cell` high and one or two cells wide; nil without a cursor.
    let oneCell: Bool?
    /// The cursor's cell lies inside the pane on screen, to within `edgeTolerance`; nil without a
    /// cursor.
    let inPane: Bool?
    /// The larger offsets of the marked text's and the caret's rects from the cursor's cell, in
    /// points; nil without all three rects.
    let dx: CGFloat?
    let dy: CGFloat?
    /// Both rects start within one cell of a one-cell cursor that is inside the pane.
    let atCursor: Bool
    /// The cursor's cell and the pane on screen, for the log.
    let cursor: CGRect?
    let pane: CGRect

    /// Rows laid out in fractional points put a cursor on the pane's last shown row flush with
    /// its bottom edge, where rounding can leave it a fraction of a pixel past the edge.
    static let edgeTolerance: CGFloat = 0.5

    init(marked: CGRect?, caret: CGRect?, cursor: CGRect?, pane: CGRect, cell: CellMetrics) {
        let cursor = cursor.flatMap { $0.isEmpty ? nil : $0 }
        self.cursor = cursor
        self.pane = pane
        oneCell = cursor.map { cursor in
            abs(cursor.height - cell.cellHeight) < 0.5
                && [1, 2].contains { abs(cursor.width - CGFloat($0) * cell.cellWidth) < 0.5 }
        }
        inPane = cursor.map { pane.insetBy(dx: -Self.edgeTolerance, dy: -Self.edgeTolerance).contains($0) }
        if let marked, let caret, let cursor {
            dx = max(abs(marked.minX - cursor.minX), abs(caret.minX - cursor.minX))
            dy = max(abs(marked.minY - cursor.minY), abs(caret.minY - cursor.minY))
        } else {
            dx = nil
            dy = nil
        }
        if let dx, let dy, oneCell == true, inPane == true {
            atCursor = dx < cell.cellWidth && dy < cell.cellHeight
        } else {
            atCursor = false
        }
    }

    /// `caret_at_cursor=… caret_dx=… caret_dy=… caret_one_cell=… caret_in_pane=… caret_cursor=x,y,w,h
    /// caret_pane=x,y,w,h` (points, two decimals), with `-` for a value the missing rects leave out.
    var details: String {
        let points = { (value: CGFloat?) in value.map { String(format: "%.1f", Double($0)) } ?? "-" }
        let yesNo = { (value: Bool?) in value.map { $0 ? "yes" : "no" } ?? "-" }
        let rect = { (value: CGRect?) in
            value.map { [$0.minX, $0.minY, $0.width, $0.height].map { String(format: "%.2f", Double($0)) }
                .joined(separator: ",") } ?? "-"
        }
        return "caret_at_cursor=\(yesNo(atCursor)) caret_dx=\(points(dx)) caret_dy=\(points(dy))"
            + " caret_one_cell=\(yesNo(oneCell)) caret_in_pane=\(yesNo(inPane))"
            + " caret_cursor=\(rect(cursor)) caret_pane=\(rect(pane))"
    }
}
