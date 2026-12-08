import CoreGraphics
import Foundation
import ImageIO
@testable import IWezRender
import Metal
import UniformTypeIdentifiers
import XCTest

/// Image placements drawn by ``MetalAtlasRenderer`` from a ``TerminalImageCache`` (DESIGN §5,
/// §6.5), and the cache's decoding, animation and request timing.
@MainActor
final class TerminalImageTests: XCTestCase {
    private let palette = TerminalPalette(
        fg: 0xc0c0c0, bg: 0x101010, cursorFg: 0x000000, cursorBg: 0x00ff00, cursorBorder: 0x00ff00,
        selectionFg: 0, selectionBg: 0x444444, colors: [0x000000, 0x800000, 0x008000, 0x808000, 0x000080])

    /// The ids a renderer's request closure was called with.
    @MainActor
    private final class RequestLog {
        var ids: [UInt64] = []
    }

    /// `side × side` pixels of one straight-alpha RGBA color.
    private func solid(_ red: UInt8, _ green: UInt8, _ blue: UInt8, _ alpha: UInt8, side: Int = 4) -> TerminalImageCache.Content {
        let pixel = [red, green, blue, alpha]
        let bytes = Data((0..<(side * side)).flatMap { _ in pixel })
        return .rgba(width: side, height: side, frames: [TerminalImageCache.Frame(rgba: bytes, durationMs: 0)])
    }

    private func placement(
        column: UInt16, columns: UInt16, z: Int32, image: UInt64, quad: SIMD4<Float>
    ) -> PaneFrame.ImagePlacement {
        PaneFrame.ImagePlacement(column: column, columns: columns, z: z, image: image, quad: quad, texture: SIMD4(0, 0, 1, 1))
    }

    // MARK: Drawing

