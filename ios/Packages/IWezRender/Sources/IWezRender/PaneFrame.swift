import Foundation

/// One `PaneFrame` v3: the packed rows of a pane as the Rust core sends them (DESIGN §5).
///
/// Wire layout (little-endian), identical to `iwez_proto::PaneFrame::encode`:
/// ```
/// header: pane:u64 seq:u32 flags:u8 cols:u16 rows:u16 top:i64 cursor_x:u16 cursor_row:i64
///         cursor_visible:u8 cursor_shape:u8 mode_bits:u8 layout_epoch:u32 scrollback_top:i64
///         input_serial:u64 n_inval:u16 {start:i64 end:i64}×n_inval n_rows:u16
/// row:    row:i64 row_bits:u8 text_len:u32 text[utf8] n_runs:u16 run×n_runs
///         [n_images:u16 image×n_images if row_bits & ROW_IMAGES]   (TEXT_ONLY: no n_runs/runs/images)
/// run:    bytes:u16 cols:u16 fg:u32 bg:u32 ul_color:u32 attrs:u16 link:u16
///         [n:u16 cluster_bytes:u8×n if attrs & ATTR_CLUSTERS]
/// image:  col:u16 cols:u16 z:i32 image:u64 quad_x0:f32 quad_y0:f32 quad_x1:f32 quad_y1:f32
///         tex_x0:f32 tex_y0:f32 tex_x1:f32 tex_y1:f32   (48 bytes)
/// ```
/// The frame carries no version byte; the version is fixed by ``PaneFrame/paneFrameVersion``
/// and the golden vectors in `ios/Tests/Golden`.
public struct PaneFrame: Sendable, Equatable, Codable {
    // MARK: Constants (mirroring the `iwez_proto` names)

    /// `PANE_FRAME_VERSION`.
    public static let paneFrameVersion: UInt8 = 3

    /// `FRAME_FULL`: the rows replace the whole viewport (viewport rows the frame omits, and rows
    /// below it, are dropped). Cached rows above the viewport stay valid unless the frame
    /// invalidates them.
    public static let frameFull: UInt8 = 1
    /// `FRAME_TEXT_ONLY`: rows omit `n_runs`, runs and images (thumbnails).
    public static let frameTextOnly: UInt8 = 2
    /// `FRAME_SCROLLBACK`: a reply to a scrollback request.
    public static let frameScrollback: UInt8 = 4

    /// `MODE_MOUSE_GRABBED`.
    public static let modeMouseGrabbed: UInt8 = 1
    /// `MODE_REVERSE_VIDEO` (DECSCNM): swaps foreground and background of every cell.
    public static let modeReverseVideo: UInt8 = 2

    /// `ROW_WRAPPED`: the row continues on the next row.
    public static let rowWrapped: UInt8 = 1
    /// `ROW_DOUBLE_WIDTH` (DECDWL).
    public static let rowDoubleWidth: UInt8 = 2
    /// `ROW_DOUBLE_HEIGHT_TOP` (DECDHL top half).
    public static let rowDoubleHeightTop: UInt8 = 4
    /// `ROW_DOUBLE_HEIGHT_BOTTOM` (DECDHL bottom half).
    public static let rowDoubleHeightBottom: UInt8 = 8
    /// `ROW_IMAGES`: the row's image placements follow its runs.
    public static let rowImages: UInt8 = 0x10

    /// `ATTR_BOLD`.
    public static let attrBold: UInt16 = 1 << 0
    /// `ATTR_DIM`.
    public static let attrDim: UInt16 = 1 << 1
    /// `ATTR_ITALIC`.
    public static let attrItalic: UInt16 = 1 << 2
    /// `ATTR_UNDERLINE_SHIFT`: the 3-bit underline style (``UnderlineStyle``) starts at this bit.
    public static let attrUnderlineShift: UInt16 = 3
    /// `ATTR_UNDERLINE_MASK`.
    public static let attrUnderlineMask: UInt16 = 0b111 << 3
    /// `ATTR_REVERSE`.
    public static let attrReverse: UInt16 = 1 << 6
    /// `ATTR_STRIKE`.
    public static let attrStrike: UInt16 = 1 << 7
    /// `ATTR_INVISIBLE`.
    public static let attrInvisible: UInt16 = 1 << 8
    /// `ATTR_OVERLINE`.
    public static let attrOverline: UInt16 = 1 << 9
    /// `ATTR_BLINK_SHIFT`: the 2-bit blink field (``Blink``) starts at this bit.
    public static let attrBlinkShift: UInt16 = 10
    /// `ATTR_BLINK_MASK`.
    public static let attrBlinkMask: UInt16 = 0b11 << 10
    /// `ATTR_WIDE`: every cell of the run is 2 columns wide.
    public static let attrWide: UInt16 = 1 << 12
    /// `ATTR_CLUSTERS`: per-cell cluster byte lengths follow the run.
    public static let attrClusters: UInt16 = 1 << 13

