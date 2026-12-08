import CoreGraphics
import Foundation
import ImageIO
@testable import IWezRender
import UniformTypeIdentifiers
import XCTest

/// Opaque RGB pixels of an image, top row first.
struct Pixels {
    let width: Int
    let height: Int
    /// RGBA, premultiplied (opaque images: plain RGB).
    let bytes: [UInt8]

    init(_ image: CGImage) {
        width = image.width
        height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(
            data: &buffer, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        bytes = buffer
    }

    func rgb(_ x: Int, _ y: Int) -> UInt32 {
        let offset = (y * width + x) * 4
        return UInt32(bytes[offset]) << 16 | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2])
    }

    /// Absolute difference of channel `channel` (0 red … 2 blue) at `(x, y)`.
    func difference(_ other: Pixels, _ x: Int, _ y: Int, _ channel: Int) -> Int {
        let offset = (y * width + x) * 4 + channel
        return abs(Int(bytes[offset]) - Int(other.bytes[offset]))
    }
}

/// How two renderings of the same cells differ, cell by cell.
struct CellComparison {
    struct Cell {
        var column: Int
        var row: Int
        /// Mean absolute channel difference over the cell's pixels, 0…255.
        var mean: Double
        /// Largest channel difference in the cell.
        var max: Int
    }

    var cells: [Cell]

    /// Compares `actual` with `expected` over a grid of `cellWidth × cellHeight` pixel cells; the
    /// two have the same size (``assertCellsMatch`` checks that first).
    init(_ actual: Pixels, _ expected: Pixels, cellWidth: Int, cellHeight: Int) {
        precondition(actual.width == expected.width && actual.height == expected.height)
        var cells: [Cell] = []
        for row in 0..<(actual.height / cellHeight) {
            for column in 0..<(actual.width / cellWidth) {
                var sum = 0
                var worst = 0
                for y in (row * cellHeight)..<((row + 1) * cellHeight) {
                    for x in (column * cellWidth)..<((column + 1) * cellWidth) {
                        for channel in 0..<3 {
                            let difference = actual.difference(expected, x, y, channel)
                            sum += difference
                            worst = Swift.max(worst, difference)
                        }
                    }
                }
                cells.append(Cell(
                    column: column, row: row, mean: Double(sum) / Double(cellWidth * cellHeight * 3), max: worst))
            }
        }
        self.cells = cells
    }
}

/// Two renderings of different sizes: nothing to compare cell by cell.
struct PixelSizeMismatch: LocalizedError, CustomStringConvertible {
    var description: String
    var errorDescription: String? { description }
}

/// Compares a rendering with its reference (two drawings of the same cells), cell by cell, within
/// ``MetalPixelTests/meanTolerance`` and ``MetalPixelTests/maxTolerance``: a cell beyond them
/// fails the test; a size mismatch throws ``PixelSizeMismatch``, which fails the test and ends it
/// (its pixel checks would read outside the smaller image). Either way the images are written
/// (``PixelArtifacts``) and the failure names where.
@MainActor
func assertCellsMatch(
    _ actual: CGImage, _ expected: CGImage, cellWidth: Int, cellHeight: Int, name: String,
    file: StaticString = #filePath, line: UInt = #line
) throws {
    let actualPixels = Pixels(actual)
    let expectedPixels = Pixels(expected)
    guard actualPixels.width == expectedPixels.width, actualPixels.height == expectedPixels.height else {
        PixelArtifacts.write(name: name, actual: actual, expected: expected)
        throw PixelSizeMismatch(
            description: "\(name): the rendering is \(actualPixels.width)×\(actualPixels.height) pixels, the reference"
                + " \(expectedPixels.width)×\(expectedPixels.height); images in \(PixelArtifacts.directory.path)")
    }
    let comparison = CellComparison(actualPixels, expectedPixels, cellWidth: cellWidth, cellHeight: cellHeight)
    let failures = comparison.cells.filter {
        $0.mean > MetalPixelTests.meanTolerance || $0.max > MetalPixelTests.maxTolerance
    }
    guard !failures.isEmpty else { return }
    PixelArtifacts.write(name: name, actual: actual, expected: expected)
    XCTFail(
        "\(name): \(failures.count) cells differ, e.g. "
            + failures.prefix(4).map { "(\($0.column),\($0.row)) mean=\($0.mean) max=\($0.max)" }.joined(separator: " ")
            + "; images in \(PixelArtifacts.directory.path)",
        file: file, line: line)
}

