import Foundation

/// The cached rows of one pane, keyed by `(stable_row, layout_epoch)` (DESIGN §6.1).
///
/// Every row belongs to the current ``layoutEpoch``; a frame of another epoch drops them all.
/// The store is a value type: renderers take copies, which share storage until mutated.
public struct PaneRowStore: Sendable, Equatable, Codable {
    /// The cursor as the latest live frame reported it.
    public struct Cursor: Sendable, Equatable, Codable {
        /// Server column.
        public var x: Int
        /// Stable row index.
        public var row: Int64
        public var visible: Bool
        /// DECSCUSR numbering (see ``PaneFrame/cursorShape``).
        public var shape: UInt8

        public init(x: Int, row: Int64, visible: Bool, shape: UInt8) {
            self.x = x
            self.row = row
            self.visible = visible
            self.shape = shape
        }
    }

    /// What one ``apply(_:)`` changed, for redrawing only what is needed.
    public struct Changes: Sendable, Equatable {
        /// Stable rows whose cached content was added, replaced or dropped.
        public var rows: Set<Int64> = []
        /// The layout epoch changed (or this was the first frame): every row must be redrawn.
        public var epochChanged = false
        /// Position, visibility or shape of the cursor changed.
        public var cursorChanged = false
        /// `top`, `cols` or `rows` changed.
        public var viewportChanged = false
        /// `mode_bits` changed (reverse video recolors every row).
        public var modesChanged = false

        public init() {}

        /// Whether nothing visible changed.
        public var isEmpty: Bool {
            rows.isEmpty && !epochChanged && !cursorChanged && !viewportChanged && !modesChanged
        }

        /// Merges `other` (a later change set) into this one.
        public mutating func formUnion(_ other: Changes) {
            rows.formUnion(other.rows)
            epochChanged = epochChanged || other.epochChanged
            cursorChanged = cursorChanged || other.cursorChanged
            viewportChanged = viewportChanged || other.viewportChanged
            modesChanged = modesChanged || other.modesChanged
        }
    }

    /// Pane id of the frames applied so far.
    public private(set) var pane: UInt64 = 0
    /// Whether any frame has been applied (or restored from a snapshot).
    public private(set) var hasFrame = false
    public private(set) var layoutEpoch: UInt32 = 0
    /// Columns of the pane.
    public private(set) var cols = 0
    /// Viewport row count.
    public private(set) var rows = 0
    /// Stable index of the first viewport row.
    public private(set) var top: Int64 = 0
    /// Stable index of the oldest row the server holds; older rows are never cached.
    public private(set) var scrollbackTop: Int64 = 0
    public private(set) var cursor = Cursor(x: 0, row: 0, visible: false, shape: 0)
    /// `MODE_*` bits of the latest live frame.
    public private(set) var modeBits: UInt8 = 0
    /// `seq` of the latest applied frame.
    public private(set) var seq: UInt32 = 0
    public private(set) var inputSerial: UInt64 = 0
    private var cachedRows: [Int64: PaneFrame.Row] = [:]

    /// An empty store: no rows until the first frame.
    public init() {}

    /// Restores a store saved by ``snapshot()`` (the §4.6 snapshot cache: a cold start renders it
    /// until the first live frame arrives).
    public init(snapshot: Data) throws {
        self = try JSONDecoder().decode(PaneRowStore.self, from: snapshot)
    }

    /// Encodes the whole store for the snapshot cache.
    public func snapshot() throws -> Data {
        try JSONEncoder().encode(self)
    }

    // MARK: Accessors

    /// The viewport's stable rows, `top ..< top + rows`, ending at `Int64.max` at the latest.
    public var viewport: Range<Int64> {
        let (end, overflow) = top.addingReportingOverflow(Int64(rows))
        return top..<(overflow ? .max : end)
    }

    /// The cached viewport rows in order; `nil` where a row is not cached.
    public var viewportRows: [PaneFrame.Row?] { viewport.map { cachedRows[$0] } }