    /// `COLOR_DEFAULT`: the palette's default foreground or background.
    public static let colorDefault: UInt32 = 0

    /// `color_index(i)`: the tag for palette entry `i` (`0x01_0000ii`).
    public static func colorIndex(_ index: UInt8) -> UInt32 { 0x0100_0000 | UInt32(index) }

    /// `color_rgb(r, g, b)`: the tag for a truecolor sRGB value (`0x02_rrggbb`).
    public static func colorRGB(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> UInt32 {
        0x0200_0000 | UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
    }

    // MARK: Fields

    public var pane: UInt64
    public var seq: UInt32
    /// `FRAME_*` bits.
    public var flags: UInt8
    public var cols: UInt16
    /// Viewport row count.
    public var rows: UInt16
    /// Stable row index of the first viewport row.
    public var top: Int64
    public var cursorX: UInt16
    /// Stable row index of the cursor.
    public var cursorRow: Int64
    public var cursorVisible: Bool
    /// DECSCUSR numbering: 0 default, 1 blinking block, 2 steady block, 3 blinking underline,
    /// 4 steady underline, 5 blinking bar, 6 steady bar.
    public var cursorShape: UInt8
    /// `MODE_*` bits.
    public var modeBits: UInt8
    /// Changes when the pane's geometry changes discontinuously; every cached row of another
    /// epoch is stale (DESIGN §5).
    public var layoutEpoch: UInt32
    /// Stable index of the oldest row the server still holds.
    public var scrollbackTop: Int64
    public var inputSerial: UInt64
    /// Half-open stable row ranges whose cached rows are stale.
    public var invalidations: [RowRange]
    public var rowsData: [Row]

    public init(
        pane: UInt64, seq: UInt32, flags: UInt8, cols: UInt16, rows: UInt16, top: Int64,
        cursorX: UInt16, cursorRow: Int64, cursorVisible: Bool, cursorShape: UInt8, modeBits: UInt8,
        layoutEpoch: UInt32, scrollbackTop: Int64, inputSerial: UInt64,
        invalidations: [RowRange], rowsData: [Row]
    ) {
        self.pane = pane
        self.seq = seq
        self.flags = flags
        self.cols = cols
        self.rows = rows
        self.top = top
        self.cursorX = cursorX
        self.cursorRow = cursorRow
        self.cursorVisible = cursorVisible
        self.cursorShape = cursorShape
        self.modeBits = modeBits
        self.layoutEpoch = layoutEpoch
        self.scrollbackTop = scrollbackTop
        self.inputSerial = inputSerial
        self.invalidations = invalidations
        self.rowsData = rowsData
    }

    /// Whether ``frameFull`` is set.
    public var isFull: Bool { flags & Self.frameFull != 0 }
    /// Whether ``frameScrollback`` is set.
    public var isScrollback: Bool { flags & Self.frameScrollback != 0 }

    // MARK: Nested types

    /// A half-open range of stable rows, `start..<end`.
    public struct RowRange: Sendable, Equatable, Codable {
        public var start: Int64
        public var end: Int64
        public init(start: Int64, end: Int64) {
            self.start = start
            self.end = end
        }
        /// Whether `row` lies in `start..<end`.
        public func contains(_ row: Int64) -> Bool { row >= start && row < end }
    }

    /// One row of a pane, keyed by its stable row index.
    public struct Row: Sendable, Equatable, Codable {
        /// Stable row index.
        public var row: Int64
        /// `ROW_*` bits.
        public var bits: UInt8
        /// The row's text, trailing plain blanks trimmed.
        public var text: String
        /// Style runs covering `text` exactly; empty in TEXT_ONLY frames.
        public var runs: [Run]
        /// Image placements in wire order; empty without ``PaneFrame/rowImages`` (and in TEXT_ONLY
        /// frames).
        public var images: [ImagePlacement]

        public init(row: Int64, bits: UInt8, text: String, runs: [Run], images: [ImagePlacement] = []) {
            self.row = row
            self.bits = bits
            self.text = text
            self.runs = runs
            self.images = images
        }

        private enum CodingKeys: String, CodingKey {
            case row, bits, text, runs, images
        }

        /// Decodes a row of a snapshot (§4.6); snapshots written before rows had images decode
        /// with none.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            row = try container.decode(Int64.self, forKey: .row)
            bits = try container.decode(UInt8.self, forKey: .bits)
            text = try container.decode(String.self, forKey: .text)
            runs = try container.decode([Run].self, forKey: .runs)
            images = try container.decodeIfPresent([ImagePlacement].self, forKey: .images) ?? []
        }
    }

