import CoreGraphics
import CoreText
import Foundation

/// How a row's `ROW_*` bits (DESIGN §5) scale its cells: `DOUBLE_WIDTH` doubles them
/// horizontally; `DOUBLE_HEIGHT_TOP`/`BOTTOM` double them both ways, each row showing one half.
public enum RowScale: UInt8, Sendable, Hashable {
    case normal
    case doubleWidth
    case doubleHeight

    public init(rowBits: UInt8) {
        if rowBits & (PaneFrame.rowDoubleHeightTop | PaneFrame.rowDoubleHeightBottom) != 0 {
            self = .doubleHeight
        } else if rowBits & PaneFrame.rowDoubleWidth != 0 {
            self = .doubleWidth
        } else {
            self = .normal
        }
    }

    /// Horizontal scale factor.
    public var x: CGFloat { self == .normal ? 1 : 2 }
    /// Vertical scale factor.
    public var y: CGFloat { self == .doubleHeight ? 2 : 1 }
}

/// One distinct atlas glyph: a cell's cluster in one style and width class (with the neighbouring
/// clusters its letters join, see ``joinedBefore``), a custom glyph, or the one-cell tile of a
/// curly underline (DESIGN §6.5).
struct GlyphKey: Hashable, Sendable {
    enum Kind: UInt8, Sendable {
        /// A grapheme cluster drawn by CoreText along the §6.5 font chain.
        case text
        /// A ``CustomGlyphs`` scalar drawn from its `CGPath`s.
        case custom
        /// One cell of a curly underline (the sine has one period per cell).
        case curlyUnderline
    }

    var kind: Kind
    /// The cluster (``Kind/text``) or the scalar (``Kind/custom``); empty for underline tiles.
    var text: String
    /// For a ``Kind/text`` cluster of a joining script (``JoiningScripts``): the previous and
    /// the next cell's cluster of the same run when those are of a joining script too, else
    /// empty. They are shaped together with ``text`` and only ``text``'s glyphs are drawn, so a
    /// letter takes the contextual form (initial, medial, final) its neighbours give it, as in a
    /// CoreText row drawing that shapes the run as one line.
    var joinedBefore = ""
    var joinedAfter = ""
    var bold = false
    var italic = false
    /// Columns the cell covers: 1 or 2 (`WIDE`).
    var columns: UInt8 = 1
    var rowScale: RowScale = .normal
}

/// Scripts whose letters join their neighbours (cursive joining, Unicode's `ArabicShaping.txt`):
/// Arabic, Syriac, N'Ko, Mandaic, Mongolian, Phags-pa, Manichaean, Psalter Pahlavi, Hanifi
/// Rohingya, Sogdian, Old Uyghur, Chorasmian and Adlam, by block. The Arabic presentation forms
/// are already shaped and are not included.
enum JoiningScripts {
    /// Arabic, Syriac and Arabic Supplement; N'Ko; Mandaic, Syriac Supplement and Arabic
    /// Extended-B/A; Mongolian; Phags-pa; Manichaean; Psalter Pahlavi; Hanifi Rohingya; Sogdian,
    /// Old Uyghur and Chorasmian; Adlam.
    private static let blocks: [ClosedRange<UInt32>] = [
        0x0600...0x077F, 0x07C0...0x07FF, 0x0840...0x08FF, 0x1800...0x18AF, 0xA840...0xA87F, 0x10AC0...0x10AFF,
        0x10B80...0x10BAF, 0x10D00...0x10D3F, 0x10F30...0x10FDF, 0x1E900...0x1E95F,
    ]

    /// Whether `cluster`'s base character belongs to a joining script.
    static func contains(_ cluster: Substring) -> Bool {
        guard let first = cluster.unicodeScalars.first, first.value >= 0x0600 else { return false }
        return blocks.contains { $0.contains(first.value) }
    }
}

/// A rasterized glyph, cropped to its ink.
struct GlyphBitmap: Sendable {
    var width: Int
    var height: Int
    /// BGRA premultiplied sRGB (color glyphs such as emoji) instead of 8-bit coverage.
    var isColor: Bool
    /// `width × height` pixels, tightly packed, top row first: 1 byte (coverage) or 4 (BGRA).
    var bytes: [UInt8]
    /// Top-left of the bitmap relative to the top-left of the (row-scaled) cell, in device pixels.
    var offsetX: Int
    var offsetY: Int
}

