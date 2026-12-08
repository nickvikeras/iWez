import CoreGraphics
import CoreText
import Foundation
@testable import IWezRender

/// The CoreText row drawing the Metal renderer must reproduce (DESIGN §6.5): each row drawn into
/// its own bitmap with CoreText and CoreGraphics, the cursor into another, composited like row
/// layers under a cursor layer. The reference for ``MetalPixelTests``.
struct ReferenceRowDrawer {
    let fonts: TerminalFontSet
    let metrics: CellMetrics

    init(fontSize: CGFloat, scale: CGFloat) {
        let fonts = TerminalFontSet(size: fontSize)
        self.fonts = fonts
        self.metrics = fonts.metrics(scale: scale)
    }

    // MARK: Screens

    /// The `store`'s rows from `displayTop` and its cursor, as the renderer's content.
    func image(of store: PaneRowStore, displayTop: Int64, palette: TerminalPalette) -> CGImage? {
        let size = metrics.contentSize(columns: store.cols, rows: store.rows)
        let width = Int((size.width * metrics.scale).rounded())
        let height = Int((size.height * metrics.scale).rounded())
        let rowHeight = Int((metrics.cellHeight * metrics.scale).rounded())
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        // Device pixels, y up: an image whose top is at pixel row `y` goes at `height - y - its height`.
        func place(_ image: CGImage, x: Int, y: Int) {
            context.draw(image, in: CGRect(x: x, y: height - y - image.height, width: image.width, height: image.height))
        }
        context.setFillColor(TerminalPalette.cgColor(palette.defaultBackground(modeBits: store.modeBits)))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for index in 0..<store.rows {
            guard let row = store.row(displayTop + Int64(index)),
                  let image = makeRowImage(row, columns: store.cols, palette: palette, modeBits: store.modeBits)
            else { continue }
            place(image, x: 0, y: index * rowHeight)
        }
        let cursor = store.cursor
        if store.hasFrame, cursor.visible, cursor.row >= displayTop, cursor.row < displayTop + Int64(store.rows),
           let image = makeCursorImage(cursor, row: store.row(cursor.row), palette: palette, modeBits: store.modeBits) {
            let x = Int((CGFloat(cursor.x) * metrics.cellWidth * metrics.scale).rounded())
            place(image, x: x, y: Int(cursor.row - displayTop) * rowHeight)
        }
        return context.makeImage()
    }

