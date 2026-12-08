import CoreGraphics
@testable import IWezRender
import XCTest

/// The Metal renderer against the CoreText row drawing (``ReferenceRowDrawer``), pixel by pixel.
///
/// Tolerances: both sides rasterize every glyph with the same CoreText calls at the same pixel
/// phase, and every rectangle is pixel-aligned, so backgrounds, lines and cursor shapes must be
/// exact and glyph coverage equal. What may differ is blending arithmetic: CoreGraphics blends
/// in 8-bit fixed point, the GPU in float, so antialiased edge pixels may land one level apart
/// (the largest difference measured on the M1 is 1). A curly underline's stroke also differs by
/// design at a run's two ends, where the atlas tile continues the curve into the neighbouring
/// cell instead of ending in a butt cap (measured: within the same 1 level). So every cell must
/// stay within a mean absolute channel difference of ``meanTolerance`` and a largest channel
/// difference of ``maxTolerance``; a wrong glyph, a shifted glyph or a missing line breaks both
/// by tens of levels. Exact checks at known pixels cover backgrounds, lines and the cursor.
@MainActor
final class MetalPixelTests: XCTestCase {
    static let meanTolerance = 0.5
    static let maxTolerance = 2

    private let palette = TerminalPalette(
        fg: 0xc0c0c0, bg: 0x101010, cursorFg: 0x000000, cursorBg: 0x00ff00, cursorBorder: 0x00ff00,
        selectionFg: 0, selectionBg: 0x444444, colors: [0x000000, 0x800000, 0x008000, 0x808000, 0x000080])
    private let fontSize: CGFloat = 14
    private let scale: CGFloat = 2
    private let columns = 24

    private typealias Part = (String, PaneFrame.Run)
    private func run(
        _ text: String, cols: Int? = nil, fg: UInt32 = 0, bg: UInt32 = 0, ul: UInt32 = 0, attrs: UInt16 = 0,
        clusters: [UInt8]? = nil
    ) -> Part {
        TestRows.run(text, cols: cols, fg: fg, bg: bg, ul: ul, attrs: attrs, clusters: clusters)
    }

    private func underline(_ style: PaneFrame.UnderlineStyle) -> UInt16 {
        UInt16(style.rawValue) << PaneFrame.attrUnderlineShift
    }

    /// Renders `rows` (stable rows 0…) with both renderers; returns (metal, reference).
    private func render(
        _ rows: [[Part]], bits: [UInt8] = [], cursor: (x: Int, row: Int64, shape: UInt8)? = nil, modeBits: UInt8 = 0,
        detail: RenderDetail = .glyphs
    ) async throws -> (renderer: MetalAtlasRenderer, metal: CGImage, reference: CGImage) {
        let frameRows = rows.enumerated().map { index, parts in
            TestRows.row(Int64(index), bits: index < bits.count ? bits[index] : 0, parts)
        }
        var store = PaneRowStore()
        let changes = store.apply(TestRows.frame(cols: columns, rows: frameRows, cursor: cursor, modeBits: modeBits))
        let renderer = MetalAtlasRenderer(fontSize: fontSize, displayScale: scale, palette: palette, detail: detail)
        renderer.clock = { 0 }
        renderer.update(store: store, changes: changes)
        let metal = try await renderer.renderedImage()
        let reference = try XCTUnwrap(
            ReferenceRowDrawer(fontSize: fontSize, scale: scale).image(of: store, displayTop: 0, palette: palette))
        return (renderer, metal, reference)
    }

