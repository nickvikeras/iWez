import CoreGraphics
import Foundation

/// Turns one row (or the cursor) into ``CellInstance``s, in the order a CoreText row drawing
/// paints (DESIGN §6.5): run backgrounds first, then per run its glyphs and decorations. Colors
/// are resolved here against the pane's ``TerminalPalette`` (§5), so the GPU only tints. A row's
/// image placements become ``ImageQuad``s, drawn by the renderer between the backgrounds and the
/// glyphs (`z < 0`) or after the glyphs and decorations (`z >= 0`).
///
/// Geometry is in device pixels: x from the content's left edge, y from the row's top, so a
/// row's instances do not depend on where the row is shown and scrolling never rebuilds them.
struct RowInstanceBuilder: Sendable {
    let metrics: CellMetrics
    let palette: TerminalPalette
    let modeBits: UInt8
    let detail: RenderDetail
    /// Nil in `.blocks` detail, which draws no glyphs.
    let atlas: GlyphAtlas?

    /// A row's instances, the blink classes they use, and the glyphs the atlas does not hold yet.
    struct Output: Sendable {
        var instances: [CellInstance] = []
        /// The first `backgroundCount` instances are the run backgrounds.
        var backgroundCount = 0
        /// Placements with `z < 0` and with `z >= 0`, each in wire order; empty in `.blocks` detail.
        var imagesBelowText: [ImageQuad] = []
        var imagesAboveText: [ImageQuad] = []
        /// Bit `n` set: some instance has blink class `n`.
        var blinkClasses: UInt8 = 0
        /// Glyphs left out because the atlas has not rasterized them; the renderer rasterizes
        /// them off the main thread and builds the row again (DESIGN §6.2).
        var missingGlyphs: Set<GlyphKey> = []
    }

    // MARK: Rows

    func build(_ row: PaneFrame.Row) -> Output {
        var output = Output()
        let transform = RowTransform(metrics: metrics, rowBits: row.bits)
        if detail == .glyphs { appendImages(row.images, transform: transform, into: &output) }
        let cells = row.cells()
        if row.runs.isEmpty {
            let colors = palette.resolve(nil, modeBits: modeBits)
            appendText(cells[...], bold: false, italic: false, color: colors.foreground, blink: 0,
                       transform: transform, into: &output)
            return output
        }

        var styles: [ResolvedColors] = []
        styles.reserveCapacity(row.runs.count)
        var runStart: [Int] = []
        runStart.reserveCapacity(row.runs.count)
        var column = 0
        for run in row.runs {
            let colors = palette.resolve(run, modeBits: modeBits)
            styles.append(colors)
            runStart.append(column)
            if !colors.backgroundIsDefault {
                output.instances.append(CellInstance(
                    rect: transform.pixels(span(column, Int(run.cols))), kind: .solid,
                    color: CellInstance.pack(colors.background)))
            }
            column += Int(run.cols)
        }
        output.backgroundCount = output.instances.count

        var cellIndex = 0
        for (runIndex, run) in row.runs.enumerated() {
            let first = cellIndex
            while cellIndex < cells.count, cells[cellIndex].runIndex == runIndex { cellIndex += 1 }
            let colors = styles[runIndex]
            guard colors.textVisible else { continue }
            let blink = run.blink.rawValue
            if colors.foreground != colors.background {
                appendText(cells[first..<cellIndex], bold: run.isBold, italic: run.isItalic,
                           color: colors.foreground, blink: blink, transform: transform, into: &output)
            }
            if detail == .glyphs {
                appendDecorations(run, start: runStart[runIndex], colors: colors, blink: blink,
                                  transform: transform, into: &output)
            }
        }
        return output
    }