    /// One image drawn over columns ``column`` `..<` ``column`` `+` ``columns`` of a row (DESIGN §5,
    /// §6.5).
    public struct ImagePlacement: Sendable, Equatable, Codable {
        /// The first column the placement covers.
        public var column: UInt16
        /// Columns covered; at least 1.
        public var columns: UInt16
        /// Below the row's text when negative, above it otherwise.
        public var z: Int32
        /// The image's content-derived id (the first 8 bytes of its data's SHA-256, little-endian):
        /// the same id always means the same pixels, on every host.
        public var image: UInt64
        /// x0, y0, x1, y1 of the drawn quad in cell units (x in cell widths, y in row heights),
        /// relative to the top-left corner of cell ``column``.
        public var quad: SIMD4<Float>
        /// x0, y0, x1, y1: normalized texture coordinates (origin top-left) of the quad's top-left
        /// and bottom-right corners.
        public var texture: SIMD4<Float>

        public init(column: UInt16, columns: UInt16, z: Int32, image: UInt64, quad: SIMD4<Float>, texture: SIMD4<Float>) {
            self.column = column
            self.columns = columns
            self.z = z
            self.image = image
            self.quad = quad
            self.texture = texture
        }
    }

    /// A run of cells sharing one style.
    public struct Run: Sendable, Equatable, Codable {
        /// UTF-8 bytes of the row text covered by this run.
        public var bytes: UInt16
        /// Columns covered by this run.
        public var cols: UInt16
        /// Tagged colors (see ``TerminalColor``).
        public var fg: UInt32
        public var bg: UInt32
        public var ulColor: UInt32
        /// `ATTR_*` bits.
        public var attrs: UInt16
        /// Hyperlink id from the pane's link table; 0 = none.
        public var link: UInt16
        /// Per-cell UTF-8 byte lengths; non-nil exactly when ``PaneFrame/attrClusters`` is set.
        public var clusters: [UInt8]?

        public init(
            bytes: UInt16, cols: UInt16, fg: UInt32, bg: UInt32, ulColor: UInt32, attrs: UInt16,
            link: UInt16, clusters: [UInt8]?
        ) {
            self.bytes = bytes
            self.cols = cols
            self.fg = fg
            self.bg = bg
            self.ulColor = ulColor
            self.attrs = attrs
            self.link = link
            self.clusters = clusters
        }

        public var isBold: Bool { attrs & PaneFrame.attrBold != 0 }
        public var isDim: Bool { attrs & PaneFrame.attrDim != 0 }
        public var isItalic: Bool { attrs & PaneFrame.attrItalic != 0 }
        public var isReverse: Bool { attrs & PaneFrame.attrReverse != 0 }
        public var isStrike: Bool { attrs & PaneFrame.attrStrike != 0 }
        public var isInvisible: Bool { attrs & PaneFrame.attrInvisible != 0 }
        public var isOverline: Bool { attrs & PaneFrame.attrOverline != 0 }
        public var isWide: Bool { attrs & PaneFrame.attrWide != 0 }
        /// Columns per cell: 2 for wide runs, else 1.
        public var cellWidth: Int { isWide ? 2 : 1 }
        /// The underline style field.
        public var underline: UnderlineStyle {
            UnderlineStyle(rawValue: UInt8((attrs & PaneFrame.attrUnderlineMask) >> PaneFrame.attrUnderlineShift)) ?? .none
        }
        /// The blink field.
        public var blink: Blink {
            Blink(rawValue: UInt8((attrs & PaneFrame.attrBlinkMask) >> PaneFrame.attrBlinkShift)) ?? .none
        }
    }

    /// The 3-bit underline style of ``Run/attrs``.
    public enum UnderlineStyle: UInt8, Sendable, Codable, CaseIterable {
        case none = 0, single, double, curly, dotted, dashed
    }