    /// Row 0 has a green background, full blocks in the foreground at columns 1, 6 and 9, and
    /// three placements: opaque red `z < 0` over columns 0–2, half-transparent blue `z >= 0` over
    /// columns 5–7, and opaque yellow `z >= 0` over columns 8–9 padded half a row down, so it
    /// reaches into row 1 (magenta background). Row 1 also places image 4, which the cache lacks.
    /// Row 2 has no text, runs or background, only a red placement over columns 3–4 (the usual
    /// `imgcat` row).
    func testPlacementsDrawBetweenBackgroundsAndTextOrAboveTextAndAreAskedForWhenMissing() async throws {
        let green = PaneFrame.colorRGB(0, 0x80, 0)
        let magenta = PaneFrame.colorRGB(0x80, 0, 0x80)
        var top = TestRows.row(0, [TestRows.run(" █    █  █", bg: green)])
        top.bits |= PaneFrame.rowImages
        top.images = [
            placement(column: 0, columns: 3, z: -1, image: 1, quad: SIMD4(0, 0, 3, 1)),
            placement(column: 5, columns: 3, z: 0, image: 2, quad: SIMD4(0, 0, 3, 1)),
            placement(column: 8, columns: 2, z: 0, image: 3, quad: SIMD4(0, 0.5, 2, 1.5)),
        ]
        var bottom = TestRows.row(1, [TestRows.run("          ", bg: magenta)])
        bottom.bits |= PaneFrame.rowImages
        bottom.images = [placement(column: 0, columns: 2, z: 0, image: 4, quad: SIMD4(0, 0, 2, 1))]
        var imageOnly = PaneFrame.Row(row: 2, bits: PaneFrame.rowImages, text: "", runs: [])
        imageOnly.images = [placement(column: 3, columns: 2, z: 0, image: 1, quad: SIMD4(0, 0, 2, 1))]

        let cache = TerminalImageCache()
        await cache.receive(id: 1, content: solid(255, 0, 0, 255)).value
        await cache.receive(id: 2, content: solid(0, 0, 255, 128)).value
        await cache.receive(id: 3, content: solid(255, 255, 0, 255)).value

        var store = PaneRowStore()
        let changes = store.apply(TestRows.frame(cols: 10, rows: [top, bottom, imageOnly]))
        let renderer = MetalAtlasRenderer(fontSize: 14, displayScale: 2, palette: palette)
        renderer.clock = { 0 }
        let requests = RequestLog()
        renderer.setImages(cache) { requests.ids.append($0) }
        renderer.update(store: store, changes: changes)
        let pixels = try await renderer.renderedPixels()

        let m = renderer.metrics
        func color(column: Int, row: Int, y fraction: CGFloat = 0.5) -> UInt32 {
            pixels.rgb(
                Int((CGFloat(column) + 0.5) * m.cellWidth * m.scale),
                Int((CGFloat(row) + fraction) * m.cellHeight * m.scale))
        }
        func assertColor(
            _ actual: UInt32, _ expected: UInt32, tolerance: Int = 0, _ message: String, line: UInt = #line
        ) {
            let close = (0..<3).allSatisfy { channel in
                let shift = UInt32(16 - 8 * channel)
                return abs(Int(actual >> shift & 0xff) - Int(expected >> shift & 0xff)) <= tolerance
            }
            XCTAssertTrue(
                close, "\(message): got \(String(actual, radix: 16)), expected \(String(expected, radix: 16))",
                line: line)
        }

        assertColor(color(column: 0, row: 0), 0xff0000, "z < 0 image over the run background")
        assertColor(color(column: 2, row: 0), 0xff0000, "z < 0 image spans its columns")
        assertColor(color(column: 1, row: 0), 0xc0c0c0, "text over the z < 0 image")
        assertColor(color(column: 3, row: 0), 0x008000, "uncovered cell keeps its background")
        assertColor(color(column: 4, row: 0), 0x008000, "uncovered cell keeps its background")
        // Premultiplied half-transparent blue: 128 of blue plus 127/255 of what is under it.
        assertColor(color(column: 5, row: 0), 0x004080, tolerance: 2, "half-transparent image over the background")
        assertColor(color(column: 6, row: 0), 0x6060e0, tolerance: 2, "z >= 0 image over the text")
        assertColor(color(column: 9, row: 0, y: 0.25), 0xc0c0c0, "text above the padded image")
        assertColor(color(column: 8, row: 0, y: 0.25), 0x008000, "padding above the image shows the background")
        assertColor(color(column: 9, row: 0, y: 0.75), 0xffff00, "padded z >= 0 image over the text")
        assertColor(color(column: 8, row: 1, y: 0.25), 0xffff00, "the padded image reaches into the next row")
        assertColor(color(column: 8, row: 1, y: 0.75), 0x800080, "below the image the next row's background")
        assertColor(color(column: 0, row: 1), 0x800080, "a missing image draws nothing")
        assertColor(color(column: 1, row: 1), 0x800080, "a missing image draws nothing")
        assertColor(color(column: 3, row: 2), 0xff0000, "a row with only a placement draws it")
        assertColor(color(column: 4, row: 2), 0xff0000, "a row with only a placement draws it")
        assertColor(color(column: 5, row: 2), 0x101010, "beside it the default background")
        XCTAssertEqual(requests.ids, [4], "only the missing image is asked for")
    }

    // MARK: Decoding