    /// The cached row with stable index `stableRow`, if any.
    public func row(_ stableRow: Int64) -> PaneFrame.Row? { cachedRows[stableRow] }

    /// The oldest cached row, if any (the start of the selection document, `TerminalTextGrid`).
    public var lowestCachedRow: Int64? { cachedRows.keys.min() }

    /// The newest stable row within `rows` that the server holds above the viewport
    /// (`scrollback_top ..< top`) and the store lacks, or nil when all of them are cached. Local
    /// scrollback pages by asking the server for rows before it.
    public func highestMissingRow(in rows: Range<Int64>) -> Int64? {
        let lower = max(rows.lowerBound, scrollbackTop)
        let upper = min(rows.upperBound, top)
        guard lower < upper else { return nil }
        return (lower..<upper).reversed().first { cachedRows[$0] == nil }
    }

    /// Number of cached rows.
    public var cachedRowCount: Int { cachedRows.count }

    // MARK: Applying frames

    /// Folds one decoded frame into the cache and reports what changed.
    ///
    /// Rules, in order:
    /// 1. A `layout_epoch` other than the cached one drops every cached row.
    /// 2. Live frames adopt the header (viewport, cursor, modes); SCROLLBACK frames keep the
    ///    viewport and cursor where they are and only add rows above `top`, unless they start a
    ///    new epoch, in which case their header is adopted like a live one.
    /// 3. Invalidations drop their half-open ranges.
    /// 4. FULL frames replace the viewport: they drop viewport rows they do not carry and every row
    ///    below the viewport. Cached rows above it stay valid unless invalidated (rule 3).
    /// 5. The frame's rows replace cached ones; rows older than `scrollback_top` are dropped.
    ///
    /// Re-applying a frame reports no changed rows.
    @discardableResult
    public mutating func apply(_ frame: PaneFrame) -> Changes {
        var changes = Changes()
        if !hasFrame || frame.layoutEpoch != layoutEpoch || frame.pane != pane {
            changes.epochChanged = true
            changes.rows.formUnion(cachedRows.keys)
            cachedRows.removeAll()
        }
        let adoptHeader = !frame.isScrollback || changes.epochChanged
        hasFrame = true
        pane = frame.pane
        layoutEpoch = frame.layoutEpoch
        seq = frame.seq

        if adoptHeader {
            let newCursor = Cursor(
                x: Int(frame.cursorX), row: frame.cursorRow, visible: frame.cursorVisible, shape: frame.cursorShape)
            if newCursor != cursor { changes.cursorChanged = true }
            if top != frame.top || cols != Int(frame.cols) || rows != Int(frame.rows) {
                changes.viewportChanged = true
            }
            if modeBits != frame.modeBits { changes.modesChanged = true }
            cursor = newCursor
            top = frame.top
            cols = Int(frame.cols)
            rows = Int(frame.rows)
            modeBits = frame.modeBits
            inputSerial = frame.inputSerial
        }
        scrollbackTop = frame.scrollbackTop

        for range in frame.invalidations where range.start < range.end {
            dropRows(changes: &changes) { range.contains($0) }
        }

        if frame.isFull && !frame.isScrollback {
            let carried = Set(frame.rowsData.map(\.row))
            let viewport = self.viewport
            dropRows(changes: &changes) { row in
                row >= viewport.upperBound || (viewport.contains(row) && !carried.contains(row))
            }
        }

        let limit = frame.isScrollback && !changes.epochChanged ? top : Int64.max
        for row in frame.rowsData where row.row >= scrollbackTop && row.row < limit {
            if cachedRows[row.row] != row {
                cachedRows[row.row] = row
                changes.rows.insert(row.row)
            }
        }

        let oldest = scrollbackTop
        dropRows(changes: &changes) { $0 < oldest }
        return changes
    }

    private mutating func dropRows(changes: inout Changes, where shouldDrop: (Int64) -> Bool) {
        let doomed = cachedRows.keys.filter(shouldDrop)
        for row in doomed {
            cachedRows[row] = nil
            changes.rows.insert(row)
        }
    }
}