    /// An opaque sRGB bitmap context of `size` points, with a y-down user space in points.
    func makeContext(size: CGSize) -> CGContext? {
        let width = Int((size.width * metrics.scale).rounded())
        let height = Int((size.height * metrics.scale).rounded())
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: metrics.scale, y: -metrics.scale)
        context.textMatrix = .identity
        context.setShouldSmoothFonts(false)
        return context
    }

    func makeRowImage(_ row: PaneFrame.Row?, columns: Int, palette: TerminalPalette, modeBits: UInt8) -> CGImage? {
        let size = metrics.contentSize(columns: columns, rows: 1)
        guard let context = makeContext(size: size) else { return nil }
        draw(row, columns: columns, palette: palette, modeBits: modeBits, in: context)
        return context.makeImage()
    }

    func makeCursorImage(
        _ cursor: PaneRowStore.Cursor, row: PaneFrame.Row?, palette: TerminalPalette, modeBits: UInt8
    ) -> CGImage? {
        let width = row?.cells().first(where: { $0.column == cursor.x })?.width ?? 1
        let cellRect = CGRect(x: 0, y: 0, width: CGFloat(width) * metrics.cellWidth, height: metrics.cellHeight)
        guard let context = makeContext(size: cellRect.size) else { return nil }
        context.clear(cellRect)
        let cursorColor = TerminalPalette.cgColor(palette.cursorBg)
        let bar = max(metrics.lineThickness, 2 / metrics.scale)
        switch cursor.shape {
        case 3, 4:
            context.setFillColor(cursorColor)
            context.fill(CGRect(x: 0, y: metrics.cellHeight - bar, width: cellRect.width, height: bar))
        case 5, 6:
            context.setFillColor(cursorColor)
            context.fill(CGRect(x: 0, y: 0, width: bar, height: metrics.cellHeight))
        default:
            context.setFillColor(cursorColor)
            context.fill(cellRect)
            if let row, let cell = row.cells().first(where: { $0.column == cursor.x }) {
                let run = cell.runIndex >= 0 ? row.runs[cell.runIndex] : nil
                if !(run?.isInvisible ?? false) {
                    var shifted = cell
                    shifted.column = 0
                    drawGlyphs(
                        [shifted], font: fonts.font(bold: run?.isBold ?? false, italic: run?.isItalic ?? false),
                        color: TerminalPalette.cgColor(palette.cursorFg), scale: metrics.scale, in: context)
                }
            }
        }
        return context.makeImage()
    }

    // MARK: Drawing

    func draw(_ row: PaneFrame.Row?, columns: Int, palette: TerminalPalette, modeBits: UInt8, in context: CGContext) {
        let rowRect = CGRect(x: 0, y: 0, width: CGFloat(columns) * metrics.cellWidth, height: metrics.cellHeight)
        context.setFillColor(TerminalPalette.cgColor(palette.defaultBackground(modeBits: modeBits)))
        context.fill(rowRect)
        guard let row else { return }

        context.saveGState()
        defer { context.restoreGState() }
        var pixelScale = metrics.scale
        if row.bits & (PaneFrame.rowDoubleWidth | PaneFrame.rowDoubleHeightTop | PaneFrame.rowDoubleHeightBottom) != 0 {
            context.clip(to: rowRect)
            if row.bits & PaneFrame.rowDoubleHeightTop != 0 {
                context.scaleBy(x: 2, y: 2)
                pixelScale *= 2
            } else if row.bits & PaneFrame.rowDoubleHeightBottom != 0 {
                context.translateBy(x: 0, y: -metrics.cellHeight)
                context.scaleBy(x: 2, y: 2)
                pixelScale *= 2
            } else {
                context.scaleBy(x: 2, y: 1)
            }
        }

        let cells = row.cells()
        if row.runs.isEmpty {
            let colors = palette.resolve(nil, modeBits: modeBits)
            drawGlyphs(
                cells, font: fonts.font(bold: false, italic: false),
                color: TerminalPalette.cgColor(colors.foreground), scale: pixelScale, in: context)
            return
        }

        var styles: [ResolvedColors] = []
        var runStart: [Int] = []
        var column = 0
        for run in row.runs {
            let colors = palette.resolve(run, modeBits: modeBits)
            styles.append(colors)
            runStart.append(column)
            if !colors.backgroundIsDefault {
                context.setFillColor(TerminalPalette.cgColor(colors.background))
                context.fill(span(column, Int(run.cols)))
            }
            column += Int(run.cols)
        }

        var cellIndex = 0
        for (runIndex, run) in row.runs.enumerated() {
            let first = cellIndex
            while cellIndex < cells.count, cells[cellIndex].runIndex == runIndex { cellIndex += 1 }
            let colors = styles[runIndex]
            guard colors.textVisible else { continue }
            if colors.foreground != colors.background {
                drawGlyphs(
                    cells[first..<cellIndex], font: fonts.font(bold: run.isBold, italic: run.isItalic),
                    color: TerminalPalette.cgColor(colors.foreground), scale: pixelScale, in: context)
            }
            drawDecorations(run, span: span(runStart[runIndex], Int(run.cols)), colors: colors, in: context)
        }
    }

    private func span(_ column: Int, _ count: Int) -> CGRect {
        CGRect(
            x: CGFloat(column) * metrics.cellWidth, y: 0,
            width: CGFloat(count) * metrics.cellWidth, height: metrics.cellHeight)
    }

    private func drawDecorations(_ run: PaneFrame.Run, span: CGRect, colors: ResolvedColors, in context: CGContext) {
        let thickness = metrics.lineThickness
        let foreground = TerminalPalette.cgColor(colors.foreground)
        if run.underline != .none {
            context.setFillColor(TerminalPalette.cgColor(colors.underline))
            context.setStrokeColor(TerminalPalette.cgColor(colors.underline))
            drawUnderline(run.underline, span: span, thickness: thickness, in: context)
        }
        if run.isStrike {
            context.setFillColor(foreground)
            context.fill(CGRect(x: span.minX, y: metrics.strikeY, width: span.width, height: thickness))
        }
        if run.isOverline {
            context.setFillColor(foreground)
            context.fill(CGRect(x: span.minX, y: 0, width: span.width, height: thickness))
        }
    }

    private func drawUnderline(_ style: PaneFrame.UnderlineStyle, span: CGRect, thickness: CGFloat, in context: CGContext) {
        let height = metrics.cellHeight
        let y = metrics.underlineY
        switch style {
        case .none:
            break
        case .single:
            context.fill(CGRect(x: span.minX, y: y, width: span.width, height: thickness))
        case .double:
            let upper = min(y, height - 3 * thickness)
            context.fill(CGRect(x: span.minX, y: upper, width: span.width, height: thickness))
            context.fill(CGRect(x: span.minX, y: upper + 2 * thickness, width: span.width, height: thickness))
        case .curly:
            let amplitude = max(thickness, min(height - y - thickness, 2 * thickness)) / 2
            let center = min(y + amplitude, height - amplitude - thickness / 2)
            let period = metrics.cellWidth
            let path = CGMutablePath()
            let steps = max(Int((span.width / period) * 8), 8)
            for step in 0...steps {
                let x = span.minX + span.width * CGFloat(step) / CGFloat(steps)
                let point = CGPoint(x: x, y: center + amplitude * sin((x - span.minX) / period * 2 * .pi))
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.saveGState()
            context.clip(to: span)
            context.addPath(path)
            context.setLineWidth(thickness)
            context.strokePath()
            context.restoreGState()
        case .dotted:
            var x = span.minX
            while x < span.maxX {
                context.fill(CGRect(x: x, y: y, width: min(thickness, span.maxX - x), height: thickness))
                x += 2 * thickness
            }
        case .dashed:
            let dash = max(thickness, (metrics.cellWidth * 0.5 * metrics.scale).rounded() / metrics.scale)
            var x = span.minX
            while x < span.maxX {
                context.fill(CGRect(x: x, y: y, width: min(dash, span.maxX - x), height: thickness))
                x += dash * 2
            }
        }
    }

    private func drawGlyphs(
        _ cells: some Collection<PaneFrame.Cell>, font: CTFont, color: CGColor, scale: CGFloat, in context: CGContext
    ) {
        let cells = Array(cells)
        var segments: [(font: CTFont, text: String, cellOfUTF16: [Int])] = []
        for (index, cell) in cells.enumerated() {
            let scalars = cell.text.unicodeScalars
            if scalars.count == 1, let scalar = scalars.first {
                if scalar == " " { continue }
                if CustomGlyphs.contains(scalar), CustomGlyphs.draw(
                    scalar, in: context, cell: cellRect(cell), color: color, scale: scale,
                    underlineThickness: metrics.lineThickness * scale) {
                    continue
                }
            }
            let cellFont = fonts.font(for: cell.text, style: font)
            if let last = segments.last, CFEqual(last.font, cellFont) {
                segments[segments.count - 1].text += cell.text
                segments[segments.count - 1].cellOfUTF16.append(
                    contentsOf: repeatElement(index, count: cell.text.utf16.count))
            } else {
                segments.append((cellFont, String(cell.text), Array(repeating: index, count: cell.text.utf16.count)))
            }
        }
        context.setFillColor(color)
        for segment in segments {
            drawSegment(segment.text, font: segment.font, cellOfUTF16: segment.cellOfUTF16, cells: cells, in: context)
        }
    }

    private func drawSegment(_ text: String, font: CTFont, cellOfUTF16: [Int], cells: [PaneFrame.Cell], in context: CGContext) {
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        let glyphRuns = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        for glyphRun in glyphRuns {
            let count = CTRunGetGlyphCount(glyphRun)
            guard count > 0 else { continue }
            let attributes = CTRunGetAttributes(glyphRun) as NSDictionary
            let runFont = attributes[kCTFontAttributeName as String].map { $0 as! CTFont } ?? font
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            let all = CFRange(location: 0, length: count)
            CTRunGetGlyphs(glyphRun, all, &glyphs)
            CTRunGetPositions(glyphRun, all, &positions)
            CTRunGetAdvances(glyphRun, all, &advances)
            CTRunGetStringIndices(glyphRun, all, &indices)

            var groups: [(cell: Int, range: Range<Int>)] = []
            for glyph in 0..<count {
                let cell = cellOfUTF16[min(max(indices[glyph], 0), cellOfUTF16.count - 1)]
                if let last = groups.last, last.cell == cell {
                    groups[groups.count - 1].range = last.range.lowerBound..<(glyph + 1)
                } else {
                    groups.append((cell, glyph..<(glyph + 1)))
                }
            }

            if fonts.isPrimary(runFont) {
                var placed = positions
                for group in groups {
                    let cell = cells[group.cell]
                    let rect = cellRect(cell)
                    let origin = positions[group.range.lowerBound].x
                    let advance = group.range.reduce(0) { $0 + advances[$1].width }
                    let left = cell.width > 1 ? rect.minX + (rect.width - advance) / 2 : rect.minX
                    for glyph in group.range {
                        placed[glyph] = CGPoint(x: left + positions[glyph].x - origin, y: positions[glyph].y)
                    }
                }
                context.saveGState()
                context.translateBy(x: 0, y: metrics.baseline)
                context.scaleBy(x: 1, y: -1)
                CTFontDrawGlyphs(runFont, glyphs, placed, count, context)
                context.restoreGState()
            } else {
                for group in groups {
                    drawClamped(
                        glyphs: Array(glyphs[group.range]), positions: Array(positions[group.range]),
                        advances: Array(advances[group.range]), font: runFont, cell: cells[group.cell], in: context)
                }
            }
        }
    }

    private func drawClamped(
        glyphs: [CGGlyph], positions: [CGPoint], advances: [CGSize], font: CTFont, cell: PaneFrame.Cell,
        in context: CGContext
    ) {
        let rect = cellRect(cell)
        let origin = positions[0].x
        let relative = positions.map { CGPoint(x: $0.x - origin, y: $0.y) }
        var boxes = [CGRect](repeating: .zero, count: glyphs.count)
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &boxes, glyphs.count)
        var ink = CGRect.null
        for (box, position) in zip(boxes, relative) where !box.isEmpty {
            ink = ink.union(box.offsetBy(dx: position.x, dy: position.y))
        }
        guard !ink.isNull, ink.width > 0, ink.height > 0 else { return }
        let advance = advances.reduce(0) { $0 + $1.width }
        if CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) {
            let descent = CTFontGetDescent(font)
            ink = ink.union(CGRect(x: 0, y: -descent, width: advance, height: CTFontGetAscent(font) + descent))
        }
        let fit = min(1, rect.width / ink.width, rect.height / ink.height)
        var left = rect.minX + (rect.width - advance * fit) / 2
        if left + ink.minX * fit < rect.minX || left + ink.maxX * fit > rect.maxX {
            left = rect.midX - ink.midX * fit
        }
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

    private func cellRect(_ cell: PaneFrame.Cell) -> CGRect {
        CGRect(
            x: CGFloat(cell.column) * metrics.cellWidth, y: 0,
            width: CGFloat(cell.width) * metrics.cellWidth, height: metrics.cellHeight)
    }
}
