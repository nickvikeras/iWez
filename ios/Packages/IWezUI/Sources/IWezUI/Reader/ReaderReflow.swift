import IWezRender
import SwiftUI

/// One logical line of the Reader (DESIGN §10.5 "Reading"): the text of consecutive rows joined
/// across their wrap points, styled with the pane's colors and attributes.
struct ReaderLine: Identifiable, Equatable, Sendable {
    /// Stable index of the line's first row; the Reader keeps its scroll position by it.
    let firstRow: Int64
    /// The line's text, trailing blanks trimmed; empty for a blank row.
    let text: AttributedString

    var id: Int64 { firstRow }
}

/// Turns a pane's cached rows into the Reader's logical lines (DESIGN §10.5 "Reading", §7.3 local
/// scrollback), so the Reader can re-wrap them to the device width.
///
/// Rows join while the earlier row carries `ROW_WRAPPED`, with no separator between them. A
/// wrapped row keeps every cell up to the wrap point: the blanks the frame trimmed from its end
/// come back as blanks, except the one column WezTerm leaves empty when a wide cell does not fit
/// and moves to the next row. Row text holds each wide cell's character once and each cluster
/// whole, so both come through as they are. Each line has its trailing blanks trimmed; a blank
/// row, or a row missing from the cache, is an empty line (the latter ending a wrapped line
/// before it), and blank lines at the bottom are dropped.
///
/// Colors resolve against the pane's palette and mode bits like the renderer's
/// (`TerminalPalette.resolve`); bold and italic become `inlinePresentationIntent`, underline and
/// strike-through their SwiftUI line styles. A line is rebuilt only when its rows, the palette,
/// the mode bits or the pane width changed.
struct ReaderReflow {
    /// Scrollback rows the Reader shows above the viewport, and fetches when they are not cached.
    static let scrollbackCap = 2_000

    private let palette: TerminalPalette
    private var modeBits: UInt8 = 0
    private var cols = 0
    /// The last build of each line by its first row, with the rows it was built from.
    private var built: [Int64: (rows: [PaneFrame.Row?], line: ReaderLine)] = [:]
    /// The first row the previous call's lines started at.
    private var shownStart: Int64?

    init(palette: TerminalPalette) {
        self.palette = palette
    }

    /// The logical lines of the rows cached contiguously above the live bottom, oldest first,
    /// starting no earlier than `lowest` (extended upwards to the start of a line that `lowest`
    /// cuts through when those rows are cached), and whether they differ from the previous call's.
    /// Lines once shown stay: rows that go missing below them later (output that ran past the
    /// viewport between two frames, §7.3) read as empty lines until they are fetched again.
    mutating func lines(_ store: PaneRowStore, from lowest: Int64) -> (lines: [ReaderLine], changed: Bool) {
        guard store.hasFrame else {
            let changed = !built.isEmpty
            built = [:]
            shownStart = nil
            return ([], changed)
        }
        if store.modeBits != modeBits || store.cols != cols {
            modeBits = store.modeBits
            cols = store.cols
            built = [:]
        }
        var start = Self.contiguousStart(store, from: lowest)
        if let shownStart, shownStart >= store.scrollbackTop, shownStart < start, store.row(shownStart) != nil {
            start = shownStart
        }
        while start > store.scrollbackTop, let above = store.row(start - 1), above.bits & PaneFrame.rowWrapped != 0 {
            start -= 1
        }
        shownStart = start
        var groups: [(firstRow: Int64, rows: [PaneFrame.Row?])] = []
        var group: [PaneFrame.Row?] = []
        var groupStart = start
        for stableRow in start..<store.viewport.upperBound {
            let row = store.row(stableRow)
            // A missing row is a blank line of its own, ending a wrapped line before it.
            if row == nil, !group.isEmpty {
                groups.append((groupStart, group))
                group = []
            }
            if group.isEmpty { groupStart = stableRow }
            group.append(row)
            if let row, row.bits & PaneFrame.rowWrapped != 0 { continue }
            groups.append((groupStart, group))
            group = []
        }
        if !group.isEmpty { groups.append((groupStart, group)) }

        var lines: [ReaderLine] = []
        var kept: [Int64: (rows: [PaneFrame.Row?], line: ReaderLine)] = [:]
        // Every line reused and as many as before: the same lines as the previous call.
        var changed = groups.count != built.count
        for (firstRow, rows) in groups {
            if let previous = built[firstRow], previous.rows == rows {
                kept[firstRow] = previous
                lines.append(previous.line)
            } else {
                let rebuilt = line(of: rows, firstRow: firstRow)
                kept[firstRow] = (rows, rebuilt)
                lines.append(rebuilt)
                changed = true
            }
        }
        built = kept
        while lines.last?.text.characters.isEmpty == true { lines.removeLast() }
        return (lines, changed)
    }

    // MARK: Scrollback to fetch

    /// The lowest row the Reader shows above the viewport: ``scrollbackCap`` rows above it, or
    /// the oldest row the server holds.
    static func lowestRow(_ store: PaneRowStore) -> Int64 {
        max(store.scrollbackTop, store.top - Int64(scrollbackCap))
    }