    private func solidImage(width: Int, height: Int, _ color: CGColor) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    /// An image file of `type` holding `frames`, each with its frame properties.
    private func file(_ type: UTType, _ frames: [(image: CGImage, properties: [CFString: Any])]) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data as CFMutableData, type.identifier as CFString, frames.count, nil))
        if type == .gif {
            let loop: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
            CGImageDestinationSetProperties(destination, loop as CFDictionary)
        }
        for frame in frames { CGImageDestinationAddImage(destination, frame.image, frame.properties as CFDictionary) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// The level-0 RGBA bytes of `texture` at `(x, y)`.
    private func texel(_ texture: any MTLTexture, _ x: Int, _ y: Int) -> [Int] {
        var bytes = [UInt8](repeating: 0, count: 4)
        texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return bytes.map(Int.init)
    }

    /// A PNG decodes to its size, premultiplied, red first; one larger than the decode bound is
    /// scaled to fit it.
    func testEncodedPNGDecodesToItsSizePremultipliedAndWithinTheBound() async throws {
        let halfRed = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5)
        let png = try file(.png, [(try solidImage(width: 300, height: 200, halfRed), [:])])
        let cache = TerminalImageCache()
        await cache.receive(id: 10, content: .encoded(png)).value
        let frames = try XCTUnwrap(cache.framesForTesting(10))
        XCTAssertEqual(frames.map { $0.width }, [300])
        XCTAssertEqual(frames.map { $0.height }, [200])
        let texture = try XCTUnwrap(cache.textureForTesting(10, frame: 0))
        let center = texel(texture, 150, 100)
        XCTAssertEqual(center[0], 128, accuracy: 2, "premultiplied red, in the first byte: \(center)")
        XCTAssertEqual(center[1], 0, "\(center)")
        XCTAssertEqual(center[2], 0, "\(center)")
        XCTAssertEqual(center[3], 128, accuracy: 2, "alpha: \(center)")

        let wide = try file(.png, [(try solidImage(width: 5000, height: 100, halfRed), [:])])
        await cache.receive(id: 11, content: .encoded(wide)).value
        let bounded = try XCTUnwrap(cache.framesForTesting(11))
        XCTAssertEqual(bounded.map { $0.width }, [TerminalImageCache.maxDecodedSide])
        // 100 × 4096 / 5000 = 81.92 rows, rounded either way by ImageIO.
        XCTAssertTrue(bounded.allSatisfy { (81...82).contains($0.height) }, "\(bounded.map { $0.height })")
    }

    /// An animated GIF yields every frame with its delay (a delay under 20 ms shows 100 ms), and
    /// the frame shown follows the time since the image was first drawn, looping.
    func testAnimatedGIFYieldsItsFramesAndDelaysAndLoops() async throws {
        func gifFrame(_ color: CGColor, delay: Double) throws -> (image: CGImage, properties: [CFString: Any]) {
            (try solidImage(width: 8, height: 6, color), [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]])
        }
        let gif = try file(.gif, [
            try gifFrame(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), delay: 0.5),
            try gifFrame(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1), delay: 0.25),
            try gifFrame(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), delay: 0.01),
        ])
        let cache = TerminalImageCache()
        await cache.receive(id: 20, content: .encoded(gif)).value
        let frames = try XCTUnwrap(cache.framesForTesting(20))
        XCTAssertEqual(frames.count, 3)
        XCTAssertEqual(frames.map { $0.width }, [8, 8, 8])
        XCTAssertEqual(frames.map { $0.height }, [6, 6, 6])
        for (frame, expected) in zip(frames, [0.5, 0.25, 0.1]) {
            XCTAssertEqual(frame.duration, expected, accuracy: 0.001)
        }
        let first = try XCTUnwrap(cache.textureForTesting(20, frame: 0))
        let second = try XCTUnwrap(cache.textureForTesting(20, frame: 1))
        let third = try XCTUnwrap(cache.textureForTesting(20, frame: 2))
        XCTAssertEqual(texel(first, 4, 3)[0], 255, "the first frame is red")
        XCTAssertEqual(texel(second, 4, 3)[1], 255, "the second frame is green")

        // First drawn at 100: the animation starts there and loops every 0.85 s.
        let start = try XCTUnwrap(cache.frame(of: 20, at: 100))
        XCTAssertTrue(start.texture === first)
        XCTAssertEqual(start.nextChange, 100.5, accuracy: 0.0001)
        let later = try XCTUnwrap(cache.frame(of: 20, at: 100.6))
        XCTAssertTrue(later.texture === second)
        XCTAssertEqual(later.nextChange, 100.75, accuracy: 0.0001)
        XCTAssertTrue(try XCTUnwrap(cache.frame(of: 20, at: 100.8)).texture === third)
        let looped = try XCTUnwrap(cache.frame(of: 20, at: 100.9))
        XCTAssertTrue(looped.texture === first)
        XCTAssertEqual(looped.nextChange, 101.35, accuracy: 0.0001)
    }

    /// A still image draws its only frame and never asks for another frame.
    func testStillRGBAImageHasNoNextFrame() async throws {
        let cache = TerminalImageCache()
        XCTAssertNil(cache.frame(of: 30, at: 0))
        await cache.receive(id: 30, content: solid(1, 2, 3, 255)).value
        let shown = try XCTUnwrap(cache.frame(of: 30, at: 0))
        XCTAssertEqual(shown.nextChange, .infinity)
        XCTAssertEqual(texel(shown.texture, 0, 0), [1, 2, 3, 255])
    }

    // MARK: Requests

    /// A needed image is asked for once, again after the retry interval while still missing, not
    /// while it decodes or is loaded, and an unavailable one only after the longer interval.
    func testNeededImagesAreAskedForAgainOnlyAfterTheirIntervals() async throws {
        let cache = TerminalImageCache()
        var now: CFTimeInterval = 1000
        cache.clock = { now }
        let requests = RequestLog()
        let request: @MainActor (UInt64) -> Void = { requests.ids.append($0) }

        XCTAssertEqual(cache.need([5], request: request), TerminalImageCache.requestRetryInterval)
        XCTAssertEqual(requests.ids, [5])
        now += 4
        XCTAssertEqual(cache.need([5], request: request) ?? 0, TerminalImageCache.requestRetryInterval - 4, accuracy: 0.0001)
        XCTAssertEqual(requests.ids, [5], "not again within the retry interval")
        now += TerminalImageCache.requestRetryInterval - 4
        _ = cache.need([5], request: request)
        XCTAssertEqual(requests.ids, [5, 5], "again once the interval passed")

        cache.receiveUnavailable(id: 5)
        now += TerminalImageCache.unavailableRetryInterval - 1
        _ = cache.need([5], request: request)
        XCTAssertEqual(requests.ids, [5, 5], "not again while unavailable")
        now += 1
        _ = cache.need([5], request: request)
        XCTAssertEqual(requests.ids, [5, 5, 5], "again once the unavailable interval passed")

        await cache.receive(id: 5, content: solid(0, 0, 0, 255)).value
        XCTAssertNil(cache.need([5], request: request), "a loaded image waits for nothing")
        XCTAssertEqual(requests.ids, [5, 5, 5])
    }

    /// Bytes that do not decode make the image undecodable: it is never asked for again, since the
    /// same id always brings the same bytes.
    func testUndecodableImageIsNotAskedForAgain() async throws {
        let cache = TerminalImageCache()
        var now: CFTimeInterval = 1000
        cache.clock = { now }
        let requests = RequestLog()
        let request: @MainActor (UInt64) -> Void = { requests.ids.append($0) }

        _ = cache.need([40], request: request)
        XCTAssertEqual(requests.ids, [40])
        await cache.receive(id: 40, content: .encoded(Data("not an image".utf8))).value
        XCTAssertNil(cache.framesForTesting(40))
        XCTAssertNil(cache.need([40], request: request), "an undecodable image waits for nothing")
        now += 10 * TerminalImageCache.unavailableRetryInterval
        XCTAssertNil(cache.need([40], request: request))
        XCTAssertEqual(requests.ids, [40], "not asked for again, however long it stays placed")
    }

    // MARK: Eviction

    /// Over the budget, the cache drops the least recently drawn image that no renderer's latest
    /// frame placed, and keeps a placed one even when it was drawn longer ago (a still screen does
    /// not draw again).
    func testEvictionKeepsImagesARenderersLatestFramePlaced() async throws {
        // Each 4 × 4 image takes 85 texture bytes with its mipmaps: two fit, three do not.
        let cache = TerminalImageCache(byteBudget: 200)
        var now: CFTimeInterval = 1
        cache.clock = { now }
        await cache.receive(id: 1, content: solid(255, 0, 0, 255)).value
        now = 2
        await cache.receive(id: 2, content: solid(0, 255, 0, 255)).value

        var row = PaneFrame.Row(row: 0, bits: PaneFrame.rowImages, text: "", runs: [])
        row.images = [placement(column: 0, columns: 2, z: 0, image: 1, quad: SIMD4(0, 0, 2, 1))]
        var store = PaneRowStore()
        let changes = store.apply(TestRows.frame(cols: 4, rows: [row]))
        let renderer = MetalAtlasRenderer(fontSize: 14, displayScale: 2, palette: palette)
        renderer.clock = { 0 }
        renderer.setImages(cache) { _ in }
        renderer.update(store: store, changes: changes)
        now = 3
        _ = try await renderer.renderedPixels()
        XCTAssertEqual(renderer.placedImages, [1])

        // Image 2 is drawn more recently than image 1, but no renderer shows it.
        now = 4
        XCTAssertNotNil(cache.frame(of: 2, at: 0))
        now = 5
        await cache.receive(id: 3, content: solid(0, 0, 255, 255)).value

        XCTAssertNotNil(cache.framesForTesting(1), "the placed image stays")
        XCTAssertNil(cache.framesForTesting(2), "the unplaced image goes")
        XCTAssertNotNil(cache.framesForTesting(3), "the new image stays")
        withExtendedLifetime(renderer) {}
    }
}