    /// Glyphs (or `.blocks` cells) of `cells` (one run's, in column order) in `color`.
    private func appendText(
        _ cells: ArraySlice<PaneFrame.Cell>, bold: Bool, italic: Bool, color: UInt32, blink: UInt8,
        transform: RowTransform, into output: inout Output
    ) {
        let packed = CellInstance.pack(color)
        for index in cells.indices {
            let cell = cells[index]
            let isBlank = cell.text.unicodeScalars.allSatisfy { $0 == " " }
            if isBlank { continue }
            switch detail {
            case .blocks:
                output.instances.append(CellInstance(
                    rect: transform.pixels(blockRect(cell)), kind: .solid, color: packed, blink: blink))
            case .glyphs:
                var glyphKey = key(for: cell, bold: bold, italic: italic, rowScale: transform.rowScale)
                if glyphKey.kind == .text, JoiningScripts.contains(cell.text) {
                    glyphKey.joinedBefore = joined(cells, index - 1)
                    glyphKey.joinedAfter = joined(cells, index + 1)
                }
                guard let entry = glyph(glyphKey, into: &output) else { continue }
                output.instances.append(glyphInstance(
                    entry, cellOrigin: transform.pixelOrigin(column: cell.column), color: packed, blink: blink))
            }
            if blink != 0 { output.blinkClasses |= 1 << blink }
        }
    }

    /// The cluster of `cells[index]` when it exists and is of a joining script, else empty: a
    /// neighbour a joining-script cell is shaped with (``GlyphKey/joinedBefore``).
    private func joined(_ cells: ArraySlice<PaneFrame.Cell>, _ index: Int) -> String {
        guard cells.indices.contains(index), JoiningScripts.contains(cells[index].text) else { return "" }
        return String(cells[index].text)
    }

    /// The atlas key of a cell's glyph on its own (the cursor's, and every cell's outside a
    /// joining script).
    private func key(for cell: PaneFrame.Cell, bold: Bool, italic: Bool, rowScale: RowScale) -> GlyphKey {
        let scalars = cell.text.unicodeScalars
        if scalars.count == 1, let scalar = scalars.first, CustomGlyphs.contains(scalar) {
            return GlyphKey(kind: .custom, text: String(cell.text), columns: UInt8(cell.width), rowScale: rowScale)
        }
        return GlyphKey(
            kind: .text, text: String(cell.text), bold: bold, italic: italic, columns: UInt8(cell.width),
            rowScale: rowScale)
    }

    /// The atlas entry of `key` if the atlas holds it; a miss is recorded in `output`. Never
    /// rasterizes: building runs on the main thread.
    private func glyph(_ key: GlyphKey, into output: inout Output) -> AtlasEntry? {
        guard let atlas else { return nil }
        switch atlas.cachedEntry(for: key) {
        case .entry(let entry): return entry
        case .blank: return nil
        case .miss:
            output.missingGlyphs.insert(key)
            return nil
        }
    }

    private func glyphInstance(_ entry: AtlasEntry, cellOrigin: SIMD2<Float>, color: UInt32, blink: UInt8) -> CellInstance {
        CellInstance(
            rect: SIMD4(
                cellOrigin.x + Float(entry.offsetX), cellOrigin.y + Float(entry.offsetY),
                Float(entry.width), Float(entry.height)),
            kind: entry.isColor ? .colorGlyph : .coverage, color: color,
            atlas: SIMD4(entry.x, entry.y, 0, 0), blink: blink)
    }