/// Rasterizes single glyphs with CoreText for the glyph atlas (the §6.5 CoreText stage).
/// Stateless and `Sendable`: glyphs can be rasterized on any thread.
///
/// Each glyph is drawn exactly where a CoreText row drawing puts it, relative to its cell:
/// primary-font clusters at the cell's left edge on the pixel-snapped baseline (wide cells
/// centred); clusters from other fonts (fallback, emoji, Nerd Font icons) scaled down if needed,
/// centred and clipped to their 1- or 2-column cell; ``CustomGlyphs`` filling the cell. A cluster
/// of a joining script is shaped between the neighbours it joins (``GlyphKey/joinedBefore``), so
/// it gets the contextual glyphs a row drawing shaping the whole run gives its cell (a ligature
/// spanning two cells, such as Arabic lam-alef, is drawn in the first cell). Because cell origins
/// are whole device pixels, a glyph rasterized once lands on the same pixels in every cell that
/// shows it.
public struct GlyphRasterizer: Sendable {
    public let fonts: TerminalFontSet
    public let metrics: CellMetrics

    /// A rasterizer for the terminal font at `fontSize` points and `scale` device pixels per point.
    public init(fontSize: CGFloat, scale: CGFloat) {
        let fonts = TerminalFontSet(size: fontSize)
        self.fonts = fonts
        self.metrics = fonts.metrics(scale: scale)
    }

    /// Cell width in whole device pixels.
    var cellWidthPixels: Int { Int((metrics.cellWidth * metrics.scale).rounded()) }
    /// Cell height in whole device pixels.
    var cellHeightPixels: Int { Int((metrics.cellHeight * metrics.scale).rounded()) }

    /// Rasterizes `key`; nil when it has no ink.
    func rasterize(_ key: GlyphKey) -> GlyphBitmap? {
        let scaleX = key.rowScale.x
        let scaleY = key.rowScale.y
        let spanPixels = Int(key.columns) * cellWidthPixels * Int(scaleX)
        let heightPixels = cellHeightPixels * Int(scaleY)
        // Primary-font glyphs may overhang their cell sideways (italics); rows clip them.
        let pad = key.kind == .text ? spanPixels : 0
        let cellRect = CGRect(
            x: 0, y: 0, width: CGFloat(key.columns) * metrics.cellWidth, height: metrics.cellHeight)

        let shaped: [ShapedRun]
        let isColor: Bool
        switch key.kind {
        case .text:
            let style = fonts.font(bold: key.bold, italic: key.italic)
            let font = fonts.font(for: Substring(key.text), style: style)
            if key.joinedBefore.isEmpty, key.joinedAfter.isEmpty {
                shaped = shape(Substring(key.text), font: font)
            } else {
                let start = key.joinedBefore.utf16.count
                shaped = shape(
                    Substring(key.joinedBefore + key.text + key.joinedAfter), font: font,
                    keeping: start..<(start + key.text.utf16.count))
            }
            isColor = shaped.contains { CTFontGetSymbolicTraits($0.font).contains(.traitColorGlyphs) }
        case .custom, .curlyUnderline:
            shaped = []
            isColor = false
        }

        let width = spanPixels + 2 * pad
        guard width > 0, heightPixels > 0,
              let context = Self.makeContext(width: width, height: heightPixels, color: isColor)
        else { return nil }
        // y-down device pixels, then the row's scale in points with the cell's top-left at the origin.
        context.translateBy(x: 0, y: CGFloat(heightPixels))
        context.scaleBy(x: 1, y: -1)
        context.translateBy(x: CGFloat(pad), y: 0)
        context.scaleBy(x: metrics.scale * scaleX, y: metrics.scale * scaleY)
        context.textMatrix = .identity
        context.setShouldSmoothFonts(false)
        let white = CGColor(gray: 1, alpha: 1)
        context.setFillColor(white)
        context.setStrokeColor(white)

        let pixelScale = metrics.scale * scaleY
        switch key.kind {
        case .text:
            for run in shaped {
                draw(run, cell: cellRect, columns: Int(key.columns), in: context)
            }
        case .custom:
            guard let scalar = key.text.unicodeScalars.first else { return nil }
            _ = CustomGlyphs.draw(
                scalar, in: context, cell: cellRect, color: white, scale: pixelScale,
                underlineThickness: metrics.lineThickness * pixelScale)
        case .curlyUnderline:
            drawCurlyTile(cell: cellRect, in: context)
        }
        return Self.crop(context, width: width, height: heightPixels, isColor: isColor, originX: pad)
    }

