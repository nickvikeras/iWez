import Foundation
import IWezRender
import XCTest

/// DESIGN §12.1 "PaneRowStore epoch and invalidation".
final class PaneRowStoreTests: XCTestCase {
    private func row(_ index: Int64, _ text: String) -> PaneFrame.Row {
        PaneFrame.Row(row: index, bits: 0, text: text, runs: [
            PaneFrame.Run(
                bytes: UInt16(text.utf8.count), cols: UInt16(text.unicodeScalars.count), fg: 0, bg: 0, ulColor: 0,
                attrs: 0, link: 0, clusters: nil),
        ])
    }

    private func frame(
        epoch: UInt32 = 1, flags: UInt8 = 0, top: Int64 = 100, rows: UInt16 = 4, scrollbackTop: Int64 = 0,
        cursor: (x: UInt16, row: Int64) = (0, 100), invalidations: [PaneFrame.RowRange] = [],
        data: [PaneFrame.Row]
    ) -> PaneFrame {
        PaneFrame(
            pane: 7, seq: 1, flags: flags, cols: 10, rows: rows, top: top, cursorX: cursor.x, cursorRow: cursor.row,
            cursorVisible: true, cursorShape: 0, modeBits: 0, layoutEpoch: epoch, scrollbackTop: scrollbackTop,
            inputSerial: 0, invalidations: invalidations, rowsData: data)
    }

    private func fullFrame(epoch: UInt32 = 1, top: Int64 = 100, prefix: String = "r") -> PaneFrame {
        frame(epoch: epoch, flags: PaneFrame.frameFull, top: top, data: (top..<(top + 4)).map { row($0, "\(prefix)\($0)") })
    }

    func testFirstFullFrameFillsTheViewport() {
        var store = PaneRowStore()
        let changes = store.apply(fullFrame())
        XCTAssertTrue(changes.epochChanged)
        XCTAssertEqual(changes.rows, [100, 101, 102, 103])
        XCTAssertEqual(store.viewport, 100..<104)
        XCTAssertEqual(store.viewportRows.map { $0?.text }, ["r100", "r101", "r102", "r103"])
        XCTAssertEqual(store.cachedRowCount, 4)
    }

    func testEpochChangeDropsEveryRow() {
        var store = PaneRowStore()
        store.apply(fullFrame())
        store.apply(frame(flags: PaneFrame.frameScrollback, data: [row(98, "old98"), row(99, "old99")]))
        XCTAssertEqual(store.cachedRowCount, 6)

        // A delta of a new epoch carrying one row: nothing of the old epoch survives.
        let changes = store.apply(frame(epoch: 2, top: 200, data: [row(201, "new")]))
        XCTAssertTrue(changes.epochChanged)
        XCTAssertEqual(changes.rows, [98, 99, 100, 101, 102, 103, 201])
        XCTAssertEqual(store.cachedRowCount, 1)
        XCTAssertEqual(store.row(201)?.text, "new")
        XCTAssertNil(store.row(100))
        XCTAssertEqual(store.layoutEpoch, 2)
    }

    func testFullFrameDropsViewportRowsItOmitsAndRowsBelowTheViewport() {
        var store = PaneRowStore()
        store.apply(frame(rows: 6, data: (100..<106).map { row($0, "a\($0)") }))
        // Same epoch, viewport now 4 rows at 100; FULL carries 100 and 102 only.
        let changes = store.apply(frame(flags: PaneFrame.frameFull, data: [row(100, "a100"), row(102, "b102")]))
        XCTAssertFalse(changes.epochChanged)
        XCTAssertEqual(changes.rows, [101, 102, 103, 104, 105])
        XCTAssertEqual(store.viewportRows.map { $0?.text }, ["a100", nil, "b102", nil])
        XCTAssertNil(store.row(104))
        XCTAssertNil(store.row(105))
    }

    func testFullFrameKeepsScrollbackAboveTheViewport() {
        var store = PaneRowStore()
        store.apply(fullFrame())
        store.apply(frame(flags: PaneFrame.frameScrollback, data: [row(99, "sb99")]))
        store.apply(fullFrame(prefix: "x"))
        XCTAssertEqual(store.row(99)?.text, "sb99")
        XCTAssertEqual(store.cachedRowCount, 5)
    }