    /// Underline (in the underline color), strike-through and overline (in the foreground).
    private func appendDecorations(
        _ run: PaneFrame.Run, start: Int, colors: ResolvedColors, blink: UInt8, transform: RowTransform,
        into output: inout Output
    ) {
        let span = span(start, Int(run.cols))
        let thickness = metrics.lineThickness
        let before = output.instances.count
        func solid(_ rect: CGRect, _ rgb: UInt32) {
            output.instances.append(CellInstance(
                rect: transform.pixels(rect), kind: .solid, color: CellInstance.pack(rgb), blink: blink))
        }
        func dashes(dash: CGFloat, period: CGFloat) {
            let y = metrics.underlineY
            let scale = metrics.scale * transform.rowScale.x
            output.instances.append(CellInstance(
                rect: transform.pixels(CGRect(x: span.minX, y: y, width: span.width, height: thickness)),
                kind: .dashes, color: CellInstance.pack(colors.underline),
                atlas: SIMD4(0, 0, UInt16((dash * scale).rounded()), UInt16((period * scale).rounded())),
                blink: blink))
        }

        let y = metrics.underlineY
        switch run.underline {
        case .none:
            break
        case .single:
            solid(CGRect(x: span.minX, y: y, width: span.width, height: thickness), colors.underline)
        case .double:
            let upper = min(y, metrics.cellHeight - 3 * thickness)
            solid(CGRect(x: span.minX, y: upper, width: span.width, height: thickness), colors.underline)
            solid(CGRect(x: span.minX, y: upper + 2 * thickness, width: span.width, height: thickness), colors.underline)
        case .curly:
            let tile = GlyphKey(kind: .curlyUnderline, text: "", rowScale: transform.rowScale)
            if let entry = glyph(tile, into: &output) {
                let color = CellInstance.pack(colors.underline)
                for column in start..<(start + Int(run.cols)) {
                    output.instances.append(glyphInstance(
                        entry, cellOrigin: transform.pixelOrigin(column: column), color: color, blink: blink))
                }
            }
        case .dotted:
            dashes(dash: thickness, period: 2 * thickness)
        case .dashed:
            let dash = max(thickness, (metrics.cellWidth * 0.5 * metrics.scale).rounded() / metrics.scale)
            dashes(dash: dash, period: 2 * dash)
        }
        if run.isStrike {
            solid(CGRect(x: span.minX, y: metrics.strikeY, width: span.width, height: thickness), colors.foreground)
        }
        if run.isOverline {
            solid(CGRect(x: span.minX, y: 0, width: span.width, height: thickness), colors.foreground)
        }
        if blink != 0, output.instances.count > before { output.blinkClasses |= 1 << blink }
    }

    // MARK: Cursor

    /// The cursor at `cursor.x` of `row` (DECSCUSR shapes; 0 is a block): a block with the cell's
    /// glyph in the palette's cursor colors, an underline or a bar, covering the cell under the
    /// cursor (2 columns on a wide cell), placed with the row's transform (a double-width row
    /// doubles it; a double-height row shows its half). Returns the instances and the row-local
    /// clip rectangle.
    func buildCursor(_ cursor: PaneRowStore.Cursor, row: PaneFrame.Row?) -> (output: Output, clip: SIMD4<Float>) {
        let cell = row?.cells().first { $0.column == cursor.x }
        let columns = cell?.width ?? 1
        let rect = CGRect(
            x: CGFloat(cursor.x) * metrics.cellWidth, y: 0,
            width: CGFloat(columns) * metrics.cellWidth, height: metrics.cellHeight)
        let transform = RowTransform(metrics: metrics, rowBits: row?.bits ?? 0)
        let cursorColor = CellInstance.pack(palette.cursorBg)
        let bar = max(metrics.lineThickness, 2 / metrics.scale)
        var output = Output()
        switch cursor.shape {
        case 3, 4:
            output.instances.append(CellInstance(
                rect: transform.pixels(CGRect(x: rect.minX, y: metrics.cellHeight - bar, width: rect.width, height: bar)),
                kind: .solid, color: cursorColor))
        case 5, 6:
            output.instances.append(CellInstance(
                rect: transform.pixels(CGRect(x: rect.minX, y: 0, width: bar, height: metrics.cellHeight)),
                kind: .solid, color: cursorColor))
        default:
            output.instances.append(CellInstance(rect: transform.pixels(rect), kind: .solid, color: cursorColor))
            if detail == .glyphs, let row, let cell, !cell.text.unicodeScalars.allSatisfy({ $0 == " " }) {
                let run = cell.runIndex >= 0 ? row.runs[cell.runIndex] : nil
                if !(run?.isInvisible ?? false),
                   let entry = glyph(
                       key(for: cell, bold: run?.isBold ?? false, italic: run?.isItalic ?? false,
                           rowScale: transform.rowScale),
                       into: &output) {
                    output.instances.append(glyphInstance(
                        entry, cellOrigin: transform.pixelOrigin(column: cell.column),
                        color: CellInstance.pack(palette.cursorFg), blink: 0))
                }
            }
        }
        var clip = transform.pixels(rect).clipRect
        clip.y = max(clip.y, 0)
        clip.w = min(clip.w, Float(metrics.cellHeight * metrics.scale))
        return (output, clip)
    }

