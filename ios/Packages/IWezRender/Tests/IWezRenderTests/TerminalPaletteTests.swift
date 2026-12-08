import Foundation
import IWezRender
import XCTest

final class TerminalPaletteTests: XCTestCase {
    private let palette = TerminalPalette(
        fg: 0xaaaaaa, bg: 0x101010, cursorFg: 0x000000, cursorBg: 0x00ff00, cursorBorder: 0x00ff00,
        selectionFg: 0, selectionBg: 0x333333, colors: [0x000001, 0x110000, 0x220000, 0x330000, 0x440000, 0x550000, 0x660000, 0x770000, 0x880000, 0x990000])

    private func run(fg: UInt32 = 0, bg: UInt32 = 0, ul: UInt32 = 0, attrs: UInt16 = 0) -> PaneFrame.Run {
        PaneFrame.Run(bytes: 1, cols: 1, fg: fg, bg: bg, ulColor: ul, attrs: attrs, link: 0, clusters: nil)
    }

    func testShortColorTablesAreCompletedFromTheDefaultPalette() {
        XCTAssertEqual(palette.colors.count, 256)
        XCTAssertEqual(palette.colors[9], 0x990000)
        XCTAssertEqual(palette.colors[10], TerminalPalette.default.colors[10])
        XCTAssertEqual(TerminalPalette.default.colors[16 + 5 * 36 + 5 * 6 + 5], 0xffffff)
        XCTAssertEqual(TerminalPalette.default.colors[255], 0xeeeeee)
        XCTAssertEqual(TerminalPalette.default.fg, 0xb2b2b2)
    }

    func testColorKinds() {
        XCTAssertEqual(palette.rgb(PaneFrame.colorDefault, fallback: 0x123456), 0x123456)
        XCTAssertEqual(palette.rgb(PaneFrame.colorIndex(3), fallback: 0), 0x330000)
        XCTAssertEqual(palette.rgb(PaneFrame.colorRGB(1, 2, 3), fallback: 0), 0x010203)
    }

    func testDefaultsAndBoldBrightening() {
        let plain = palette.resolve(run(), modeBits: 0)
        XCTAssertEqual(plain.foreground, 0xaaaaaa)
        XCTAssertEqual(plain.background, 0x101010)
        XCTAssertEqual(plain.underline, 0xaaaaaa)
        XCTAssertTrue(plain.backgroundIsDefault)
        let bold = palette.resolve(run(fg: PaneFrame.colorIndex(1), attrs: PaneFrame.attrBold), modeBits: 0)
        XCTAssertEqual(bold.foreground, 0x990000)
    }

    func testReverseAttributeAndReverseVideoCancel() {
        let reversed = palette.resolve(run(fg: PaneFrame.colorIndex(2), attrs: PaneFrame.attrReverse), modeBits: 0)
        XCTAssertEqual(reversed.foreground, 0x101010)
        XCTAssertEqual(reversed.background, 0x220000)
        XCTAssertFalse(reversed.backgroundIsDefault)

        let screenReversed = palette.resolve(run(), modeBits: PaneFrame.modeReverseVideo)
        XCTAssertEqual(screenReversed.foreground, 0x101010)
        XCTAssertEqual(screenReversed.background, 0xaaaaaa)
        XCTAssertTrue(screenReversed.backgroundIsDefault)
        XCTAssertEqual(palette.defaultBackground(modeBits: PaneFrame.modeReverseVideo), 0xaaaaaa)

        let both = palette.resolve(run(attrs: PaneFrame.attrReverse), modeBits: PaneFrame.modeReverseVideo)
        XCTAssertEqual(both.foreground, 0xaaaaaa)
        XCTAssertEqual(both.background, 0x101010)
    }

    func testDimInvisibleAndUnderlineColor() {
        let dim = palette.resolve(run(fg: PaneFrame.colorRGB(0xff, 0xff, 0xff), bg: PaneFrame.colorRGB(0, 0, 0), attrs: PaneFrame.attrDim), modeBits: 0)
        XCTAssertEqual(dim.foreground, 0x7f7f7f)
        let hidden = palette.resolve(run(ul: PaneFrame.colorIndex(4), attrs: PaneFrame.attrInvisible), modeBits: 0)
        XCTAssertFalse(hidden.textVisible)
        XCTAssertEqual(hidden.foreground, hidden.background)
        let underlined = palette.resolve(run(ul: PaneFrame.colorIndex(4)), modeBits: 0)
        XCTAssertEqual(underlined.underline, 0x440000)
    }

    func testCodableKeepsTheInvariant() throws {
        let json = #"{"fg":1,"bg":2,"cursorFg":3,"cursorBg":4,"cursorBorder":5,"selectionFg":6,"selectionBg":7,"colors":[8]}"#
        let decoded = try JSONDecoder().decode(TerminalPalette.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.colors.count, 256)
        XCTAssertEqual(decoded.colors[0], 8)
        XCTAssertEqual(try JSONDecoder().decode(TerminalPalette.self, from: JSONEncoder().encode(palette)), palette)
    }
}