    /// The 2-bit blink field of ``Run/attrs``.
    public enum Blink: UInt8, Sendable, Codable, CaseIterable {
        case none = 0, slow, rapid
    }

    /// Why a frame failed to decode, mirroring `iwez_proto::DecodeError`.
    public enum DecodeError: Error, Equatable, Sendable, CustomStringConvertible {
        /// The input ended before a field or a declared length was complete.
        case truncated
        /// The input is complete but breaks a v3 rule.
        case invalid(String)

        public var description: String {
            switch self {
            case .truncated: "truncated PaneFrame"
            case .invalid(let reason): "invalid PaneFrame: \(reason)"
            }
        }
    }
}

/// A decoded color tag of a ``PaneFrame/Run``.
public enum TerminalColor: Equatable, Sendable {
    /// The palette's default foreground/background (or the foreground, for underlines).
    case `default`
    /// Palette entry 0...255.
    case index(UInt8)
    /// Truecolor sRGB.
    case rgb(UInt8, UInt8, UInt8)

    /// Decodes a tag: `0` default, `0x01_0000ii` palette, `0x02_rrggbb` truecolor. Any other
    /// tag is treated as default.
    public init(tag: UInt32) {
        switch tag >> 24 {
        case 1 where tag & 0x00ff_ff00 == 0: self = .index(UInt8(tag & 0xff))
        case 2: self = .rgb(UInt8((tag >> 16) & 0xff), UInt8((tag >> 8) & 0xff), UInt8(tag & 0xff))
        default: self = .default
        }
    }
}

// MARK: - Decoding

extension PaneFrame {
    /// Decodes one v3 frame. Strict like the Rust decoder: reserved bits, out-of-range enum
    /// fields, runs that do not cover the text exactly, cell counts that disagree with the run's
    /// columns, malformed image sections and trailing bytes are all ``DecodeError/invalid(_:)``;
    /// checks run in wire order.
    public init(decoding bytes: some ContiguousBytes) throws(DecodeError) {
        let result: Result<PaneFrame, DecodeError> = bytes.withUnsafeBytes { raw in
            var reader = ByteReader(bytes: raw)
            do throws(DecodeError) {
                return .success(try PaneFrame.decode(&reader))
            } catch {
                return .failure(error)
            }
        }
        self = try result.get()
    }

    private static func decode(_ reader: inout ByteReader) throws(DecodeError) -> PaneFrame {
        let pane = try reader.u64()
        let seq = try reader.u32()
        let flags = try reader.u8()
        guard flags & ~(frameFull | frameTextOnly | frameScrollback) == 0 else {
            throw .invalid("reserved flag bits set")
        }
        let cols = try reader.u16()
        let rows = try reader.u16()
        let top = try reader.i64()
        let cursorX = try reader.u16()
        let cursorRow = try reader.i64()
        let cursorVisibleByte = try reader.u8()
        guard cursorVisibleByte <= 1 else { throw .invalid("cursor_visible is not 0 or 1") }
        let cursorShape = try reader.u8()
        guard cursorShape <= 6 else { throw .invalid("cursor_shape out of range") }
        let modeBits = try reader.u8()
        guard modeBits & ~(modeMouseGrabbed | modeReverseVideo) == 0 else {
            throw .invalid("reserved mode bits set")
        }
        let layoutEpoch = try reader.u32()
        let scrollbackTop = try reader.i64()
        let inputSerial = try reader.u64()

        let invalidationCount = Int(try reader.u16())
        var invalidations: [RowRange] = []
        invalidations.reserveCapacity(invalidationCount)
        for _ in 0..<invalidationCount {
            let start = try reader.i64()
            let end = try reader.i64()
            guard start <= end else { throw .invalid("invalidation start > end") }
            invalidations.append(RowRange(start: start, end: end))
        }

        let textOnly = flags & frameTextOnly != 0
        let rowCount = Int(try reader.u16())
        var rowsData: [Row] = []
        rowsData.reserveCapacity(rowCount)
        for _ in 0..<rowCount {
            rowsData.append(try decodeRow(&reader, textOnly: textOnly))
        }
        guard reader.isAtEnd else { throw .invalid("trailing bytes after the last row") }

        return PaneFrame(
            pane: pane, seq: seq, flags: flags, cols: cols, rows: rows, top: top,
            cursorX: cursorX, cursorRow: cursorRow, cursorVisible: cursorVisibleByte == 1,
            cursorShape: cursorShape, modeBits: modeBits, layoutEpoch: layoutEpoch,
            scrollbackTop: scrollbackTop, inputSerial: inputSerial,
            invalidations: invalidations, rowsData: rowsData)
    }

