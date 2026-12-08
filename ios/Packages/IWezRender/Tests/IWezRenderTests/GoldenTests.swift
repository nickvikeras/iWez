import Foundation
import IWezRender
import XCTest

/// Decodes the Rust-written golden vectors (`make golden`, DESIGN §5, §12.1) and compares every
/// field with `expected.json`.
final class GoldenTests: XCTestCase {
    private static let goldenDirectory: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // IWezRenderTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // IWezRender
        .deletingLastPathComponent()  // Packages
        .deletingLastPathComponent()  // ios
        .appendingPathComponent("Tests/Golden", isDirectory: true)

    private func loadExpected() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.goldenDirectory.appendingPathComponent("expected.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testEveryVectorIsListedAndTheSetIsNotEmpty() throws {
        let expected = try loadExpected()
        XCTAssertEqual(expected["pane_frame_version"] as? Int, Int(PaneFrame.paneFrameVersion))
        let valid = try XCTUnwrap(expected["valid"] as? [[String: Any]])
        let invalid = try XCTUnwrap(expected["invalid"] as? [[String: Any]])
        XCTAssertFalse(valid.isEmpty, "no valid golden vectors in \(Self.goldenDirectory.path)")
        XCTAssertFalse(invalid.isEmpty, "no invalid golden vectors in \(Self.goldenDirectory.path)")
        let listed = Set((valid + invalid).compactMap { $0["file"] as? String })
        let onDisk = Set(try FileManager.default.contentsOfDirectory(atPath: Self.goldenDirectory.path)
            .filter { $0.hasSuffix(".bin") })
        XCTAssertEqual(listed, onDisk)
    }

    func testValidVectorsDecodeToExpectedFields() throws {
        let valid = try XCTUnwrap(try loadExpected()["valid"] as? [[String: Any]])
        XCTAssertFalse(valid.isEmpty)
        for entry in valid {
            let file = try XCTUnwrap(entry["file"] as? String)
            let bytes = try Data(contentsOf: Self.goldenDirectory.appendingPathComponent(file))
            XCTAssertEqual(bytes.count, entry["size"] as? Int, file)
            let frame: PaneFrame
            do {
                frame = try PaneFrame(decoding: bytes)
            } catch {
                XCTFail("\(file): \(error)")
                continue
            }
            try compare(frame, try XCTUnwrap(entry["frame"] as? [String: Any]), file: file)
        }
    }

    func testInvalidVectorsFailWithTheExpectedKind() throws {
        let invalid = try XCTUnwrap(try loadExpected()["invalid"] as? [[String: Any]])
        XCTAssertFalse(invalid.isEmpty)
        for entry in invalid {
            let file = try XCTUnwrap(entry["file"] as? String)
            let kind = try XCTUnwrap(entry["error"] as? String)
            let reason = entry["reason"] as? String ?? ""
            let bytes = try Data(contentsOf: Self.goldenDirectory.appendingPathComponent(file))
            do {
                let frame = try PaneFrame(decoding: bytes)
                XCTFail("\(file) decoded but should fail (\(kind): \(reason)): \(frame)")
            } catch .truncated {
                XCTAssertEqual(kind, "truncated", "\(file): Rust says \(kind): \(reason)")
            } catch .invalid(let swiftReason) {
                XCTAssertEqual(kind, "invalid", "\(file): Rust says \(kind): \(reason); Swift: \(swiftReason)")
            }
        }
    }

    // MARK: Field comparison

