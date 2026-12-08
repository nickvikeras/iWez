import IWezRender

/// A place between two cells of a pane: before the cell that starts at `column` of the stable row
/// `row` (DESIGN §10.5 native selection). Stable rows keep a selection on the same text while live
/// output moves the viewport (§5).
struct TerminalTextPosition: Hashable, Comparable, Sendable {
    var row: Int64
    var column: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.row, lhs.column) < (rhs.row, rhs.column)
    }
}

/// The text between two positions, `start <= end`.
struct TerminalTextRange: Hashable, Sendable {
    var start: TerminalTextPosition
    var end: TerminalTextPosition

    /// The range between `a` and `b`, whichever comes first.
    init(_ a: TerminalTextPosition, _ b: TerminalTextPosition) {
        start = min(a, b)
        end = max(a, b)
    }

    var isEmpty: Bool { start == end }

    /// The smallest range covering both.
    func union(_ other: TerminalTextRange) -> TerminalTextRange {
        TerminalTextRange(min(start, other.start), max(end, other.end))
    }
}

/// One row's cells as selection sees them: every column from 0 to ``end`` belongs to exactly one
/// cell, blanks included.
struct TerminalRowLayout: Sendable {
    struct Cell: Sendable, Equatable {
        /// First column the cell covers (the server's column, §6.5).
        var column: Int
        /// Columns covered: 2 for wide cells, else 1.
        var width: Int
        /// The cell's text: one grapheme cluster, or `" "` for a blank.
        var text: Substring

        var endColumn: Int { column + width }
        var isBlank: Bool { text.allSatisfy(\.isWhitespace) }
    }

    /// The cells up to ``end``, in column order.
    let cells: [Cell]
    /// The column after the row's last selectable cell. A `ROW_WRAPPED` row runs to the pane's
    /// width (its blanks continue the logical line); any other row ends after its last non-blank
    /// cell, so trailing blanks are never selected.
    let end: Int
    /// The row continues on the next row (`ROW_WRAPPED`).
    let isWrapped: Bool

    /// The layout of `row` in a pane `cols` columns wide; a missing row is an empty line.
    init(_ row: PaneFrame.Row?, cols: Int) {
        guard let row else {
            cells = []
            end = 0
            isWrapped = false
            return
        }
        var cells: [Cell] = []
        var column = 0
        for cell in row.cells() where cell.column >= column {
            while column < cell.column {
                cells.append(Cell(column: column, width: 1, text: " "))
                column += 1
            }
            cells.append(Cell(column: cell.column, width: cell.width, text: cell.text))
            column = cell.column + cell.width
        }
        isWrapped = row.bits & PaneFrame.rowWrapped != 0
        if isWrapped {
            while column < cols {
                cells.append(Cell(column: column, width: 1, text: " "))
                column += 1
            }
        } else {
            while cells.last?.isBlank == true { cells.removeLast() }
        }
        self.cells = cells
        end = cells.last?.endColumn ?? 0
    }

    /// The columns a position in this row can take: each cell's first column, then ``end``.
    var stops: [Int] { cells.map(\.column) + [end] }