    // MARK: Text

    /// One CoreText glyph run of a cluster.
    struct ShapedRun {
        var font: CTFont
        var glyphs: [CGGlyph]
        var positions: [CGPoint]
        var advances: [CGSize]
    }

    /// Shapes `text` in `font` (CoreText may still pick other fonts for parts of it). With
    /// `keeping`, only the glyphs CoreText maps to those UTF-16 offsets of `text` are returned
    /// (a cluster shaped in context, with glyph positions from that context).
    func shape(_ text: Substring, font: CTFont, keeping kept: Range<Int>? = nil) -> [ShapedRun] {
        let attributed = NSAttributedString(string: String(text), attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        let glyphRuns = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        return glyphRuns.compactMap { glyphRun in
            let count = CTRunGetGlyphCount(glyphRun)
            guard count > 0 else { return nil }
            let attributes = CTRunGetAttributes(glyphRun) as NSDictionary
            let runFont = attributes[kCTFontAttributeName as String].map { $0 as! CTFont } ?? font
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            let all = CFRange(location: 0, length: count)
            CTRunGetGlyphs(glyphRun, all, &glyphs)
            CTRunGetPositions(glyphRun, all, &positions)
            CTRunGetAdvances(glyphRun, all, &advances)
            guard let kept else {
                return ShapedRun(font: runFont, glyphs: glyphs, positions: positions, advances: advances)
            }
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetStringIndices(glyphRun, all, &indices)
            let keep = (0..<count).filter { kept.contains(indices[$0]) }
            guard !keep.isEmpty else { return nil }
            return ShapedRun(
                font: runFont, glyphs: keep.map { glyphs[$0] }, positions: keep.map { positions[$0] },
                advances: keep.map { advances[$0] })
        }
    }

    /// Draws one glyph run of a cluster whose cell is `cell` (y-down points).
    private func draw(_ run: ShapedRun, cell: CGRect, columns: Int, in context: CGContext) {
        if fonts.isPrimary(run.font) {
            let origin = run.positions[0].x
            let advance = run.advances.reduce(0) { $0 + $1.width }
            let left = columns > 1 ? cell.minX + (cell.width - advance) / 2 : cell.minX
            let placed = run.positions.map { CGPoint(x: left + $0.x - origin, y: $0.y) }
            context.saveGState()
            context.translateBy(x: 0, y: metrics.baseline)
            context.scaleBy(x: 1, y: -1)
            CTFontDrawGlyphs(run.font, run.glyphs, placed, run.glyphs.count, context)
            context.restoreGState()
        } else {
            drawClamped(run, cell: cell, in: context)
        }
    }

    /// Draws a run from a non-primary font, scaled down to fit and clipped to its cell.
    private func drawClamped(_ run: ShapedRun, cell rect: CGRect, in context: CGContext) {
        let font = run.font
        let glyphs = run.glyphs
        let origin = run.positions[0].x
        let relative = run.positions.map { CGPoint(x: $0.x - origin, y: $0.y) }
        var boxes = [CGRect](repeating: .zero, count: glyphs.count)
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &boxes, glyphs.count)
        var ink = CGRect.null
        for (box, position) in zip(boxes, relative) where !box.isEmpty {
            ink = ink.union(box.offsetBy(dx: position.x, dy: position.y))
        }
        guard !ink.isNull, ink.width > 0, ink.height > 0 else { return }
        let advance = run.advances.reduce(0) { $0 + $1.width }
        if CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) {
            // Bitmap (emoji) glyphs can paint past their reported bounds: fit the whole line box.
            let descent = CTFontGetDescent(font)
            ink = ink.union(CGRect(x: 0, y: -descent, width: advance, height: CTFontGetAscent(font) + descent))
        }
        let fit = min(1, rect.width / ink.width, rect.height / ink.height)