    private func compare(_ frame: PaneFrame, _ json: [String: Any], file: String) throws {
        XCTAssertEqual(frame.pane, try u64(json["pane"]), "\(file) pane")
        XCTAssertEqual(Int(frame.seq), json["seq"] as? Int, "\(file) seq")
        XCTAssertEqual(Int(frame.flags), json["flags"] as? Int, "\(file) flags")
        XCTAssertEqual(Int(frame.cols), json["cols"] as? Int, "\(file) cols")
        XCTAssertEqual(Int(frame.rows), json["rows"] as? Int, "\(file) rows")
        XCTAssertEqual(frame.top, try i64(json["top"]), "\(file) top")
        XCTAssertEqual(Int(frame.cursorX), json["cursor_x"] as? Int, "\(file) cursor_x")
        XCTAssertEqual(frame.cursorRow, try i64(json["cursor_row"]), "\(file) cursor_row")
        XCTAssertEqual(frame.cursorVisible, json["cursor_visible"] as? Bool, "\(file) cursor_visible")
        XCTAssertEqual(Int(frame.cursorShape), json["cursor_shape"] as? Int, "\(file) cursor_shape")
        XCTAssertEqual(Int(frame.modeBits), json["mode_bits"] as? Int, "\(file) mode_bits")
        XCTAssertEqual(Int(frame.layoutEpoch), json["layout_epoch"] as? Int, "\(file) layout_epoch")
        XCTAssertEqual(frame.scrollbackTop, try i64(json["scrollback_top"]), "\(file) scrollback_top")
        XCTAssertEqual(frame.inputSerial, try u64(json["input_serial"]), "\(file) input_serial")

        let invalidations = try XCTUnwrap(json["invalidations"] as? [[String: Any]], file)
        XCTAssertEqual(frame.invalidations.count, invalidations.count, "\(file) invalidations")
        for (range, expected) in zip(frame.invalidations, invalidations) {
            XCTAssertEqual(range.start, try i64(expected["start"]), "\(file) invalidation start")
            XCTAssertEqual(range.end, try i64(expected["end"]), "\(file) invalidation end")
        }

        let rows = try XCTUnwrap(json["rows_data"] as? [[String: Any]], file)
        XCTAssertEqual(frame.rowsData.count, rows.count, "\(file) rows_data")
        for (row, expected) in zip(frame.rowsData, rows) {
            try compare(row, expected, file: "\(file) row \(row.row)")
        }
    }