    func testInvalidationsDropHalfOpenRanges() {
        var store = PaneRowStore()
        store.apply(fullFrame())
        store.apply(frame(flags: PaneFrame.frameScrollback, data: [row(97, "a"), row(98, "b"), row(99, "c")]))
        let changes = store.apply(frame(
            invalidations: [PaneFrame.RowRange(start: 98, end: 100), PaneFrame.RowRange(start: 102, end: 103)],
            data: [row(101, "r101")]))
        XCTAssertEqual(changes.rows, [98, 99, 102])
        XCTAssertNotNil(store.row(97))
        XCTAssertNil(store.row(98))
        XCTAssertNil(store.row(99))
        XCTAssertNotNil(store.row(100))
        XCTAssertNil(store.row(102))
        XCTAssertNotNil(store.row(103))
    }

    func testRowsCarriedWithAnInvalidationSurviveIt() {
        var store = PaneRowStore()
        store.apply(fullFrame())
        let changes = store.apply(frame(
            invalidations: [PaneFrame.RowRange(start: 100, end: 104)], data: [row(101, "fresh")]))
        XCTAssertEqual(store.viewportRows.map { $0?.text }, [nil, "fresh", nil, nil])
        XCTAssertEqual(changes.rows, [100, 101, 102, 103])
    }

    func testScrollbackMergesAboveTheViewportWithoutMovingIt() {
        var store = PaneRowStore()
        store.apply(fullFrame())
        // The reply's header describes a later viewport and cursor; neither moves, and rows at or
        // below the live top are not taken from a scrollback reply.
        let changes = store.apply(frame(
            flags: PaneFrame.frameScrollback, top: 150, cursor: (5, 152),
            data: [row(96, "s96"), row(97, "s97"), row(98, "s98"), row(99, "s99"), row(100, "stale")]))
        XCTAssertEqual(changes.rows, [96, 97, 98, 99])
        XCTAssertFalse(changes.viewportChanged)
        XCTAssertFalse(changes.cursorChanged)
        XCTAssertEqual(store.top, 100)
        XCTAssertEqual(store.cursor, PaneRowStore.Cursor(x: 0, row: 100, visible: true, shape: 0))
        XCTAssertEqual(store.row(100)?.text, "r100")
        XCTAssertEqual(store.cachedRowCount, 8)
        XCTAssertEqual(store.viewportRows.map { $0?.text }, ["r100", "r101", "r102", "r103"])
    }

    func testRowsOlderThanScrollbackTopAreDropped() {
        var store = PaneRowStore()
        store.apply(fullFrame())
        store.apply(frame(flags: PaneFrame.frameScrollback, data: [row(90, "a"), row(95, "b")]))
        let changes = store.apply(frame(scrollbackTop: 93, data: [row(92, "too old")]))
        XCTAssertEqual(changes.rows, [90])
        XCTAssertNil(store.row(92))
        XCTAssertEqual(store.cachedRowCount, 5)
    }

    func testReapplyingAFrameReportsNoRowChanges() {
        var store = PaneRowStore()
        let full = fullFrame()
        store.apply(full)
        let delta = frame(cursor: (3, 101), data: [row(101, "edited")])
        XCTAssertEqual(store.apply(delta).rows, [101])
        let again = store.apply(delta)
        XCTAssertTrue(again.isEmpty, "\(again)")
        let fullAgain = store.apply(fullFrame())
        XCTAssertEqual(fullAgain.rows, [101])
        XCTAssertTrue(fullAgain.cursorChanged)
    }

    func testViewportMoveIsReported() {
        var store = PaneRowStore()
        store.apply(fullFrame())
        let changes = store.apply(frame(top: 101, cursor: (0, 104), data: [row(104, "new line")]))
        XCTAssertTrue(changes.viewportChanged)
        XCTAssertTrue(changes.cursorChanged)
        XCTAssertEqual(store.viewportRows.map { $0?.text }, ["r101", "r102", "r103", "new line"])
        XCTAssertEqual(store.row(100)?.text, "r100", "the row that scrolled off stays as scrollback")
    }