    private static func decodeRow(_ reader: inout ByteReader, textOnly: Bool) throws(DecodeError) -> Row {
        let index = try reader.i64()
        let bits = try reader.u8()
        guard bits & 0xe0 == 0 else { throw .invalid("reserved row bits set") }
        let hasImages = bits & rowImages != 0
        guard !(textOnly && hasImages) else { throw .invalid("image section in a text-only row") }
        let textLength = Int(try reader.u32())
        let textBytes = try reader.take(textLength)
        guard let text = String(validating: textBytes, as: UTF8.self) else {
            throw .invalid("row text is not UTF-8")
        }
        guard !textOnly else { return Row(row: index, bits: bits, text: text, runs: []) }

        let runCount = Int(try reader.u16())
        var runs: [Run] = []
        runs.reserveCapacity(runCount)
        var consumed = 0
        for _ in 0..<runCount {
            let byteCount = try reader.u16()
            let cols = try reader.u16()
            let fg = try reader.u32()
            let bg = try reader.u32()
            let ulColor = try reader.u32()
            let attrs = try reader.u16()
            let link = try reader.u16()
            guard attrs & 0xc000 == 0 else { throw .invalid("reserved attr bits set") }
            guard (attrs & attrUnderlineMask) >> attrUnderlineShift <= 5 else {
                throw .invalid("underline style out of range")
            }
            guard (attrs & attrBlinkMask) >> attrBlinkShift != 3 else {
                throw .invalid("blink value out of range")
            }
            let start = consumed
            consumed += Int(byteCount)
            guard consumed <= textLength else { throw .invalid("runs exceed text") }
            guard isCharBoundary(textBytes, consumed) else {
                throw .invalid("run splits a UTF-8 character")
            }
            let width = attrs & attrWide != 0 ? 2 : 1
            var clusters: [UInt8]?
            if attrs & attrClusters != 0 {
                let count = Int(try reader.u16())
                let lengths = Array(try reader.take(count))
                guard count * width == Int(cols) else { throw .invalid("run cols do not match its cells") }
                var offset = start
                for length in lengths {
                    guard length != 0 else { throw .invalid("empty cluster") }
                    offset += Int(length)
                }
                guard offset == consumed else { throw .invalid("cluster bytes do not sum to run bytes") }
                offset = start
                for length in lengths {
                    offset += Int(length)
                    guard isCharBoundary(textBytes, offset) else {
                        throw .invalid("cluster splits a UTF-8 character")
                    }
                }
                clusters = lengths
            } else {
                var scalars = 0
                for offset in start..<consumed where textBytes[offset] & 0xc0 != 0x80 {
                    scalars += 1
                }
                guard scalars * width == Int(cols) else { throw .invalid("run cols do not match its cells") }
            }
            runs.append(Run(
                bytes: byteCount, cols: cols, fg: fg, bg: bg, ulColor: ulColor, attrs: attrs,
                link: link, clusters: clusters))
        }
        guard consumed == textLength else { throw .invalid("runs do not cover text") }
        let images = try hasImages ? decodeImages(&reader) : []
        return Row(row: index, bits: bits, text: text, runs: runs, images: images)
    }

    /// The image section of a row with ``rowImages``: `n_images:u16` (at least 1), then the
    /// placements.
    private static func decodeImages(_ reader: inout ByteReader) throws(DecodeError) -> [ImagePlacement] {
        let count = Int(try reader.u16())
        guard count != 0 else { throw .invalid("empty image section") }
        var images: [ImagePlacement] = []
        images.reserveCapacity(count)
        for _ in 0..<count {
            let column = try reader.u16()
            let columns = try reader.u16()
            let z = try reader.i32()
            let image = try reader.u64()
            let quad = SIMD4(try reader.f32(), try reader.f32(), try reader.f32(), try reader.f32())
            let texture = SIMD4(try reader.f32(), try reader.f32(), try reader.f32(), try reader.f32())
            guard columns != 0 else { throw .invalid("image span with no columns") }
            guard (0..<4).allSatisfy({ quad[$0].isFinite && texture[$0].isFinite }) else {
                throw .invalid("image coordinates are not finite")
            }
            images.append(ImagePlacement(
                column: column, columns: columns, z: z, image: image, quad: quad, texture: texture))
        }
        return images
    }