    /// The index of the cell covering `column`, nil past ``end``.
    func cellIndex(covering column: Int) -> Int? {
        guard column >= 0, column < end else { return nil }
        var low = 0
        var high = cells.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if cells[middle].column <= column { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// The cell boundary nearest to the fractional column `offset` (a point's x in cell widths),
    /// so a wide cell is never split, clamped to `0...end`.
    func nearestStop(to offset: Double) -> Int {
        guard offset > 0 else { return 0 }
        guard let index = cellIndex(covering: Int(offset.rounded(.down))) else { return end }
        let cell = cells[index]
        return offset - Double(cell.column) < Double(cell.width) / 2 ? cell.column : cell.endColumn
    }

    /// `column` moved back onto a cell boundary within `0...end` (the start of a wide cell it
    /// falls inside).
    func snapped(_ column: Int) -> Int {
        guard let index = cellIndex(covering: column) else { return column <= 0 ? 0 : end }
        return cells[index].column
    }
}

/// The text of a pane's cached rows (the local scrollback and the live viewport of its
/// `PaneRowStore`) as a read-only document for native selection (DESIGN §10.5, §7.3 long-press).
///
/// The document runs from the oldest cached row to the bottom of the viewport; rows the cache
/// lacks read as empty lines. Selected text follows the M1 copy rules (``CopyText``): rows with
/// `ROW_WRAPPED` join the next row without a newline, each logical line loses its trailing blanks,
/// and a wide or clustered cell is selected whole.
struct TerminalTextGrid: Sendable {
    let store: PaneRowStore

    /// The document's stable rows; empty before the first frame.
    var rows: Range<Int64> {
        guard store.hasFrame else { return store.top..<store.top }
        let oldest = max(min(store.lowestCachedRow ?? store.top, store.top), store.scrollbackTop)
        return oldest..<store.viewport.upperBound
    }

    func layout(of row: Int64) -> TerminalRowLayout {
        TerminalRowLayout(store.row(row), cols: store.cols)
    }

    var startOfDocument: TerminalTextPosition { TerminalTextPosition(row: rows.lowerBound, column: 0) }

    var endOfDocument: TerminalTextPosition {
        guard let last = rows.last else { return startOfDocument }
        return TerminalTextPosition(row: last, column: layout(of: last).end)
    }

    /// `position` moved into the document and onto a cell boundary of its row.
    func clamped(_ position: TerminalTextPosition) -> TerminalTextPosition {
        guard !rows.isEmpty else { return startOfDocument }
        if position.row < rows.lowerBound { return startOfDocument }
        if position.row >= rows.upperBound { return endOfDocument }
        return TerminalTextPosition(row: position.row, column: layout(of: position.row).snapped(position.column))
    }

    /// Both ends of `range` clamped into the document.
    func clampedRange(_ range: TerminalTextRange) -> TerminalTextRange {
        TerminalTextRange(clamped(range.start), clamped(range.end))
    }

    /// The position nearest to a point `columnOffset` cell widths from the left edge of `row`.
    /// Points above or below the document land on its start or end; points past a row's last
    /// cell land at its end.
    func position(row: Int64, columnOffset: Double) -> TerminalTextPosition {
        guard !rows.isEmpty else { return startOfDocument }
        if row < rows.lowerBound { return startOfDocument }
        if row >= rows.upperBound { return endOfDocument }
        return TerminalTextPosition(row: row, column: layout(of: row).nearestStop(to: columnOffset))
    }

    // MARK: Text

    /// The text between the range's ends: logical lines joined with `\n`, each with its trailing
    /// blanks trimmed; a wrapped row runs into the next without a newline. A row missing from the
    /// cache is an empty line of its own, ending any wrapped line before it.
    func text(in range: TerminalTextRange) -> String {
        guard !range.isEmpty else { return "" }
        var lines: [String] = []
        var line = ""
        var continues = false
        for row in range.start.row...range.end.row {
            if continues, store.row(row) == nil {
                lines.append(Self.trimmingTrailingBlanks(line))
                line = ""
            }
            let layout = layout(of: row)
            let lower = row == range.start.row ? range.start.column : 0
            let upper = row == range.end.row ? range.end.column : Int.max
            for cell in layout.cells where cell.column >= lower && cell.column < upper {
                line += cell.text
            }
            guard row != range.end.row else { break }
            continues = layout.isWrapped
            if !continues {
                lines.append(Self.trimmingTrailingBlanks(line))
                line = ""
            }
        }
        lines.append(Self.trimmingTrailingBlanks(line))
        return lines.joined(separator: "\n")
    }

    static func trimmingTrailingBlanks(_ line: String) -> String {
        var line = line
        while line.last == " " { line.removeLast() }
        return line
    }

    // MARK: Words

    /// Characters that end a word on their own and are selected alone: WezTerm's default
    /// `selection_word_boundary`, so a long-press selects what a double-click selects on the
    /// desktop (a path or URL whole).
    static let wordBoundaries: Set<Character> = [" ", "\t", "{", "[", "}", "]", "(", ")", "\"", "'", "`"]

    private enum CellClass: Equatable {
        case blank
        case boundary
        case word
    }

    private static func cellClass(_ cell: TerminalRowLayout.Cell) -> CellClass {
        if cell.isBlank { return .blank }
        if cell.text.count == 1, let character = cell.text.first, wordBoundaries.contains(character) { return .boundary }
        return .word
    }

    /// The word under the cell at `column` of `row` (a point past the row's last cell picks its
    /// last cell): a run of word cells, which continues across a wrap; one bracket or quote; or a
    /// run of blanks within the row. Nil on an empty row or outside the document.
    func word(row: Int64, column: Int) -> TerminalTextRange? {
        guard rows.contains(row) else { return nil }
        let layout = layout(of: row)
        guard !layout.cells.isEmpty else { return nil }
        let index = layout.cellIndex(covering: column) ?? (column < 0 ? 0 : layout.cells.count - 1)
        let cell = layout.cells[index]
        let kind = Self.cellClass(cell)
        guard kind != .boundary else {
            return TerminalTextRange(
                TerminalTextPosition(row: row, column: cell.column), TerminalTextPosition(row: row, column: cell.endColumn))
        }
        let crossesWraps = kind == .word

        // Backwards to the first cell of the run.
        var startRow = row
        var startLayout = layout
        var startIndex = index
        while true {
            if startIndex > 0 {
                guard Self.cellClass(startLayout.cells[startIndex - 1]) == kind else { break }
                startIndex -= 1
            } else {
                let above = startRow - 1
                guard crossesWraps, rows.contains(above) else { break }
                let aboveLayout = self.layout(of: above)
                guard aboveLayout.isWrapped, let last = aboveLayout.cells.last, Self.cellClass(last) == kind else { break }
                startRow = above
                startLayout = aboveLayout
                startIndex = aboveLayout.cells.count - 1
            }
        }

        // Forwards to the last cell of the run.
        var endRow = row
        var endLayout = layout
        var endIndex = index
        while true {
            if endIndex < endLayout.cells.count - 1 {
                guard Self.cellClass(endLayout.cells[endIndex + 1]) == kind else { break }
                endIndex += 1
            } else {
                let below = endRow + 1
                guard crossesWraps, endLayout.isWrapped, rows.contains(below) else { break }
                let belowLayout = self.layout(of: below)
                guard let first = belowLayout.cells.first, Self.cellClass(first) == kind else { break }
                endRow = below
                endLayout = belowLayout
                endIndex = 0
            }
        }
        return TerminalTextRange(
            TerminalTextPosition(row: startRow, column: startLayout.cells[startIndex].column),
            TerminalTextPosition(row: endRow, column: endLayout.cells[endIndex].endColumn))
    }

    /// The whole rows `top ..< top + count` that lie in the document, from the start of the first
    /// to the end of the last (the view's "Select Visible").
    func wholeRows(top: Int64, count: Int) -> TerminalTextRange? {
        let lower = max(top, rows.lowerBound)
        let upper = min(top + Int64(max(count, 0)), rows.upperBound)
        guard lower < upper else { return nil }
        return TerminalTextRange(
            TerminalTextPosition(row: lower, column: 0),
            TerminalTextPosition(row: upper - 1, column: layout(of: upper - 1).end))
    }

    // MARK: Offsets (UITextInput)

    /// `position` moved by `offset` steps, where a step crosses one cell or one row break; nil
    /// when that leaves the document.
    func position(_ position: TerminalTextPosition, offsetBy offset: Int) -> TerminalTextPosition? {
        var current = clamped(position)
        var stops = layout(of: current.row).stops
        var index = Self.stopIndex(of: current.column, in: stops)
        var remaining = offset
        while remaining > 0 {
            if index < stops.count - 1 {
                let step = min(remaining, stops.count - 1 - index)
                index += step
                remaining -= step
            } else {
                guard rows.contains(current.row + 1) else { return nil }
                current.row += 1
                stops = layout(of: current.row).stops
                index = 0
                remaining -= 1
            }
        }
        while remaining < 0 {
            if index > 0 {
                let step = min(-remaining, index)
                index -= step
                remaining += step
            } else {
                guard rows.contains(current.row - 1) else { return nil }
                current.row -= 1
                stops = layout(of: current.row).stops
                index = stops.count - 1
                remaining += 1
            }
        }
        current.column = stops[index]
        return current
    }

    /// Steps from `from` to `to` (negative when `to` comes first).
    func offset(from: TerminalTextPosition, to: TerminalTextPosition) -> Int {
        let a = clamped(from)
        let b = clamped(to)
        guard a != b else { return 0 }
        guard a < b else { return -offset(from: b, to: a) }
        let firstStops = layout(of: a.row).stops
        let startIndex = Self.stopIndex(of: a.column, in: firstStops)
        if a.row == b.row { return Self.stopIndex(of: b.column, in: firstStops) - startIndex }
        var steps = firstStops.count - 1 - startIndex
        var row = a.row + 1
        while row < b.row {
            steps += layout(of: row).stops.count
            row += 1
        }
        return steps + 1 + Self.stopIndex(of: b.column, in: layout(of: b.row).stops)
    }

    /// The index of the first stop at or after `column`.
    private static func stopIndex(of column: Int, in stops: [Int]) -> Int {
        stops.firstIndex(where: { $0 >= column }) ?? stops.count - 1
    }
}
