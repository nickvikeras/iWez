import CoreGraphics
import IWezRender
import XCTest

final class CustomGlyphsTests: XCTestCase {
    /// Every scalar that wezterm-gui/src/customglyph.rs (b09b56c29) draws itself.
    private static let wezTermScalars: [ClosedRange<UInt32>] = [
        0x2500...0x259F, // box drawing, block elements
        0x2800...0x28FF, // braille
        0xE0B0...0xE0BF, // powerline, powerline extra
        0xEE00...0xEE0B, // progress chunks, spinner
        0xF5D0...0xF60D, // graph branches
        0x1CD00...0x1CDE5, // octants
        0x1CEA0...0x1CEA0, 0x1CEA3...0x1CEA3, 0x1CEA8...0x1CEA8, 0x1CEAB...0x1CEAB, // octant quarter blocks
        0x1FB00...0x1FBAF, // sextants, legacy computing
        0x1FBE6...0x1FBE7, // middle quarter blocks
    ]

    private static let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    private static let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    func testCoverageMatchesWezTerm() {
        var count = 0
        for value in UInt32(0)...0x10FFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let expected = Self.wezTermScalars.contains { $0.contains(value) }
            if CustomGlyphs.contains(scalar) != expected {
                XCTFail(String(format: "U+%04X: contains() is %@", value, expected ? "false" : "true"))
            }
            if expected { count += 1 }
        }
        XCTAssertEqual(count, 918)
    }

    func testEveryCustomGlyphDrawsInsideItsCell() {
        for range in Self.wezTermScalars {
            for value in range {
                let scalar = Unicode.Scalar(value)!
                // Three cells side by side; the glyph goes in the middle one.
                let canvas = Canvas(width: 48, height: 32)
                let cell = CGRect(x: 16, y: 0, width: 16, height: 32)
                XCTAssertTrue(
                    CustomGlyphs.draw(scalar, in: canvas.context, cell: cell, color: Self.black, scale: 1, underlineThickness: 1),
                    String(format: "U+%04X", value)
                )
                let inkInside = (16..<32).contains { x in (0..<32).contains { y in canvas.alpha(x, y) > 0 } }
                let inkOutside = (0..<16).contains { x in (0..<32).contains { y in canvas.alpha(x, y) > 0 || canvas.alpha(x + 32, y) > 0 } }
                // U+2800 is the blank braille pattern.
                XCTAssertEqual(inkInside, value != 0x2800, String(format: "U+%04X ink inside the cell", value))
                XCTAssertFalse(inkOutside, String(format: "U+%04X ink outside the cell", value))
            }
        }
    }

    func testOtherScalarsAreNotDrawn() {
        let scalars: [UInt32] = [0x41, 0x20, 0x24FF, 0x25A0, 0x27FF, 0x2900, 0xE0AF, 0xE0C0, 0xEE0C, 0xF5CF, 0xF60E, 0x1CEA1, 0x1FBB0, 0x1FBE5, 0x1FBE8]
        for value in scalars {
            let scalar = Unicode.Scalar(value)!
            let canvas = Canvas(width: 10, height: 20)
            XCTAssertFalse(CustomGlyphs.contains(scalar))
            XCTAssertFalse(CustomGlyphs.draw(
                scalar, in: canvas.context, cell: canvas.bounds, color: Self.black, scale: 1, underlineThickness: 1))
            XCTAssertFalse(canvas.hasInk, String(format: "U+%04X", value))
        }
    }

    func testLightHorizontalLineIsCentredAndOnePixelThick() {
        let canvas = Canvas(width: 10, height: 20)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{2500}", in: canvas.context, cell: canvas.bounds, color: Self.black, scale: 1, underlineThickness: 1))
        for x in 0..<10 {
            XCTAssertEqual(canvas.alpha(x, 9), 255, "x=\(x)")
            XCTAssertEqual(canvas.alpha(x, 8), 0, "x=\(x)")
            XCTAssertEqual(canvas.alpha(x, 10), 0, "x=\(x)")
        }
    }

    func testUnderlineThicknessIsRoundedToWholePixels() {
        let canvas = Canvas(width: 10, height: 20)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{2500}", in: canvas.context, cell: canvas.bounds, color: Self.black, scale: 1, underlineThickness: 2.6
        ))
        // A 3-pixel line centred on y = 9.5.
        for x in 0..<10 {
            XCTAssertEqual((0..<20).map { canvas.alpha(x, $0) }, [0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        }
    }

    func testHeavyVerticalLineIsThreeTimesTheLightLine() {
        let canvas = Canvas(width: 20, height: 20)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{2503}", in: canvas.context, cell: canvas.bounds, color: Self.black, scale: 1, underlineThickness: 1
        ))
        // 3.01 pixels centred on x = 9.5: columns 8...10 full, 7 and 11 barely touched.
        for y in 0..<20 {
            for x in 8...10 {
                XCTAssertEqual(canvas.alpha(x, y), 255)
            }
            XCTAssertLessThan(canvas.alpha(7, y), 8)
            XCTAssertLessThan(canvas.alpha(11, y), 8)
            XCTAssertEqual(canvas.alpha(6, y), 0)
            XCTAssertEqual(canvas.alpha(12, y), 0)
        }
    }

    func testFullBlockFillsExactlyTheCellAtRetinaScale() {
        // 20×20 points at 2 pixels per point; the cell covers points 5..<15.
        let canvas = Canvas(width: 40, height: 40, scale: 2)
        let cell = CGRect(x: 5, y: 0, width: 10, height: 20)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{2588}", in: canvas.context, cell: cell, color: Self.black, scale: 2, underlineThickness: 2))
        for y in 0..<40 {
            for x in 0..<40 {
                XCTAssertEqual(canvas.alpha(x, y), (10..<30).contains(x) ? 255 : 0, "x=\(x) y=\(y)")
            }
        }
    }

    func testUpperHalfBlockIsTheTopHalf() {
        let canvas = Canvas(width: 10, height: 20)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{2580}", in: canvas.context, cell: canvas.bounds, color: Self.black, scale: 1, underlineThickness: 1))
        for y in 0..<20 {
            for x in 0..<10 {
                XCTAssertEqual(canvas.alpha(x, y), y < 10 ? 255 : 0, "x=\(x) y=\(y)")
            }
        }
    }

    func testShadesAreAlphaFills() {
        for (scalar, expected) in [("\u{2591}", 0.25), ("\u{2592}", 0.5), ("\u{2593}", 0.75)] as [(Unicode.Scalar, Double)] {
            let canvas = Canvas(width: 10, height: 20)
            XCTAssertTrue(CustomGlyphs.draw(
                scalar, in: canvas.context, cell: canvas.bounds, color: Self.black, scale: 1, underlineThickness: 1))
            for y in 0..<20 {
                for x in 0..<10 {
                    XCTAssertEqual(Double(canvas.alpha(x, y)), expected * 255, accuracy: 1, "\(scalar) x=\(x) y=\(y)")
                }
            }
        }
    }

    func testBrailleDots() {
        // U+2849: dots 1, 4 and 7. On a 20×40 cell each dot is a 5-pixel square centred
        // in a 10×10 area.
        let canvas = Canvas(width: 20, height: 40)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{2849}", in: canvas.context, cell: canvas.bounds, color: Self.black, scale: 1, underlineThickness: 2))
        let dots: [(column: Int, row: Int, inked: Bool)] = [
            (0, 0, true), (1, 0, true), (0, 1, false), (1, 1, false),
            (0, 2, false), (1, 2, false), (0, 3, true), (1, 3, false),
        ]
        for dot in dots {
            XCTAssertEqual(canvas.alpha(dot.column * 10 + 4, dot.row * 10 + 4), dot.inked ? 255 : 0, "\(dot)")
            XCTAssertEqual(canvas.alpha(dot.column * 10 + 5, dot.row * 10 + 5), dot.inked ? 255 : 0, "\(dot)")
        }
        // Gaps between dots stay empty.
        XCTAssertEqual(canvas.alpha(9, 4), 0)
        XCTAssertEqual(canvas.alpha(4, 9), 0)
    }

    func testPowerlineTriangles() {
        let right = Canvas(width: 20, height: 40)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{E0B0}", in: right.context, cell: right.bounds, color: Self.black, scale: 1, underlineThickness: 2))
        XCTAssertEqual(right.alpha(1, 5), 255)
        XCTAssertEqual(right.alpha(1, 34), 255)
        XCTAssertEqual(right.alpha(10, 19), 255)
        XCTAssertEqual(right.alpha(18, 2), 0)
        XCTAssertEqual(right.alpha(18, 37), 0)

        let left = Canvas(width: 20, height: 40)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{E0B2}", in: left.context, cell: left.bounds, color: Self.black, scale: 1, underlineThickness: 2))
        XCTAssertEqual(left.alpha(18, 5), 255)
        XCTAssertEqual(left.alpha(9, 19), 255)
        XCTAssertEqual(left.alpha(1, 2), 0)
        XCTAssertEqual(left.alpha(1, 37), 0)
    }

    func testSextantsAndOctantsFillTheirGridCells() {
        // U+1FB00 BLOCK SEXTANT-1: the top-left of a 2×3 grid.
        let sextant = Canvas(width: 10, height: 30)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{1FB00}", in: sextant.context, cell: sextant.bounds, color: Self.black, scale: 1, underlineThickness: 1))
        XCTAssertEqual(sextant.alpha(2, 2), 255)
        XCTAssertEqual(sextant.alpha(4, 9), 255)
        XCTAssertEqual(sextant.alpha(5, 2), 0)
        XCTAssertEqual(sextant.alpha(2, 10), 0)

        // U+1CD00 BLOCK OCTANT-3: the left cell of the second row of a 2×4 grid.
        let octant = Canvas(width: 10, height: 40)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{1CD00}", in: octant.context, cell: octant.bounds, color: Self.black, scale: 1, underlineThickness: 2))
        XCTAssertEqual(octant.alpha(2, 15), 255)
        XCTAssertEqual(octant.alpha(2, 5), 0)
        XCTAssertEqual(octant.alpha(7, 15), 0)
        XCTAssertEqual(octant.alpha(2, 25), 0)

        // U+1FB01 BLOCK SEXTANT-2: the right cell of the top row.
        let rightSextant = render("\u{1FB01}", width: 10, height: 30)
        XCTAssertEqual(rightSextant.alpha(5, 0), 255)
        XCTAssertEqual(rightSextant.alpha(9, 9), 255)
        XCTAssertEqual(rightSextant.alpha(4, 4), 0)
        XCTAssertEqual(rightSextant.alpha(7, 10), 0)

        // U+1CD03 BLOCK OCTANT-4: the right cell of the second row.
        let rightOctant = render("\u{1CD03}", width: 10, height: 40)
        XCTAssertEqual(rightOctant.alpha(5, 10), 255)
        XCTAssertEqual(rightOctant.alpha(9, 19), 255)
        XCTAssertEqual(rightOctant.alpha(4, 15), 0)
        XCTAssertEqual(rightOctant.alpha(7, 9), 0)
        XCTAssertEqual(rightOctant.alpha(7, 20), 0)
    }

    func testOutlineCircleErasesOnlyItsOwnInk() {
        let canvas = Canvas(width: 20, height: 40)
        canvas.fill(Self.white)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{F5EF}", in: canvas.context, cell: canvas.bounds, color: Self.black, scale: 1, underlineThickness: 2))
        // Centre (9.5, 19.5); the ring lies between radius 5.5 and 7.5.
        XCTAssertEqual(canvas.pixel(9, 19), [255, 255, 255, 255], "hole keeps the background")
        XCTAssertLessThanOrEqual(canvas.pixel(9, 13)[0], 2, "ring is inked")
        XCTAssertEqual(canvas.alpha(9, 13), 255, "ring is inked")
        XCTAssertEqual(canvas.pixel(1, 1), [255, 255, 255, 255], "outside keeps the background")
    }

    func testSpinnerErasesOnlyItsOwnInk() {
        let canvas = Canvas(width: 20, height: 40)
        canvas.fill(Self.white)
        XCTAssertTrue(CustomGlyphs.draw(
            "\u{EE06}", in: canvas.context, cell: canvas.bounds, color: Self.black, scale: 1, underlineThickness: 2))
        XCTAssertEqual(canvas.pixel(10, 20), [255, 255, 255, 255])
        XCTAssertEqual(canvas.pixel(1, 38), [255, 255, 255, 255])
        XCTAssertTrue((0..<40).contains { canvas.pixel(10, $0) == [0, 0, 0, 255] }, "part of the ring is inked")
    }

    func testSpinnerFrameKeepsOnlyItsArc() {
        // U+EE07, frame 1 on a 20×40 cell with 1-pixel lines: a ring around (9.5, 19.5)
        // between radius 6.5 and 9.5, erased left of x = 9.5 and below the diagonal from
        // the centre to (20, 30), so the arc runs from 12 o'clock clockwise to 4:30.
        let canvas = render("\u{EE07}", width: 20, height: 40)
        XCTAssertEqual(canvas.alpha(12, 11), 255, "arc near 12 o'clock")
        XCTAssertEqual(canvas.alpha(15, 13), 255, "arc at 1:30")
        XCTAssertEqual(canvas.alpha(17, 19), 255, "arc at 3 o'clock")
        XCTAssertEqual(canvas.alpha(9, 19), 0, "centre")
        XCTAssertEqual(canvas.alpha(1, 19), 0, "left of the ring is erased")
        XCTAssertEqual(canvas.alpha(12, 27), 0, "bottom of the ring is erased")
        XCTAssertEqual(canvas.alpha(5, 13), 0, "upper left of the ring is erased")
    }

    func testProgressChunks() {
        // On a 20×40 cell with 1-pixel lines the outline is 3.01 pixels wide: its horizontal
        // edges cover rows 6–7 and 33–34 (centred on y = 6.67 and 33.33). A full chunk also
        // fills rows 13–26 (y 12.67..<27.33) inside the outline.
        let emptyLeft = render("\u{EE00}", width: 20, height: 40)
        let fullLeft = render("\u{EE03}", width: 20, height: 40)
        for canvas in [emptyLeft, fullLeft] {
            // The left edge is centred on x = 3.33 (columns 2–3); the chunk is open to the right.
            XCTAssertEqual(canvas.alpha(2, 20), 255)
            XCTAssertEqual(canvas.alpha(3, 20), 255)
            XCTAssertEqual(canvas.alpha(0, 20), 0)
            XCTAssertEqual(canvas.alpha(19, 6), 255)
            XCTAssertEqual(canvas.alpha(19, 7), 255)
            XCTAssertEqual(canvas.alpha(19, 33), 255)
            XCTAssertEqual(canvas.alpha(19, 2), 0)
            XCTAssertEqual(canvas.alpha(15, 10), 0)
        }
        XCTAssertEqual(emptyLeft.alpha(15, 20), 0)
        XCTAssertEqual(fullLeft.alpha(15, 20), 255)
        XCTAssertEqual(fullLeft.alpha(19, 13), 255)
        XCTAssertEqual(fullLeft.alpha(6, 20), 0, "gap between the edge and the fill")

        let fullMiddle = render("\u{EE04}", width: 20, height: 40)
        XCTAssertEqual(fullMiddle.alpha(0, 6), 255)
        XCTAssertEqual(fullMiddle.alpha(0, 20), 255)
        XCTAssertEqual(fullMiddle.alpha(19, 20), 255)
        XCTAssertEqual(fullMiddle.alpha(0, 10), 0)

        // The right edge is centred on x = 16.67 (columns 16–17); the fill ends at x = 10.67.
        let fullRight = render("\u{EE05}", width: 20, height: 40)
        XCTAssertEqual(fullRight.alpha(16, 20), 255)
        XCTAssertEqual(fullRight.alpha(17, 20), 255)
        XCTAssertEqual(fullRight.alpha(19, 20), 0)
        XCTAssertEqual(fullRight.alpha(0, 20), 255)
        XCTAssertEqual(fullRight.alpha(12, 20), 0)
    }

    func testTrianglesMeetAtTheCentre() {
        // U+1FB6D UPPER TRIANGULAR ONE QUARTER BLOCK: (0, 0), (20, 0) and the centre.
        let upper = render("\u{1FB6D}", width: 20, height: 40)
        XCTAssertEqual(upper.alpha(9, 5), 255)
        XCTAssertEqual(upper.alpha(9, 30), 0)
        XCTAssertEqual(upper.alpha(1, 19), 0)
        XCTAssertEqual(upper.alpha(18, 19), 0)

        // U+1FB9C: the upper and left triangles at medium shade.
        let shaded = render("\u{1FB9C}", width: 20, height: 40)
        XCTAssertEqual(Double(shaded.alpha(10, 3)), 127.5, accuracy: 1)
        XCTAssertEqual(Double(shaded.alpha(2, 19)), 127.5, accuracy: 1)
        XCTAssertEqual(shaded.alpha(17, 30), 0)
        XCTAssertEqual(shaded.alpha(10, 36), 0)
    }

    func testCellDiagonalJoinsEdgeMidpoints() {
        // U+1FBA0: a 1-pixel line from the top centre (9.5, 0) to the left middle (0, 19.5).
        let canvas = render("\u{1FBA0}", width: 20, height: 40)
        XCTAssertGreaterThan(canvas.alpha(4, 9), 128)
        XCTAssertEqual(canvas.alpha(8, 17), 0)
        XCTAssertEqual(canvas.alpha(15, 30), 0)
        XCTAssertEqual(canvas.alpha(1, 1), 0)
    }

    func testDoubleLinesAreOffsetByTheLineThickness() {
        // U+2550: lines one line-thickness above and below the middle (y = 18.5 and 20.5).
        let canvas = render("\u{2550}", width: 10, height: 40)
        for x in 0..<10 {
            XCTAssertEqual(canvas.alpha(x, 18), 255)
            XCTAssertEqual(canvas.alpha(x, 19), 0)
            XCTAssertEqual(canvas.alpha(x, 20), 255)
            XCTAssertEqual(canvas.alpha(x, 17), 0)
            XCTAssertEqual(canvas.alpha(x, 21), 0)
        }
    }

    func testBranchArcCurvesFromBottomToRight() {
        // U+F5D6: up from the bottom centre, a quadratic curve to (17.5, 19.5), then right.
        let canvas = render("\u{F5D6}", width: 20, height: 40)
        XCTAssertEqual(canvas.alpha(9, 38), 255)
        XCTAssertEqual(canvas.alpha(19, 19), 255)
        XCTAssertEqual(canvas.alpha(2, 19), 0)
        XCTAssertEqual(canvas.alpha(9, 2), 0)
        XCTAssertEqual(canvas.alpha(18, 36), 0)
    }

    func testPowerlineSemicircle() {
        // U+E0B4: quadratic curves from the top-left through (20, 19.5) to the bottom-left.
        let canvas = render("\u{E0B4}", width: 20, height: 40)
        XCTAssertEqual(canvas.alpha(1, 19), 255)
        XCTAssertEqual(canvas.alpha(15, 19), 255)
        XCTAssertEqual(canvas.alpha(1, 1), 255)
        XCTAssertEqual(canvas.alpha(19, 1), 0)
        XCTAssertEqual(canvas.alpha(19, 38), 0)
    }

    /// Draws `scalar` filling a `width`×`height` canvas at scale 1 with 1-pixel lines.
    private func render(_ scalar: Unicode.Scalar, width: Int, height: Int) -> Canvas {
        let canvas = Canvas(width: width, height: height)
        XCTAssertTrue(CustomGlyphs.draw(
            scalar, in: canvas.context, cell: canvas.bounds, color: Self.black, scale: 1, underlineThickness: 1
        ))
        return canvas
    }
}