    // MARK: Images

    /// The row's placements as quads (DESIGN §5 placement semantics): the quad, in cell units from
    /// the top-left corner of cell `column`, mapped to points with the cell size and then through
    /// the row's transform like every other quad of the row. Padding can put a quad past the row's
    /// edges; the renderer clips image quads to the drawn region only. A quad with no area draws
    /// nothing.
    private func appendImages(_ placements: [PaneFrame.ImagePlacement], transform: RowTransform, into output: inout Output) {
        for placement in placements {
            let quad = placement.quad
            guard quad.z > quad.x, quad.w > quad.y else { continue }
            let rect = CGRect(
                x: (CGFloat(placement.column) + CGFloat(quad.x)) * metrics.cellWidth, y: CGFloat(quad.y) * metrics.cellHeight,
                width: CGFloat(quad.z - quad.x) * metrics.cellWidth, height: CGFloat(quad.w - quad.y) * metrics.cellHeight)
            let image = ImageQuad(
                image: placement.image, instance: ImageInstance(rect: transform.pixels(rect), texture: placement.texture))
            if placement.z < 0 {
                output.imagesBelowText.append(image)
            } else {
                output.imagesAboveText.append(image)
            }
        }
    }

    // MARK: Geometry

    /// Columns `column ..< column + count` of the row, in points.
    private func span(_ column: Int, _ count: Int) -> CGRect {
        CGRect(
            x: CGFloat(column) * metrics.cellWidth, y: 0,
            width: CGFloat(count) * metrics.cellWidth, height: metrics.cellHeight)
    }

    /// A `.blocks` cell: the cell's columns over the x-height band, from the top of lowercase
    /// letters to the baseline, so rows read as lines of text with gaps between them.
    private func blockRect(_ cell: PaneFrame.Cell) -> CGRect {
        let xHeight = 2 * (metrics.baseline - metrics.strikeY)
        let top = ((metrics.baseline - xHeight) * metrics.scale).rounded(.down) / metrics.scale
        return CGRect(
            x: CGFloat(cell.column) * metrics.cellWidth, y: max(0, top),
            width: CGFloat(cell.width) * metrics.cellWidth, height: metrics.baseline - max(0, top))
    }
}

/// One image placement of a built row: the image it shows and its quad.
struct ImageQuad: Sendable, Equatable {
    /// The image's content-derived id (``PaneFrame/ImagePlacement/image``).
    var image: UInt64
    var instance: ImageInstance
}

/// The row transform of a CoreText row drawing, from row points to row-local device pixels:
/// `DOUBLE_WIDTH` scales x by 2; `DOUBLE_HEIGHT_TOP` scales both by 2; `DOUBLE_HEIGHT_BOTTOM`
/// also shifts up one cell height so the row shows the lower half.
struct RowTransform {
    let scale: CGFloat
    let rowScale: RowScale
    /// Vertical offset in points after scaling.
    let offsetY: CGFloat
    let cellWidth: CGFloat

    init(metrics: CellMetrics, rowBits: UInt8) {
        scale = metrics.scale
        rowScale = RowScale(rowBits: rowBits)
        offsetY = rowBits & PaneFrame.rowDoubleHeightBottom != 0 ? -metrics.cellHeight : 0
        cellWidth = metrics.cellWidth
    }

    func pixels(_ rect: CGRect) -> SIMD4<Float> {
        SIMD4(
            Float(rect.minX * rowScale.x * scale), Float((rect.minY * rowScale.y + offsetY) * scale),
            Float(rect.width * rowScale.x * scale), Float(rect.height * rowScale.y * scale))
    }

    /// The top-left of the cell at `column`, in device pixels.
    func pixelOrigin(column: Int) -> SIMD2<Float> {
        SIMD2(Float(CGFloat(column) * cellWidth * rowScale.x * scale), Float(offsetY * scale))
    }
}

extension SIMD4<Float> {
    /// An `x, y, width, height` rectangle as `minX, minY, maxX, maxY`.
    var clipRect: SIMD4<Float> { SIMD4(x, y, x + z, y + w) }
}