    /// Asserts every cell is within the tolerances (``assertCellsMatch``).
    @discardableResult
    private func assertMatchesReference(
        _ name: String, _ rows: [[Part]], bits: [UInt8] = [], cursor: (x: Int, row: Int64, shape: UInt8)? = nil,
        modeBits: UInt8 = 0, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> (metrics: CellMetrics, metal: Pixels) {
        let (renderer, metal, reference) = try await render(rows, bits: bits, cursor: cursor, modeBits: modeBits)
        let m = renderer.metrics
        try assertCellsMatch(
            metal, reference, cellWidth: Int(m.cellWidth * m.scale), cellHeight: Int(m.cellHeight * m.scale), name: name,
            file: file, line: line)
        return (m, Pixels(metal))
    }

    // MARK: Comparisons

    func testPlainASCII() async throws {
        try await assertMatchesReference("ascii", [
            [run("Hello, world! {x}[y] 09")],
            [run("fixed-width ~`|\\/_ gjpqy")],
        ])
    }

    func testBoldDimItalic() async throws {
        try await assertMatchesReference("styles", [[
            run("bold ", attrs: PaneFrame.attrBold), run("dim ", attrs: PaneFrame.attrDim),
            run("italic ", attrs: PaneFrame.attrItalic),
            run("both", attrs: PaneFrame.attrBold | PaneFrame.attrItalic),
        ]])
    }

    func testUnderlineStrikeAndOverline() async throws {
        let red = PaneFrame.colorRGB(0xff, 0x40, 0x40)
        let (m, pixels) = try await assertMatchesReference("decorations", [
            [run("single", ul: red, attrs: underline(.single)), run(" "),
             run("double", attrs: underline(.double)), run(" "), run("curly", ul: red, attrs: underline(.curly))],
            [run("dotted", attrs: underline(.dotted)), run(" "), run("dashed", ul: red, attrs: underline(.dashed)),
             run(" "), run("strike", attrs: PaneFrame.attrStrike), run(" "), run("over", attrs: PaneFrame.attrOverline)],
        ])
        let s = m.scale
        func pixel(column: CGFloat, row: Int, y: CGFloat) -> UInt32 {
            pixels.rgb(Int((column + 0.5) * m.cellWidth * s), row * Int(m.cellHeight * s) + Int(y * s))
        }
        XCTAssertEqual(pixel(column: 0, row: 0, y: m.underlineY + m.lineThickness / 2), 0xff4040, "underline in its color")
        XCTAssertEqual(pixel(column: 7, row: 0, y: min(m.underlineY, m.cellHeight - 3 * m.lineThickness) + m.lineThickness / 2),
                       0xc0c0c0, "double underline defaults to the foreground")
        XCTAssertEqual(pixel(column: 14, row: 1, y: m.strikeY + m.lineThickness / 2), 0xc0c0c0, "strike")
        XCTAssertEqual(pixel(column: 21, row: 1, y: m.lineThickness / 2), 0xc0c0c0, "overline")
        XCTAssertEqual(pixel(column: 0, row: 1, y: 1), 0x101010, "default background above the underline")
        // Dotted: dots as wide as the line, one line width apart, starting at the run's left edge.
        let dotY = Int((m.underlineY + m.lineThickness / 2) * s) + Int(m.cellHeight * s)
        let dot = Int(m.lineThickness * s)
        XCTAssertEqual(pixels.rgb(0, dotY), 0xc0c0c0)
        XCTAssertEqual(pixels.rgb(dot, dotY), 0x101010)
        XCTAssertEqual(pixels.rgb(2 * dot, dotY), 0xc0c0c0)
    }

    func testReverseAndInvisible() async throws {
        try await assertMatchesReference("reverse", [
            [run("rev", fg: PaneFrame.colorIndex(2), attrs: PaneFrame.attrReverse), run(" "),
             run("hidden", bg: PaneFrame.colorIndex(4), attrs: PaneFrame.attrInvisible | underline(.single)),
             run(" "), run("plain")],
        ])
        try await assertMatchesReference("reverse-video", [
            [run("screen "), run("rev", attrs: PaneFrame.attrReverse)],
        ], modeBits: PaneFrame.modeReverseVideo)
    }

    func testTruecolorAndPaletteColors() async throws {
        let (m, pixels) = try await assertMatchesReference("colors", [[
            run("tc", fg: PaneFrame.colorRGB(0x20, 0xa0, 0xff), bg: PaneFrame.colorRGB(0xff, 0, 0)),
            run("pal", fg: PaneFrame.colorIndex(3), bg: PaneFrame.colorIndex(4)),
            run("bright", fg: PaneFrame.colorIndex(1), attrs: PaneFrame.attrBold),
        ]])
        let y = Int(m.cellHeight * m.scale) - 1
        XCTAssertEqual(pixels.rgb(0, y), 0xff0000, "truecolor background")
        XCTAssertEqual(pixels.rgb(Int(2 * m.cellWidth * m.scale), y), 0x000080, "palette background")
    }

    func testWideCJKAndColorEmoji() async throws {
        try await assertMatchesReference("wide", [[
            run("ab"), run("中文", attrs: PaneFrame.attrWide), run("😀", attrs: PaneFrame.attrWide),
            run("🧑‍💻", attrs: PaneFrame.attrWide, clusters: [UInt8("🧑‍💻".utf8.count)]), run("z"),
        ]])
    }

    func testFallbackGlyphsAreClampedIntoTheirCells() async throws {
        let white = PaneFrame.colorRGB(0xff, 0xff, 0xff)
        try await assertMatchesReference("fallback", [[
            run("⏺ ⎿ ✻ ⣿⠁⡇ \u{F015}\u{E0A0}", fg: white),
        ]])
        // Each glyph alone between blanks: no ink leaves its cell (DESIGN §6.5 grid rules).
        let cases: [(name: String, glyph: Part, columns: ClosedRange<Int>)] = [
            ("CJK wide", run("中", fg: white, attrs: PaneFrame.attrWide), 3...4),
            ("emoji wide", run("😀", fg: white, attrs: PaneFrame.attrWide), 3...4),
            ("fallback symbol", run("⏺", fg: white), 3...3),
            ("Nerd Font icon", run("\u{F015}", fg: white), 3...3),
        ]
        for testCase in cases {
            let (renderer, metal, _) = try await render([[run("   "), testCase.glyph, run("   ")]])
            let m = renderer.metrics
            let pixels = Pixels(metal)
            let minX = Int(CGFloat(testCase.columns.lowerBound) * m.cellWidth * m.scale)
            let maxX = Int(CGFloat(testCase.columns.upperBound + 1) * m.cellWidth * m.scale)
            var inked = 0
            var outside = 0
            for y in 0..<pixels.height {
                for x in 0..<pixels.width where pixels.rgb(x, y) != 0x101010 {
                    if (minX..<maxX).contains(x) { inked += 1 } else { outside += 1 }
                }
            }
            XCTAssertEqual(outside, 0, "\(testCase.name): ink outside columns \(testCase.columns)")
            XCTAssertGreaterThan(inked, 20, "\(testCase.name) drew nothing")
        }
    }

    func testCustomGlyphs() async throws {
        let blue = PaneFrame.colorRGB(0x40, 0x80, 0xff)
        let (m, pixels) = try await assertMatchesReference("custom", [
            [run("┌─┬─┐ █▀▄░▒▓ \u{E0B0}\u{E0B2}\u{E0B4}", fg: blue)],
            [run("├─┼─┤ ▌▐ ╭╮╰╯ ⠿⡀", fg: blue)],
        ])
        let cell = Int(m.cellWidth * m.scale)
        XCTAssertEqual(pixels.rgb(6 * cell, 0), 0x4080ff, "full block reaches its cell's top-left pixel")
        XCTAssertEqual(pixels.rgb(7 * cell - 1, Int(m.cellHeight * m.scale) - 1), 0x4080ff, "and its bottom-right")
    }

    func testDoubleWidthAndDoubleHeightRows() async throws {
        let blue = PaneFrame.colorRGB(0, 0, 0xff)
        let (m, pixels) = try await assertMatchesReference("double", [
            [run("DW█x", fg: blue, attrs: underline(.single))],
            [run("Top", attrs: PaneFrame.attrBold)],
            [run("Top", attrs: PaneFrame.attrBold)],
        ], bits: [PaneFrame.rowDoubleWidth, PaneFrame.rowDoubleHeightTop, PaneFrame.rowDoubleHeightBottom])
        let cell = m.cellWidth * m.scale
        let middle = Int(m.cellHeight * m.scale) / 2
        XCTAssertEqual(pixels.rgb(Int(cell * 4.5), middle), 0x0000ff, "the block covers columns 4 and 5")
        XCTAssertEqual(pixels.rgb(Int(cell * 5.5), middle), 0x0000ff)
    }

    /// Letters of a joining script take the contextual form a row drawing shaping the run as one
    /// line gives them (§6.5): initial, medial and final forms, the lam-alef ligature in its first
    /// cell with the alef's cell left empty, and a word between Latin runs.
    func testArabicLettersJoinTheirNeighbours() async throws {
        try await assertMatchesReference("joining", [
            [run("كتب")],
            [run("سلام")],
            [run("ab"), run("مرحبا"), run("z")],
        ])
    }

    func testCursorShapes() async throws {
        let rows: [[Part]] = [[run("ab"), run("中", attrs: PaneFrame.attrWide), run("cd")]]
        let block = try await assertMatchesReference("cursor-block", rows, cursor: (1, 0, 2))
        let underlineCursor = try await assertMatchesReference("cursor-underline", rows, cursor: (0, 0, 4))
        let bar = try await assertMatchesReference("cursor-bar", rows, cursor: (3, 0, 6))
        let wide = try await assertMatchesReference("cursor-wide", rows, cursor: (2, 0, 1))

        let m = block.metrics
        let cell = Int(m.cellWidth * m.scale)
        let height = Int(m.cellHeight * m.scale)
        let bar2 = Int(max(m.lineThickness, 2 / m.scale) * m.scale)
        XCTAssertEqual(block.metal.rgb(cell, 0), 0x00ff00, "block covers its cell")
        XCTAssertEqual(block.metal.rgb(2 * cell - 1, height - 1), 0x00ff00)
        XCTAssertEqual(block.metal.rgb(2 * cell, 0), 0x101010, "and nothing right of it")
        XCTAssertEqual(underlineCursor.metal.rgb(0, height - 1), 0x00ff00)
        XCTAssertEqual(underlineCursor.metal.rgb(0, height - bar2 - 1), 0x101010)
        XCTAssertEqual(bar.metal.rgb(3 * cell, height / 2), 0x00ff00)
        XCTAssertEqual(bar.metal.rgb(3 * cell + bar2, 1), 0x101010)
        XCTAssertEqual(wide.metal.rgb(4 * cell - 1, 0), 0x00ff00, "a block on a wide cell covers 2 columns")
        XCTAssertEqual(wide.metal.rgb(4 * cell, 0), 0x101010)
    }

    func testCursorTakesItsRowsDoubleWidthAndDoubleHeight() async throws {
        let rows: [[Part]] = [[run("abcd")], [run("xy")], [run("xy")]]
        let bits = [PaneFrame.rowDoubleWidth, PaneFrame.rowDoubleHeightTop, PaneFrame.rowDoubleHeightBottom]

        let (renderer, wide, _) = try await render(rows, bits: bits, cursor: (1, 0, 2))
        let m = renderer.metrics
        let cell = Int(m.cellWidth * m.scale)
        let height = Int(m.cellHeight * m.scale)
        var pixels = Pixels(wide)
        XCTAssertEqual(pixels.rgb(2 * cell + 1, 1), 0x00ff00, "column 1 of a double-width row covers columns 2 and 3")
        XCTAssertEqual(pixels.rgb(4 * cell - 2, height - 2), 0x00ff00)
        XCTAssertEqual(pixels.rgb(4 * cell + 1, 1), 0x101010)
        XCTAssertEqual(pixels.rgb(2 * cell - 2, 1), 0x101010)
        let glyphInCursorFg = (2 * cell..<4 * cell).contains { x in (0..<height).contains { pixels.rgb(x, $0) == 0x000000 } }
        XCTAssertTrue(glyphInCursorFg, "the doubled glyph in cursorFg")

        let (_, tall, _) = try await render(rows, bits: bits, cursor: (0, 2, 2))
        pixels = Pixels(tall)
        XCTAssertEqual(pixels.rgb(1, 2 * height + 1), 0x00ff00, "the bottom half's cursor fills its row")
        XCTAssertEqual(pixels.rgb(2 * cell - 2, 3 * height - 2), 0x00ff00, "2 columns wide")
        XCTAssertEqual(pixels.rgb(2 * cell + 1, 2 * height + 1), 0x101010)
        XCTAssertEqual(pixels.rgb(1, height + 1), 0x101010, "and stays out of the top half's row")
    }

    // MARK: Blocks

    func testBlocksDetailDrawsBackgroundsAndOneBlockPerNonBlankCell() async throws {
        let (renderer, metal, _) = try await render([[
            run("ab", bg: PaneFrame.colorRGB(0x30, 0, 0)), run(" "), run("中", attrs: PaneFrame.attrWide),
            run("x", attrs: PaneFrame.attrInvisible),
        ]], detail: .blocks)
        XCTAssertNil(renderer.atlasForTesting, "block mode looks up no glyphs")
        let m = renderer.metrics
        let pixels = Pixels(metal)
        let cell = Int(m.cellWidth * m.scale)
        let body = Int((m.baseline - 1) * m.scale)
        XCTAssertEqual(pixels.rgb(0, 0), 0x300000, "run background above the block")
        XCTAssertEqual(pixels.rgb(cell / 2, body), 0xc0c0c0, "a block in the foreground")
        XCTAssertEqual(pixels.rgb(cell + cell / 2, body), 0xc0c0c0)
        XCTAssertEqual(pixels.rgb(2 * cell + cell / 2, body), 0x101010, "blank cells stay blank")
        XCTAssertEqual(pixels.rgb(4 * cell - 1, body), 0xc0c0c0, "a wide cell is one 2-column block")
        XCTAssertEqual(pixels.rgb(5 * cell + cell / 2, body), 0x101010, "invisible text draws no block")
    }

    // MARK: Comparison support

    /// A `width × height` image of one color.
    private func image(width: Int, height: Int, rgb: UInt32) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(TerminalPalette.cgColor(rgb))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    /// A rendering whose size differs from its reference (a drawn-region or drawable sizing
    /// regression) fails the test that compares them; the test process goes on.
    func testASizeMismatchFailsTheComparisonInsteadOfTrapping() throws {
        let actual = try image(width: 20, height: 10, rgb: 0x101010)
        let reference = try image(width: 30, height: 10, rgb: 0x101010)
        XCTAssertThrowsError(try assertCellsMatch(actual, reference, cellWidth: 10, cellHeight: 10, name: "size")) {
            XCTAssertTrue($0 is PixelSizeMismatch, "\($0)")
        }
    }

    /// A failing comparison writes its images to `$IWEZ_PIXEL_ARTIFACTS` and names that directory.
    func testFailingComparisonsWriteTheirImagesWhereTheEnvironmentSays() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("iwez-pixel-artifacts-test-\(UUID().uuidString)", isDirectory: true)
        setenv("IWEZ_PIXEL_ARTIFACTS", directory.path, 1)
        defer {
            unsetenv("IWEZ_PIXEL_ARTIFACTS")
            try? FileManager.default.removeItem(at: directory)
        }
        let actual = try image(width: 20, height: 10, rgb: 0x101010)
        let reference = try image(width: 20, height: 10, rgb: 0xffffff)
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { $0.compactDescription.contains(directory.path) }
        XCTExpectFailure("the images differ", options: options) {
            try? assertCellsMatch(actual, reference, cellWidth: 10, cellHeight: 10, name: "artifacts")
        }
        for suffix in ["metal", "reference", "diff"] {
            let file = directory.appendingPathComponent("artifacts-\(suffix).png").path
            XCTAssertTrue(FileManager.default.fileExists(atPath: file), file)
        }
    }
}
