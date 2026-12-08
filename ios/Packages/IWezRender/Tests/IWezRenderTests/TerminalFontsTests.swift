import CoreGraphics
import CoreText
@testable import IWezRender
import XCTest

final class TerminalFontsTests: XCTestCase {
    func testMetricsSnapToDevicePixelsAndFitWidth() {
        for scale in [2.0, 3.0] as [CGFloat] {
            let metrics = CellMetrics(fontSize: 11, scale: scale)
            XCTAssertEqual((metrics.cellWidth * scale).rounded(), metrics.cellWidth * scale)
            XCTAssertEqual((metrics.cellHeight * scale).rounded(), metrics.cellHeight * scale)
            XCTAssertEqual((metrics.baseline * scale).rounded(), metrics.baseline * scale)
            XCTAssertLessThanOrEqual(metrics.underlineY + metrics.lineThickness, metrics.cellHeight)

            let size = CellMetrics.fontSize(fittingColumns: 149, width: 852, scale: scale)
            let fitted = CellMetrics(fontSize: size, scale: scale)
            XCTAssertLessThanOrEqual(fitted.cellWidth * 149, 852)
            XCTAssertGreaterThan((fitted.cellWidth + 1 / scale) * 149, 852)
        }
    }

    func testFontChainIsSystemMonospacedThenBundledNerdFontThenSystemFallback() {
        let fonts = TerminalFontSet(size: 12)
        XCTAssertTrue(fonts.primaryFontName.contains("Mono"), fonts.primaryFontName)
        XCTAssertNotNil(BundledFonts.symbolsNerdFontMono)
        let regular = fonts.font(bold: false, italic: false)
        func name(_ text: Substring) -> String { CTFontCopyPostScriptName(fonts.font(for: text, style: regular)) as String }
        XCTAssertEqual(name("a"), fonts.primaryFontName)
        XCTAssertEqual(name("é"), fonts.primaryFontName)
        XCTAssertEqual(name("\u{F015}"), "SymbolsNFM", "nf-fa-home")
        XCTAssertEqual(name("\u{E0A0}"), "SymbolsNFM", "Powerline branch")
        XCTAssertTrue(name("😀").contains("AppleColorEmoji"), name("😀"))
        XCTAssertFalse(["LastResort", fonts.primaryFontName, "SymbolsNFM"].contains(name("中")), name("中"))
        XCTAssertFalse(name("⏺").contains("Emoji"), "⏺ defaults to text presentation: \(name("⏺"))")
        XCTAssertTrue(name("⏺\u{FE0F}").contains("AppleColorEmoji"), name("⏺\u{FE0F}"))
    }

    func testColorGlyphsGoToTheColorAtlasAndTextToCoverage() {
        let rasterizer = GlyphRasterizer(fontSize: 14, scale: 2)
        let emoji = rasterizer.rasterize(GlyphKey(kind: .text, text: "😀", columns: 2))
        let text = rasterizer.rasterize(GlyphKey(kind: .text, text: "a"))
        XCTAssertEqual(emoji?.isColor, true)
        XCTAssertEqual(text?.isColor, false)
        XCTAssertNil(rasterizer.rasterize(GlyphKey(kind: .text, text: " ")), "a blank has no ink")
    }
}
