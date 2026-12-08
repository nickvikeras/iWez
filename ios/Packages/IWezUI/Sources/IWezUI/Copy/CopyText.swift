import IWezRender

/// Plain text of a pane's cached rows for the M1 copy sheet (DESIGN §7.3 long-press: "copy
/// visible / last N lines"). It reads the local `PaneRowStore` only; fetching missing scrollback
/// is the caller's job (``missingRows(forLast:store:)``).
///
/// Rows join into logical lines: a row with `ROW_WRAPPED` continues on the next row with no
/// newline, padded with blanks to the pane's width so a blank at the wrap point survives. Each
/// line has its trailing blanks trimmed, and blank lines at the bottom are dropped. A row missing
/// from the viewport reads as a blank line of its own, ending any wrapped line before it.
enum CopyText {
    /// The logical lines copied, oldest first.
    struct Copied: Sendable, Equatable {
        var lines: [String]

        /// The lines joined with `\n`, without a trailing newline.
        var text: String { lines.joined(separator: "\n") }
    }

    /// The `rowCount` rows from the stable row `top` (the rows on screen: the renderer's
    /// `displayTop`, which is above the viewport while the view shows local scrollback, §7.3) as
    /// logical lines. Rows outside the server's scrollback or below the viewport are left out.
    static func visibleText(store: PaneRowStore, top: Int64, rowCount: Int) -> Copied {
        guard store.hasFrame, rowCount > 0 else { return Copied(lines: []) }
        let lower = max(top, store.scrollbackTop)
        let upper = min(top + Int64(rowCount), store.viewport.upperBound)
        guard lower < upper else { return Copied(lines: []) }
        return Copied(lines: logicalLines((lower..<upper).map { store.row($0) }, cols: store.cols))
    }

    /// The last `n` logical lines ending at the live bottom, from the rows cached contiguously
    /// above it. Fewer lines come back when the cache holds fewer; call
    /// ``missingRows(forLast:store:)`` to learn which rows to fetch first.
    static func lastLines(_ n: Int, store: PaneRowStore) -> Copied {
        guard n > 0, store.hasFrame else { return Copied(lines: []) }
        return Copied(lines: Array(cachedLines(store).suffix(n)))
    }

    /// The scrollback request (`count` rows before `beforeRow`) that brings
    /// ``lastLines(_:store:)`` closer to `n` complete lines, or nil when the cache already holds
    /// them or the server holds nothing older.
    ///
    /// The oldest cached line may continue a row that is not cached, so `n` lines are complete only
    /// once `n + 1` are cached. A line takes at least one row, so the request asks for one row per
    /// line still missing, and at least a screenful (the viewport's rows): a wrapped line at the
    /// boundary then takes one round trip per screenful, not per row.
    static func missingRows(forLast n: Int, store: PaneRowStore) -> (beforeRow: Int64, count: UInt16)? {
        guard n > 0, store.hasFrame else { return nil }
        let start = ReaderReflow.contiguousStart(store, from: store.scrollbackTop)
        let older = start - store.scrollbackTop
        guard older > 0 else { return nil }
        let cached = cachedLines(store, from: start).count
        guard cached <= n else { return nil }
        let wanted = max(Int64(n + 1 - cached), Int64(store.rows))
        return (start, UInt16(clamping: min(wanted, older)))
    }

    // MARK: Rows to lines

    private static func cachedLines(_ store: PaneRowStore) -> [String] {
        cachedLines(store, from: ReaderReflow.contiguousStart(store, from: store.scrollbackTop))
    }

    private static func cachedLines(_ store: PaneRowStore, from start: Int64) -> [String] {
        logicalLines((start..<store.viewport.upperBound).map { store.row($0) }, cols: store.cols)
    }

    private static func logicalLines(_ rows: [PaneFrame.Row?], cols: Int) -> [String] {
        var lines: [String] = []
        var current = ""
        var continues = false
        for row in rows {
            guard let row else {
                if continues { lines.append(TerminalTextGrid.trimmingTrailingBlanks(current)) }
                lines.append("")
                current = ""
                continues = false
                continue
            }
            current += row.text
            continues = row.bits & PaneFrame.rowWrapped != 0
            if continues {
                current += String(repeating: " ", count: max(0, cols - ReaderReflow.columns(of: row)))
            } else {
                lines.append(TerminalTextGrid.trimmingTrailingBlanks(current))
                current = ""
            }
        }
        if continues { lines.append(TerminalTextGrid.trimmingTrailingBlanks(current)) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }
}