    func testFullFrameKeepsRowsAboveTheViewportUnlessInvalidated() {
        var store = PaneRowStore()
        store.apply(fullFrame())
        store.apply(frame(flags: PaneFrame.frameScrollback, data: [row(97, "a"), row(98, "b"), row(99, "c")]))
        // A FULL frame (for example a merged one) that carries a row above its viewport and
        // invalidates another: the rest of the rows above stay.
        store.apply(frame(
            flags: PaneFrame.frameFull, top: 101, invalidations: [PaneFrame.RowRange(start: 98, end: 99)],
            data: [row(99, "c2")] + (101..<105).map { row($0, "n\($0)") }))
        XCTAssertEqual(store.row(97)?.text, "a")
        XCTAssertNil(store.row(98))
        XCTAssertEqual(store.row(99)?.text, "c2")
        XCTAssertEqual(store.row(100)?.text, "r100")
        XCTAssertEqual(store.viewportRows.map { $0?.text }, ["n101", "n102", "n103", "n104"])
    }

    func testAViewportAtTheEndOfTheRowRangeDoesNotOverflow() {
        var store = PaneRowStore()
        let top = Int64.max - 1
        store.apply(frame(flags: PaneFrame.frameFull, top: top, rows: 2, cursor: (0, top), data: [row(top, "last")]))
        XCTAssertEqual(store.viewport, top..<Int64.max)
        XCTAssertEqual(store.viewportRows.map { $0?.text }, ["last"])
    }

    func testSnapshotRoundTrip() throws {
        var store = PaneRowStore()
        store.apply(fullFrame())
        store.apply(frame(flags: PaneFrame.frameScrollback, data: [row(99, "sb")]))
        let restored = try PaneRowStore(snapshot: try store.snapshot())
        XCTAssertEqual(restored, store)
        XCTAssertEqual(restored.viewportRows.map { $0?.text }, ["r100", "r101", "r102", "r103"])
        XCTAssertEqual(restored.row(99)?.text, "sb")

        // A live frame of the same epoch after a cold start updates rows in place.
        var live = restored
        let changes = live.apply(frame(data: [row(102, "live")]))
        XCTAssertFalse(changes.epochChanged)
        XCTAssertEqual(changes.rows, [102])
    }

    /// Snapshots saved before rows had images (PaneFrame v2) stay readable, with no images; rows
    /// with images keep them through a snapshot.
    func testSnapshotsWithoutImagesDecodeAndImagesRoundTrip() throws {
        var store = PaneRowStore()
        store.apply(fullFrame())
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try store.snapshot()) as? [String: Any])
        var removedKeys = 0
        func withoutImages(_ value: Any) -> Any {
            if let object = value as? [String: Any] {
                var stripped: [String: Any] = [:]
                for (key, child) in object {
                    if key == "images" {
                        removedKeys += 1
                    } else {
                        stripped[key] = withoutImages(child)
                    }
                }
                return stripped
            }
            if let array = value as? [Any] { return array.map(withoutImages) }
            return value
        }
        let oldSnapshot = try JSONSerialization.data(withJSONObject: withoutImages(json))
        XCTAssertEqual(removedKeys, 4, "one images key per cached row")
        let restored = try PaneRowStore(snapshot: oldSnapshot)
        XCTAssertEqual(restored, store)
        XCTAssertEqual(restored.viewportRows.map { $0?.images }, [[], [], [], []])

        let placement = PaneFrame.ImagePlacement(
            column: 2, columns: 3, z: -1, image: 0xfeed_beef_0000_0001, quad: SIMD4(0, 0.25, 3, 1.25),
            texture: SIMD4(0, 0, 1, 0.5))
        var withImage = row(101, "img")
        withImage.bits |= PaneFrame.rowImages
        withImage.images = [placement]
        store.apply(frame(data: [withImage]))
        let roundTripped = try PaneRowStore(snapshot: try store.snapshot())
        XCTAssertEqual(roundTripped.row(101)?.images, [placement])
        XCTAssertEqual(roundTripped, store)
    }
}