    /// Whether `offset` starts a UTF-8 scalar in already-validated `bytes` (or is the end).
    private static func isCharBoundary(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> Bool {
        offset == bytes.count || bytes[offset] & 0xc0 != 0x80
    }
}

/// Little-endian reader over one frame.
private struct ByteReader {
    let bytes: UnsafeRawBufferPointer
    var position = 0

    var isAtEnd: Bool { position == bytes.count }

    mutating func take(_ count: Int) throws(PaneFrame.DecodeError) -> UnsafeRawBufferPointer {
        guard bytes.count - position >= count else { throw .truncated }
        defer { position += count }
        return UnsafeRawBufferPointer(rebasing: bytes[position..<(position + count)])
    }

    mutating func u8() throws(PaneFrame.DecodeError) -> UInt8 { try take(1)[0] }
    mutating func u16() throws(PaneFrame.DecodeError) -> UInt16 {
        UInt16(littleEndian: try take(2).loadUnaligned(as: UInt16.self))
    }
    mutating func u32() throws(PaneFrame.DecodeError) -> UInt32 {
        UInt32(littleEndian: try take(4).loadUnaligned(as: UInt32.self))
    }
    mutating func u64() throws(PaneFrame.DecodeError) -> UInt64 {
        UInt64(littleEndian: try take(8).loadUnaligned(as: UInt64.self))
    }
    mutating func i64() throws(PaneFrame.DecodeError) -> Int64 {
        Int64(littleEndian: try take(8).loadUnaligned(as: Int64.self))
    }
    mutating func i32() throws(PaneFrame.DecodeError) -> Int32 {
        Int32(littleEndian: try take(4).loadUnaligned(as: Int32.self))
    }
    mutating func f32() throws(PaneFrame.DecodeError) -> Float {
        Float(bitPattern: try u32())
    }
}

// MARK: - Cell layout

extension PaneFrame {
    /// One cell (grapheme cluster) of a row, placed at its server column.
    public struct Cell: Sendable, Equatable {
        /// The cell's text.
        public var text: Substring
        /// Server column of the cell's first column (authoritative, DESIGN §6.5).
        public var column: Int
        /// Columns the cell covers: 1 or 2.
        public var width: Int
        /// Index into ``Row/runs``, or -1 for rows without runs (TEXT_ONLY).
        public var runIndex: Int

        public init(text: Substring, column: Int, width: Int, runIndex: Int) {
            self.text = text
            self.column = column
            self.width = width
            self.runIndex = runIndex
        }
    }
}

extension PaneFrame.Row {
    /// The row's cells in column order. Runs split the text by bytes; within a run each cell
    /// is one cluster (``PaneFrame/Run/clusters``) or, without clusters, one Unicode scalar.
    /// Rows without runs (TEXT_ONLY) are laid out one grapheme per column.
    public func cells() -> [PaneFrame.Cell] {
        var cells: [PaneFrame.Cell] = []
        let utf8 = text.utf8
        if runs.isEmpty {
            var column = 0
            for index in text.indices {
                cells.append(PaneFrame.Cell(text: text[index...index], column: column, width: 1, runIndex: -1))
                column += 1
            }
            return cells
        }
        var start = utf8.startIndex
        var column = 0
        for (runIndex, run) in runs.enumerated() {
            let end = utf8.index(start, offsetBy: Int(run.bytes), limitedBy: utf8.endIndex) ?? utf8.endIndex
            let width = run.cellWidth
            if let clusters = run.clusters {
                var cellStart = start
                for (n, length) in clusters.enumerated() {
                    let cellEnd = utf8.index(cellStart, offsetBy: Int(length), limitedBy: end) ?? end
                    cells.append(PaneFrame.Cell(
                        text: text[cellStart..<cellEnd], column: column + n * width, width: width, runIndex: runIndex))
                    cellStart = cellEnd
                }
            } else {
                let scalars = text.unicodeScalars
                var n = 0
                var index = start
                while index < end {
                    let next = scalars.index(after: index)
                    cells.append(PaneFrame.Cell(
                        text: text[index..<next], column: column + n * width, width: width, runIndex: runIndex))
                    index = next
                    n += 1
                }
            }
            column += Int(run.cols)
            start = end
        }
        return cells
    }
}