        // Horizontal: center the scaled advance (keeping the font's side bearings) when the ink
        // then stays inside the cell, else center the ink.
        var left = rect.minX + (rect.width - advance * fit) / 2
        if left + ink.minX * fit < rect.minX || left + ink.maxX * fit > rect.maxX {
            left = rect.midX - ink.midX * fit
        }
        // Vertical: the grid baseline unless the ink would leave the cell, else center the ink.
        var baseline = rect.minY + metrics.baseline
        if baseline - ink.maxY * fit < rect.minY || baseline - ink.minY * fit > rect.maxY {
            baseline = rect.midY + ink.midY * fit
        }

        context.saveGState()
        context.clip(to: rect)
        context.translateBy(x: left, y: baseline)
        context.scaleBy(x: fit, y: -fit)
        CTFontDrawGlyphs(font, glyphs, relative, glyphs.count, context)
        context.restoreGState()
    }

    // MARK: Decorations

    /// One cell of a curly underline: a sine with one period per cell, 8 line segments per period,
    /// in the space between the underline position and the cell bottom. The curve is stroked across
    /// the neighbouring cells too and clipped to this one, so tiles join seamlessly.
    private func drawCurlyTile(cell: CGRect, in context: CGContext) {
        let thickness = metrics.lineThickness
        let height = metrics.cellHeight
        let y = metrics.underlineY
        let amplitude = max(thickness, min(height - y - thickness, 2 * thickness)) / 2
        let center = min(y + amplitude, height - amplitude - thickness / 2)
        let period = cell.width
        let path = CGMutablePath()
        let steps = 24
        for step in 0...steps {
            let x = -period + 3 * period * CGFloat(step) / CGFloat(steps)
            let point = CGPoint(x: x, y: center + amplitude * sin((x + period) / period * 2 * .pi))
            if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        context.saveGState()
        context.clip(to: cell)
        context.addPath(path)
        context.setLineWidth(thickness)
        context.strokePath()
        context.restoreGState()
    }

    // MARK: Bitmaps

    /// A cleared bitmap context: 8-bit coverage (alpha only), or BGRA premultiplied sRGB.
    private static func makeContext(width: Int, height: Int, color: Bool) -> CGContext? {
        if color {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            return CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        }
        // Alpha-only contexts ignore the color space; Swift's initializer requires one.
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
    }

    /// Crops `context`'s pixels to their ink; `originX` is the cell's left edge in the bitmap.
    private static func crop(_ context: CGContext, width: Int, height: Int, isColor: Bool, originX: Int) -> GlyphBitmap? {
        guard let data = context.data else { return nil }
        let bytesPerPixel = isColor ? 4 : 1
        let bytesPerRow = context.bytesPerRow
        let pixels = data.bindMemory(to: UInt8.self, capacity: bytesPerRow * height)
        let alphaOffset = isColor ? 3 : 0
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = pixels + y * bytesPerRow
            for x in 0..<width where row[x * bytesPerPixel + alphaOffset] != 0 {
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let cropWidth = maxX - minX + 1
        let cropHeight = maxY - minY + 1
        var bytes = [UInt8](repeating: 0, count: cropWidth * cropHeight * bytesPerPixel)
        bytes.withUnsafeMutableBytes { out in
            for y in 0..<cropHeight {
                let source = pixels + (minY + y) * bytesPerRow + minX * bytesPerPixel
                let destination = out.baseAddress! + y * cropWidth * bytesPerPixel
                destination.copyMemory(from: source, byteCount: cropWidth * bytesPerPixel)
            }
        }
        return GlyphBitmap(
            width: cropWidth, height: cropHeight, isColor: isColor, bytes: bytes,
            offsetX: minX - originX, offsetY: minY)
    }
}
