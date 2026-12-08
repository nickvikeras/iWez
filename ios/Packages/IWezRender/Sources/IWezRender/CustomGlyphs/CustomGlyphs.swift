// Ported from wezterm-gui/src/customglyph.rs at b09b56c29 (WezTerm, https://github.com/wezterm/wezterm).
// Copyright (c) 2018-Present Wez Furlong. MIT License; the full notice is in CustomGlyphModel.swift.

import CoreGraphics

/// Box drawing, block elements, braille, Powerline and legacy computing glyphs drawn from
/// geometry instead of the font, so they join seamlessly across cells (DESIGN §6.1, §6.5).
public enum CustomGlyphs {
    /// Whether `scalar` is drawn by ``draw(_:in:cell:color:scale:underlineThickness:)`` rather than
    /// by the font.
    public static func contains(_ scalar: Unicode.Scalar) -> Bool {
        BlockKey.table[scalar.value] != nil
    }

    /// Draws the glyph filling `cell` (device-pixel-aligned by the caller) in `color`;
    /// returns false if not a custom glyph.
    ///
    /// `context` must be flipped (y grows downward, `cell.minY` is the top of the cell);
    /// `scale` is device pixels per user-space unit; `underlineThickness` is the font's underline
    /// thickness in device pixels (for example `CTFontGetUnderlineThickness(font) * scale`). Light
    /// lines are that thick, rounded to whole pixels and at least 1 pixel; heavy lines are three
    /// times that.
    public static func draw(
        _ scalar: Unicode.Scalar,
        in context: CGContext,
        cell: CGRect,
        color: CGColor,
        scale: CGFloat,
        underlineThickness: CGFloat
    ) -> Bool {
        guard let key = BlockKey.table[scalar.value] else { return false }
        let width = Int((cell.width * scale).rounded())
        let height = Int((cell.height * scale).rounded())
        guard width > 0, height > 0 else { return true }

        context.saveGState()
        defer { context.restoreGState() }
        // Work in whole device pixels, as WezTerm's glyph sprites do.
        context.translateBy(x: cell.minX, y: cell.minY)
        context.scaleBy(x: cell.width / CGFloat(width), y: cell.height / CGFloat(height))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.clip(to: bounds)
        context.setFillColor(color)
        context.setStrokeColor(color)

        let painter = GlyphPainter(
            context: context,
            width: width,
            height: height,
            underlineHeight: max(1, underlineThickness.rounded())
        )
        if key.erasesCoverage {
            // Erasing (clear blend mode) must only remove this glyph's own coverage,
            // never what is already drawn in the cell.
            context.beginTransparencyLayer(in: bounds, auxiliaryInfo: nil)
            painter.draw(key)
            context.endTransparencyLayer()
        } else {
            painter.draw(key)
        }
        return true
    }
}

extension BlockKey {
    /// Whether drawing punches holes into the glyph's own coverage.
    var erasesCoverage: Bool {
        switch self {
        case .spinner: true
        case .branches(let pattern): pattern.contains(.circleOutline)
        default: false
        }
    }
}

/// Draws one glyph in a pixel coordinate space: (0, 0) is the top-left of the cell and
/// (width, height) its bottom-right, with the context's fill and stroke colours set.
private struct GlyphPainter {
    let context: CGContext
    let width: Int
    let height: Int
    let underlineHeight: CGFloat

    func draw(_ key: BlockKey) {
        switch key {
        case .blocks(let blocks):
            drawBlocks(blocks)
        case .triangles(let triangles, let alpha):
            drawTriangles(triangles, alpha: alpha)
        case .cellDiagonals(let diagonals):
            drawCellDiagonals(diagonals)
        case .sextant(let pattern):
            drawGrid(pattern, rows: 3)
        case .octant(let pattern):
            drawGrid(pattern, rows: 4)
        case .braille(let pattern):
            drawBraille(pattern)
        case .progress(let chunks):
            drawProgress(chunks)
        case .branches(let pattern):
            drawBranches(pattern)
        case .spinner(let segment):
            drawSpinner(segment)
        case .poly(let polys):
            for poly in polys {
                draw(poly)
            }
        }
    }

    // MARK: Polys