/// Failing pixel comparisons write their images to `$IWEZ_PIXEL_ARTIFACTS` when it is set, else
/// to `iwez-pixel-artifacts` in the temporary directory.
enum PixelArtifacts {
    static var directory: URL {
        if let path = ProcessInfo.processInfo.environment["IWEZ_PIXEL_ARTIFACTS"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("iwez-pixel-artifacts", isDirectory: true)
    }

    /// Writes `actual`, `expected` and an amplified difference image as `<name>-*.png`.
    static func write(name: String, actual: CGImage, expected: CGImage) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        png(actual, name: "\(name)-metal")
        png(expected, name: "\(name)-reference")
        let a = Pixels(actual)
        let e = Pixels(expected)
        guard a.width == e.width, a.height == e.height else { return }
        var diff = [UInt8](repeating: 255, count: a.width * a.height * 4)
        for y in 0..<a.height {
            for x in 0..<a.width {
                for channel in 0..<3 {
                    diff[(y * a.width + x) * 4 + channel] = UInt8(min(255, a.difference(e, x, y, channel) * 8))
                }
            }
        }
        let context = CGContext(
            data: &diff, width: a.width, height: a.height, bitsPerComponent: 8, bytesPerRow: a.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        if let image = context?.makeImage() { png(image, name: "\(name)-diff") }
    }

    private static func png(_ image: CGImage, name: String) {
        let url = directory.appendingPathComponent("\(name).png")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}

/// Builders for test rows and frames.
enum TestRows {
    static func run(
        _ text: String, cols: Int? = nil, fg: UInt32 = 0, bg: UInt32 = 0, ul: UInt32 = 0, attrs: UInt16 = 0,
        clusters: [UInt8]? = nil
    ) -> (String, PaneFrame.Run) {
        let cellWidth = attrs & PaneFrame.attrWide != 0 ? 2 : 1
        let cells = clusters?.count ?? text.unicodeScalars.count
        var attrs = attrs
        if clusters != nil { attrs |= PaneFrame.attrClusters }
        return (text, PaneFrame.Run(
            bytes: UInt16(text.utf8.count), cols: UInt16(cols ?? cells * cellWidth), fg: fg, bg: bg,
            ulColor: ul, attrs: attrs, link: 0, clusters: clusters))
    }

    static func row(_ index: Int64, bits: UInt8 = 0, _ parts: [(String, PaneFrame.Run)]) -> PaneFrame.Row {
        PaneFrame.Row(row: index, bits: bits, text: parts.map(\.0).joined(), runs: parts.map(\.1))
    }

    /// A FULL frame showing `rows` from stable row `top`.
    static func frame(
        cols: Int, rows: [PaneFrame.Row], top: Int64 = 0, cursor: (x: Int, row: Int64, shape: UInt8)? = nil,
        modeBits: UInt8 = 0
    ) -> PaneFrame {
        PaneFrame(
            pane: 1, seq: 1, flags: PaneFrame.frameFull, cols: UInt16(cols), rows: UInt16(rows.count), top: top,
            cursorX: UInt16(cursor?.x ?? 0), cursorRow: cursor?.row ?? top, cursorVisible: cursor != nil,
            cursorShape: cursor?.shape ?? 0, modeBits: modeBits, layoutEpoch: 1, scrollbackTop: top,
            inputSerial: 0, invalidations: [], rowsData: rows)
    }
}

extension MetalAtlasRenderer {
    /// The offscreen rendering of the current state; fails the test when there is none.
    func renderedImage(file: StaticString = #filePath, line: UInt = #line) async throws -> CGImage {
        let image = await renderImage()
        return try XCTUnwrap(image, "no offscreen image", file: file, line: line)
    }

    func renderedPixels(file: StaticString = #filePath, line: UInt = #line) async throws -> Pixels {
        Pixels(try await renderedImage(file: file, line: line))
    }
}