/// An sRGB bitmap whose context is flipped (y grows downward) and scaled to points,
/// as the row renderer's contexts are.
private final class Canvas {
    let context: CGContext
    let bounds: CGRect
    private let width: Int
    private let height: Int

    init(width: Int, height: Int, scale: CGFloat = 1) {
        self.width = width
        self.height = height
        context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        bounds = CGRect(x: 0, y: 0, width: CGFloat(width) / scale, height: CGFloat(height) / scale)
    }

    func fill(_ color: CGColor) {
        context.setFillColor(color)
        context.fill(bounds)
    }

    /// Premultiplied RGBA of the device pixel at column `x`, row `y` (row 0 at the top).
    func pixel(_ x: Int, _ y: Int) -> [UInt8] {
        (0..<4).map { byte(x, y, $0) }
    }

    func alpha(_ x: Int, _ y: Int) -> UInt8 {
        byte(x, y, 3)
    }

    private func byte(_ x: Int, _ y: Int, _ channel: Int) -> UInt8 {
        precondition((0..<width).contains(x) && (0..<height).contains(y))
        return context.data!.load(fromByteOffset: y * context.bytesPerRow + x * 4 + channel, as: UInt8.self)
    }

    var hasInk: Bool {
        (0..<height).contains { y in (0..<width).contains { x in alpha(x, y) > 0 } }
    }
}