    private func draw(_ poly: Poly, blendMode: CGBlendMode = .normal) {
        let squareSize = min(width, height)
        func x(_ coord: BlockCoord) -> CGFloat {
            coord.toPixel(max: width, underlineHeight: underlineHeight, maxSquare: squareSize)
        }
        func y(_ coord: BlockCoord) -> CGFloat {
            coord.toPixel(max: height, underlineHeight: underlineHeight, maxSquare: squareSize)
        }
        let path = CGMutablePath()
        for command in poly.path {
            switch command {
            case .moveTo(let px, let py):
                path.move(to: CGPoint(x: x(px), y: y(py)))
            case .lineTo(let px, let py):
                path.addLine(to: CGPoint(x: x(px), y: y(py)))
            case .quadTo(let control, let to):
                path.addQuadCurve(
                    to: CGPoint(x: x(to.0), y: y(to.1)),
                    control: CGPoint(x: x(control.0), y: y(control.1))
                )
            case .circle(let center, let radius):
                let r = radius.toPixel(max: squareSize, underlineHeight: underlineHeight, maxSquare: squareSize)
                path.addEllipse(in: CGRect(x: x(center.0) - r, y: y(center.1) - r, width: 2 * r, height: 2 * r))
            case .close:
                path.closeSubpath()
            }
        }

        context.saveGState()
        defer { context.restoreGState() }
        context.setShouldAntialias(true)
        context.setAlpha(poly.intensity.scale)
        context.setBlendMode(blendMode)
        context.addPath(path)
        let lineWidth: CGFloat
        switch poly.style {
        case .fill:
            context.fillPath(using: .winding)
            return
        case .outline:
            lineWidth = underlineHeight
        case .outlineHeavy:
            // A little over three light lines, so a heavy line fully covers them.
            lineWidth = underlineHeight * 3.01
        case .outlineThin:
            lineWidth = 1.2
        case .outlineAlpha:
            lineWidth = 0.25
        }
        context.setLineWidth(lineWidth)
        context.setLineCap(.butt)
        context.setLineJoin(.miter)
        context.setMiterLimit(4)
        context.strokePath()
    }

    private func draw(_ path: [PolyCommand], style: PolyStyle, alpha: BlockAlpha = .full, blendMode: CGBlendMode = .normal) {
        draw(Poly(path: path, intensity: alpha, style: style), blendMode: blendMode)
    }

    // MARK: Rectangles