    /// The scrollback request (`count` rows before `beforeRow`) for the rows missing between the
    /// cached rows above the viewport and `lowest`: one range, from just above the contiguous
    /// cached run down to the lowest uncached row. Cached rows at the bottom of that stretch are
    /// left out; cached rows between two missing ones are asked for again, since a request is one
    /// range. Nil when every row from `lowest` (or from the server's oldest row) up is cached.
    static func missingRows(_ store: PaneRowStore, from lowest: Int64) -> (beforeRow: Int64, count: UInt16)? {
        guard store.hasFrame else { return nil }
        let lower = max(lowest, store.scrollbackTop)
        let start = contiguousStart(store, from: lower)
        guard start > lower else { return nil }
        var lowestMissing = lower
        while store.row(lowestMissing) != nil { lowestMissing += 1 }
        return (start, UInt16(clamping: start - lowestMissing))
    }

    /// Scrollback rows cached between `lowest` (or the server's oldest row) and the viewport.
    static func cachedRowsAbove(_ store: PaneRowStore, from lowest: Int64) -> Int {
        let lower = max(lowest, store.scrollbackTop)
        guard lower < store.top else { return 0 }
        return (lower..<store.top).count(where: { store.row($0) != nil })
    }

    /// The oldest row of the run of cached rows that ends at the viewport's top, no lower than
    /// `lowest` or the server's oldest row.
    static func contiguousStart(_ store: PaneRowStore, from lowest: Int64) -> Int64 {
        let lower = max(lowest, store.scrollbackTop)
        var start = store.top
        while start > lower, store.row(start - 1) != nil {
            start -= 1
        }
        return start
    }

    // MARK: Rows to a line

    private func line(of rows: [PaneFrame.Row?], firstRow: Int64) -> ReaderLine {
        var pieces: [(text: Substring, attributes: AttributeContainer)] = []
        let blank = attributes(for: nil)
        for (index, row) in rows.enumerated() {
            guard let row else { continue }
            appendPieces(of: row, to: &pieces)
            guard row.bits & PaneFrame.rowWrapped != 0 else { continue }
            var padding = max(0, cols - Self.columns(of: row))
            if padding == 1, index + 1 < rows.count, let next = rows[index + 1], Self.startsWithWideCell(next) {
                padding = 0
            }
            if padding > 0 { pieces.append((Substring(String(repeating: " ", count: padding)), blank)) }
        }
        while let last = pieces.last {
            let trimmed = last.text.reversed().prefix { $0 == " " }.count
            if trimmed < last.text.count {
                pieces[pieces.count - 1].text = last.text.dropLast(trimmed)
                break
            }
            pieces.removeLast()
        }
        var text = AttributedString()
        for piece in pieces {
            text.append(AttributedString(piece.text, attributes: piece.attributes))
        }
        return ReaderLine(firstRow: firstRow, text: text)
    }

    /// The row's text split by its runs, each run with its style.
    private func appendPieces(of row: PaneFrame.Row, to pieces: inout [(text: Substring, attributes: AttributeContainer)]) {
        let text = row.text
        guard !row.runs.isEmpty else {
            if !text.isEmpty { pieces.append((text[...], attributes(for: nil))) }
            return
        }
        let utf8 = text.utf8
        var start = utf8.startIndex
        for run in row.runs {
            let end = utf8.index(start, offsetBy: Int(run.bytes), limitedBy: utf8.endIndex) ?? utf8.endIndex
            if start < end { pieces.append((text[start..<end], attributes(for: run))) }
            start = end
        }
    }

    private func attributes(for run: PaneFrame.Run?) -> AttributeContainer {
        let colors = palette.resolve(run, modeBits: modeBits)
        var container = AttributeContainer()
        container[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Self.color(colors.foreground)
        if !colors.backgroundIsDefault {
            container[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Self.color(colors.background)
        }
        guard let run else { return container }
        var intent: InlinePresentationIntent = []
        if run.isBold { intent.insert(.stronglyEmphasized) }
        if run.isItalic { intent.insert(.emphasized) }
        if !intent.isEmpty {
            container[AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self] = intent
        }
        if colors.textVisible, let pattern = Self.pattern(run.underline) {
            container[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] =
                Text.LineStyle(pattern: pattern, color: Self.color(colors.underline))
        }
        if colors.textVisible, run.isStrike {
            container[AttributeScopes.SwiftUIAttributes.StrikethroughStyleAttribute.self] =
                Text.LineStyle(pattern: .solid, color: Self.color(colors.foreground))
        }
        return container
    }

    private static func pattern(_ underline: PaneFrame.UnderlineStyle) -> Text.LineStyle.Pattern? {
        switch underline {
        case .none: nil
        case .single, .double, .curly: .solid
        case .dotted: .dot
        case .dashed: .dash
        }
    }

    /// An opaque sRGB color for `0xRRGGBB`.
    static func color(_ rgb: UInt32) -> Color {
        Color(cgColor: TerminalPalette.cgColor(rgb))
    }

    /// Columns the row's text covers: its runs' columns, or one per grapheme in TEXT_ONLY rows.
    static func columns(of row: PaneFrame.Row) -> Int {
        row.runs.isEmpty ? row.text.count : row.runs.reduce(0) { $0 + Int($1.cols) }
    }

    private static func startsWithWideCell(_ row: PaneFrame.Row) -> Bool {
        guard let first = row.runs.first(where: { $0.cols > 0 }) else { return false }
        return first.isWide
    }
}