    private func compare(_ row: PaneFrame.Row, _ json: [String: Any], file: String) throws {
        XCTAssertEqual(row.row, try i64(json["row"]), "\(file) row")
        XCTAssertEqual(Int(row.bits), json["bits"] as? Int, "\(file) bits")
        XCTAssertEqual(row.text, json["text"] as? String, "\(file) text")
        XCTAssertEqual(row.text.utf8.count, json["text_len"] as? Int, "\(file) text_len")
        let runs = try XCTUnwrap(json["runs"] as? [[String: Any]], file)
        XCTAssertEqual(row.runs.count, runs.count, "\(file) runs")
        let cells = row.cells()
        for (index, (run, expected)) in zip(row.runs, runs).enumerated() {
            let where_ = "\(file) run \(index)"
            XCTAssertEqual(Int(run.bytes), expected["bytes"] as? Int, "\(where_) bytes")
            XCTAssertEqual(Int(run.cols), expected["cols"] as? Int, "\(where_) cols")
            XCTAssertEqual(Int(run.fg), expected["fg"] as? Int, "\(where_) fg")
            XCTAssertEqual(Int(run.bg), expected["bg"] as? Int, "\(where_) bg")
            XCTAssertEqual(Int(run.ulColor), expected["ul_color"] as? Int, "\(where_) ul_color")
            XCTAssertEqual(Int(run.attrs), expected["attrs"] as? Int, "\(where_) attrs")
            XCTAssertEqual(Int(run.link), expected["link"] as? Int, "\(where_) link")
            if expected["clusters"] is NSNull {
                XCTAssertNil(run.clusters, "\(where_) clusters")
            } else {
                let clusters = try XCTUnwrap(expected["clusters"] as? [Int], "\(where_) clusters")
                XCTAssertEqual(run.clusters?.map(Int.init), clusters, "\(where_) clusters")
            }
            let expectedCells = try XCTUnwrap(expected["cells"] as? [String], "\(where_) cells")
            XCTAssertEqual(cells.filter { $0.runIndex == index }.map { String($0.text) }, expectedCells, "\(where_) cells")

            let style = try XCTUnwrap(expected["style"] as? [String: Any], "\(where_) style")
            XCTAssertEqual(run.isBold, style["bold"] as? Bool, "\(where_) bold")
            XCTAssertEqual(run.isDim, style["dim"] as? Bool, "\(where_) dim")
            XCTAssertEqual(run.isItalic, style["italic"] as? Bool, "\(where_) italic")
            XCTAssertEqual(run.isReverse, style["reverse"] as? Bool, "\(where_) reverse")
            XCTAssertEqual(run.isStrike, style["strike"] as? Bool, "\(where_) strike")
            XCTAssertEqual(run.isInvisible, style["invisible"] as? Bool, "\(where_) invisible")
            XCTAssertEqual(run.isOverline, style["overline"] as? Bool, "\(where_) overline")
            XCTAssertEqual(run.isWide, style["wide"] as? Bool, "\(where_) wide")
            XCTAssertEqual(run.clusters != nil, style["clusters"] as? Bool, "\(where_) clusters flag")
            XCTAssertEqual(Int(run.underline.rawValue), style["underline"] as? Int, "\(where_) underline")
            XCTAssertEqual(Int(run.blink.rawValue), style["blink"] as? Int, "\(where_) blink")

            XCTAssertEqual(TerminalColor(tag: run.fg), try color(expected["fg_color"]), "\(where_) fg_color")
            XCTAssertEqual(TerminalColor(tag: run.bg), try color(expected["bg_color"]), "\(where_) bg_color")
            XCTAssertEqual(TerminalColor(tag: run.ulColor), try color(expected["ul_color_decoded"]), "\(where_) ul_color")
        }

        let images = try XCTUnwrap(json["images"] as? [[String: Any]], "\(file) images")
        XCTAssertEqual(row.images.count, images.count, "\(file) images")
        for (index, (image, expected)) in zip(row.images, images).enumerated() {
            let where_ = "\(file) image \(index)"
            XCTAssertEqual(Int(image.column), expected["col"] as? Int, "\(where_) col")
            XCTAssertEqual(Int(image.columns), expected["cols"] as? Int, "\(where_) cols")
            XCTAssertEqual(Int(image.z), expected["z"] as? Int, "\(where_) z")
            XCTAssertEqual(image.image, try u64(expected["image"]), "\(where_) image")
            XCTAssertEqual(image.quad, try floats(expected["quad"]), "\(where_) quad")
            XCTAssertEqual(image.texture, try floats(expected["tex"]), "\(where_) tex")
        }
    }

    /// A JSON array of four numbers, each an `f32` as Rust writes it (its shortest round-trip form).
    private func floats(_ value: Any?) throws -> SIMD4<Float> {
        let numbers = try XCTUnwrap(value as? [Double], "expected four numbers, got \(String(describing: value))")
        XCTAssertEqual(numbers.count, 4, "expected four numbers, got \(numbers)")
        guard numbers.count == 4 else { return SIMD4(repeating: .nan) }
        return SIMD4(Float(numbers[0]), Float(numbers[1]), Float(numbers[2]), Float(numbers[3]))
    }

    private func color(_ value: Any?) throws -> TerminalColor {
        let json = try XCTUnwrap(value as? [String: Any])
        switch json["kind"] as? String {
        case "default": return .default
        case "index": return .index(UInt8(try XCTUnwrap(json["index"] as? Int)))
        case "rgb":
            return .rgb(
                UInt8(try XCTUnwrap(json["r"] as? Int)), UInt8(try XCTUnwrap(json["g"] as? Int)),
                UInt8(try XCTUnwrap(json["b"] as? Int)))
        default:
            XCTFail("unknown color kind in \(json)")
            return .default
        }
    }

    private func i64(_ value: Any?) throws -> Int64 {
        try XCTUnwrap((value as? String).flatMap { Int64($0) }, "expected an i64 string, got \(String(describing: value))")
    }

    private func u64(_ value: Any?) throws -> UInt64 {
        try XCTUnwrap((value as? String).flatMap { UInt64($0) }, "expected a u64 string, got \(String(describing: value))")
    }
}