    /// Fills whole pixels whose centres fall inside the rectangle, like WezTerm's
    /// non-antialiased `fill_rect`.
    private func fillRect(x: Range<CGFloat>, y: Range<CGFloat>, alpha: BlockAlpha) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setShouldAntialias(false)
        context.setAlpha(alpha.scale)
        context.fill(CGRect(x: x.lowerBound, y: y.lowerBound, width: x.upperBound - x.lowerBound, height: y.upperBound - y.lowerBound))
    }

    private func drawBlocks(_ blocks: [Block]) {
        let width = CGFloat(self.width)
        let height = CGFloat(self.height)
        let xHalf = width / 2
        let yHalf = height / 2
        let xEighth = width / 8
        let yEighth = height / 8
        for block in blocks {
            switch block {
            case .custom(let x0, let x1, let y0, let y1, let alpha):
                fillRect(
                    x: CGFloat(x0) * xEighth..<CGFloat(x1) * xEighth,
                    y: CGFloat(y0) * yEighth..<CGFloat(y1) * yEighth,
                    alpha: alpha
                )
            case .upperBlock(let num):
                fillRect(x: 0..<width, y: 0..<CGFloat(num) * yEighth, alpha: .full)
            case .lowerBlock(let num):
                fillRect(x: 0..<width, y: CGFloat(8 - num) * yEighth..<height, alpha: .full)
            case .leftBlock(let num):
                fillRect(x: 0..<CGFloat(num) * xEighth, y: 0..<height, alpha: .full)
            case .rightBlock(let num):
                fillRect(x: CGFloat(8 - num) * xEighth..<width, y: 0..<height, alpha: .full)
            case .verticalBlock(let x0, let x1):
                fillRect(x: CGFloat(x0) * xEighth..<CGFloat(x1) * xEighth, y: 0..<height, alpha: .full)
            case .horizontalBlock(let y0, let y1):
                fillRect(x: 0..<width, y: CGFloat(y0) * yEighth..<CGFloat(y1) * yEighth, alpha: .full)
            case .quadrantUL:
                fillRect(x: 0..<xHalf, y: 0..<yHalf, alpha: .full)
            case .quadrantUR:
                fillRect(x: xHalf..<width, y: 0..<yHalf, alpha: .full)
            case .quadrantLL:
                fillRect(x: 0..<xHalf, y: yHalf..<height, alpha: .full)
            case .quadrantLR:
                fillRect(x: xHalf..<width, y: yHalf..<height, alpha: .full)
            }
        }
    }

    /// Sextants (2×3) and octants (2×4): bit `2 * row + column` fills that cell of the grid.
    private func drawGrid(_ pattern: UInt8, rows: Int) {
        let xHalf = CGFloat(width) / 2
        let rowHeight = CGFloat(height) / CGFloat(rows)
        for row in 0..<rows {
            for column in 0..<2 where pattern & (1 << (2 * row + column)) != 0 {
                fillRect(
                    x: CGFloat(column) * xHalf..<CGFloat(column + 1) * xHalf,
                    y: CGFloat(row) * rowHeight..<CGFloat(row + 1) * rowHeight,
                    alpha: .full
                )
            }
        }
    }

    // MARK: Triangles and diagonals

    private func drawTriangles(_ triangles: Triangle, alpha: BlockAlpha) {
        let start = PolyCommand.moveTo(.frac(1, 2), .frac(1, 2))
        let p0 = PolyCommand.lineTo(.zero, .zero)
        let p1 = PolyCommand.lineTo(.one, .zero)
        let p2 = PolyCommand.lineTo(.zero, .one)
        let p3 = PolyCommand.lineTo(.one, .one)

        if triangles.contains(.upper) {
            draw([start, p0, p1, .close], style: .fill, alpha: alpha)
        }
        if triangles.contains(.lower) {
            draw([start, p2, p3, .close], style: .fill, alpha: alpha)
        }
        if triangles.contains(.left) {
            draw([start, p0, p2, .close], style: .fill, alpha: alpha)
        }
        if triangles.contains(.right) {
            draw([start, p1, p3, .close], style: .fill, alpha: alpha)
        }

        // Close the antialiased seams between neighbouring triangles.
        let seam: PolyStyle = alpha == .full ? .outline : .outlineAlpha
        if triangles.contains([.upper, .left]) {
            draw([start, p0], style: seam, alpha: alpha)
        }
        if triangles.contains([.upper, .right]) {
            draw([start, p1], style: seam, alpha: alpha)
        }
        if triangles.contains([.lower, .left]) {
            draw([start, p2], style: seam, alpha: alpha)
        }
        if triangles.contains([.lower, .right]) {
            draw([start, p3], style: seam, alpha: alpha)
        }
    }

    private func drawCellDiagonals(_ diagonals: CellDiagonal) {
        let up = PolyCommand.moveTo(.frac(1, 2), .zero)
        let down = PolyCommand.moveTo(.frac(1, 2), .one)
        let left = PolyCommand.lineTo(.zero, .frac(1, 2))
        let right = PolyCommand.lineTo(.one, .frac(1, 2))
        if diagonals.contains(.upperLeft) {
            draw([up, left], style: .outline)
        }
        if diagonals.contains(.upperRight) {
            draw([up, right], style: .outline)
        }
        if diagonals.contains(.lowerLeft) {
            draw([down, left], style: .outline)
        }
        if diagonals.contains(.lowerRight) {
            draw([down, right], style: .outline)
        }
    }

    // MARK: Braille

    /// Dots are squares on a 2×4 grid; bit `n` (0-indexed) is dot `n + 1`:
    /// ```
    /// 1 4
    /// 2 5
    /// 3 6
    /// 7 8
    /// ```
    private func drawBraille(_ pattern: UInt8) {
        let dotAreaWidth = CGFloat(width) / 2
        let dotAreaHeight = CGFloat(height) / 4
        let squareLength = dotAreaWidth / 2
        let offsetX = dotAreaWidth / 2 - squareLength / 2
        let offsetY = dotAreaHeight / 2 - squareLength / 2
        context.saveGState()
        defer { context.restoreGState() }
        context.setShouldAntialias(true)
        for bit in 0..<8 where pattern & (1 << bit) != 0 {
            let column = bit < 6 ? bit / 3 : bit - 6
            let row = bit < 6 ? bit % 3 : 3
            context.fill(CGRect(
                x: CGFloat(column) * dotAreaWidth + offsetX,
                y: CGFloat(row) * dotAreaHeight + offsetY,
                width: squareLength,
                height: squareLength
            ))
        }
    }

    // MARK: Progress bars

    private func drawProgress(_ chunks: ProgressChunk) {
        let top = BlockCoord.frac(1, 6)
        let bottom = BlockCoord.frac(6 - 1, 6)
        let innerTop = BlockCoord.fracWithOffset(1, 6, .mul(6))
        let innerBottom = BlockCoord.fracWithOffset(6 - 1, 6, .mul(-6))

        if chunks.contains(.left) {
            draw(
                [
                    .moveTo(.one, top),
                    .lineTo(.frac(1, 6), top),
                    .lineTo(.frac(1, 6), bottom),
                    .lineTo(.one, bottom),
                ],
                style: .outlineHeavy
            )
            if chunks.contains(.full) {
                let innerLeft = BlockCoord.fracWithOffset(1, 6, .mul(6))
                draw(
                    [
                        .moveTo(.one, innerTop),
                        .lineTo(innerLeft, innerTop),
                        .lineTo(innerLeft, innerBottom),
                        .lineTo(.one, innerBottom),
                        .close,
                    ],
                    style: .fill
                )
            }
        }
        if chunks.contains(.right) {
            draw(
                [
                    .moveTo(.zero, top),
                    .lineTo(.frac(6 - 1, 6), top),
                    .lineTo(.frac(6 - 1, 6), bottom),
                    .lineTo(.zero, bottom),
                ],
                style: .outlineHeavy
            )
            if chunks.contains(.full) {
                let innerRight = BlockCoord.fracWithOffset(6 - 1, 6, .mul(-6))
                draw(
                    [
                        .moveTo(.zero, innerTop),
                        .lineTo(innerRight, innerTop),
                        .lineTo(innerRight, innerBottom),
                        .lineTo(.zero, innerBottom),
                        .close,
                    ],
                    style: .fill
                )
            }
        }
        if chunks.contains(.middle) {
            draw(
                [
                    .moveTo(.zero, top),
                    .lineTo(.one, top),
                    .moveTo(.zero, bottom),
                    .lineTo(.one, bottom),
                ],
                style: .outlineHeavy
            )
            if chunks.contains(.full) {
                draw(
                    [
                        .moveTo(.zero, innerTop),
                        .lineTo(.one, innerTop),
                        .lineTo(.one, innerBottom),
                        .lineTo(.zero, innerBottom),
                        .close,
                    ],
                    style: .fill
                )
            }
        }
    }

    // MARK: Graph branches

    private func drawBranches(_ pattern: Branch) {
        let middle = BlockCoord.frac(1, 2)
        if pattern.contains(.vertical) {
            draw([.moveTo(middle, .zero), .lineTo(middle, .one)], style: .outlineHeavy)
        }
        if pattern.contains(.horizontal) {
            draw([.moveTo(.zero, middle), .lineTo(.one, middle)], style: .outlineHeavy)
        }
        if pattern.contains(.rightToDown) {
            draw(
                [
                    .moveTo(middle, .one),
                    .lineTo(middle, .frac(7, 8)),
                    .quadTo(control: (middle, middle), to: (.frac(7, 8), middle)),
                    .lineTo(.one, middle),
                ],
                style: .outlineHeavy
            )
        }
        if pattern.contains(.leftToDown) {
            draw(
                [
                    .moveTo(middle, .one),
                    .lineTo(middle, .frac(7, 8)),
                    .quadTo(control: (middle, middle), to: (.frac(1, 8), middle)),
                    .lineTo(.zero, middle),
                ],
                style: .outlineHeavy
            )
        }
        if pattern.contains(.rightToUp) {
            draw(
                [
                    .moveTo(middle, .zero),
                    .lineTo(middle, .frac(1, 8)),
                    .quadTo(control: (middle, middle), to: (.frac(7, 8), middle)),
                    .lineTo(.one, middle),
                ],
                style: .outlineHeavy
            )
        }
        if pattern.contains(.leftToUp) {
            draw(
                [
                    .moveTo(middle, .zero),
                    .lineTo(middle, .frac(1, 8)),
                    .quadTo(control: (middle, middle), to: (.frac(1, 8), middle)),
                    .lineTo(.zero, middle),
                ],
                style: .outlineHeavy
            )
        }
        if pattern.contains(.left) {
            draw([.moveTo(.zero, middle), .lineTo(middle, middle)], style: .outlineHeavy)
        }
        if pattern.contains(.right) {
            draw([.moveTo(.one, middle), .lineTo(middle, middle)], style: .outlineHeavy)
        }
        if pattern.contains(.up) {
            draw([.moveTo(middle, .zero), .lineTo(middle, middle)], style: .outlineHeavy)
        }
        if pattern.contains(.down) {
            draw([.moveTo(middle, .one), .lineTo(middle, middle)], style: .outlineHeavy)
        }
        if pattern.contains(.circleFilled) {
            draw([.circle(center: (middle, middle), radius: .frac(2, 5))], style: .fill)
        }
        if pattern.contains(.circleOutline) {
            draw([.circle(center: (middle, middle), radius: .frac(2, 5))], style: .fill)
            draw([.circle(center: (middle, middle), radius: .frac(3, 10))], style: .fill, blendMode: .clear)
        }
    }

    // MARK: Spinner

    /// A ring with the part not yet covered by frame `segment` (0–5) erased.
    private func drawSpinner(_ segment: UInt8) {
        let erased: [PolyCommand]
        switch segment {
        case 0:
            erased = [
                .moveTo(.frac(1, 2), .frac(1, 2)),
                .lineTo(.squareOne, .squareZero),
                .lineTo(.one, .one),
                .lineTo(.zero, .one),
                .lineTo(.squareZero, .squareZero),
                .close,
            ]
        case 1:
            erased = [
                .moveTo(.squareFrac(1, 2), .squareFrac(1, 2)),
                .lineTo(.squareFrac(1, 2), .zero),
                .lineTo(.zero, .zero),
                .lineTo(.zero, .one),
                .lineTo(.squareOne, .one),
                .lineTo(.squareOne, .squareOne),
                .close,
            ]
        case 2:
            erased = [
                .moveTo(.squareFrac(1, 2), .squareFrac(1, 2)),
                .lineTo(.squareOne, .squareZero),
                .lineTo(.one, .zero),
                .lineTo(.zero, .zero),
                .lineTo(.zero, .one),
                .lineTo(.squareFrac(1, 3), .squareOne),
            ]
        case 3:
            erased = [
                .moveTo(.zero, .squareFrac(1, 2)),
                .lineTo(.zero, .zero),
                .lineTo(.one, .zero),
                .lineTo(.one, .squareFrac(1, 2)),
            ]
        case 4:
            erased = [
                .moveTo(.squareFrac(1, 2), .squareFrac(1, 2)),
                .lineTo(.squareZero, .squareZero),
                .lineTo(.zero, .zero),
                .lineTo(.one, .zero),
                .lineTo(.one, .one),
                .lineTo(.squareFrac(2, 3), .squareOne),
            ]
        case 5:
            erased = [
                .moveTo(.squareFrac(1, 2), .squareFrac(1, 2)),
                .lineTo(.squareFrac(1, 2), .zero),
                .lineTo(.one, .zero),
                .lineTo(.one, .one),
                .lineTo(.zero, .one),
                .lineTo(.squareZero, .squareOne),
                .close,
            ]
        default:
            return
        }
        let middle = BlockCoord.frac(1, 2)
        draw([.circle(center: (middle, middle), radius: .frac(1, 2))], style: .fill)
        draw([.circle(center: (middle, middle), radius: .fracWithOffset(1, 2, .mul(-3)))], style: .fill, blendMode: .clear)
        draw(erased, style: .fill, blendMode: .clear)
    }
}
