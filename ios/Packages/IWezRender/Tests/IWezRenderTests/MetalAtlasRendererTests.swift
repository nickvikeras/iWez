import CoreGraphics
@testable import IWezRender
import XCTest

@MainActor
final class MetalAtlasRendererTests: XCTestCase {
    private let palette = TerminalPalette.default

    private func row(_ index: Int64, _ text: String) -> PaneFrame.Row {
        TestRows.row(index, [TestRows.run(text)])
    }

    private func frame(
        flags: UInt8 = 0, top: Int64 = 100, cursor: (UInt16, Int64) = (2, 101), modeBits: UInt8 = 0,
        data: [PaneFrame.Row]
    ) -> PaneFrame {
        PaneFrame(
            pane: 1, seq: 1, flags: flags, cols: 20, rows: 4, top: top, cursorX: cursor.0, cursorRow: cursor.1,
            cursorVisible: true, cursorShape: 2, modeBits: modeBits, layoutEpoch: 1, scrollbackTop: 90, inputSerial: 0,
            invalidations: [], rowsData: data)
    }

    private func start() async -> (MetalAtlasRenderer, PaneRowStore) {
        let renderer = MetalAtlasRenderer(fontSize: 12, displayScale: 2)
        renderer.overscanRows = 2
        var store = PaneRowStore()
        let changes = store.apply(frame(flags: PaneFrame.frameFull, data: (100..<104).map { row($0, "line \($0)") }))
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        return (renderer, store)
    }

    private static var everything: PaneRowStore.Changes {
        var changes = PaneRowStore.Changes()
        changes.epochChanged = true
        return changes
    }

    /// The Metal rendering matches the CoreText reference drawing of the same state.
    private func assertShowsReference(
        _ renderer: MetalAtlasRenderer, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let metal = try await renderer.renderedImage()
        let reference = try XCTUnwrap(
            ReferenceRowDrawer(fontSize: renderer.fontSize, scale: renderer.displayScale)
                .image(of: renderer.store, displayTop: renderer.displayTop, palette: renderer.palette),
            file: file, line: line)
        let m = renderer.metrics
        try assertCellsMatch(
            metal, reference, cellWidth: Int(m.cellWidth * m.scale), cellHeight: Int(m.cellHeight * m.scale),
            name: "renderer-\(name.filter { $0.isLetter || $0.isNumber })-\(line)", file: file, line: line)
    }

    func testFullFrameBuildsEveryRowAndDrawsTheCursor() async throws {
        let (renderer, _) = await start()
        let m = renderer.metrics
        XCTAssertEqual(renderer.contentSize, CGSize(width: 20 * m.cellWidth, height: 4 * m.cellHeight))
        XCTAssertEqual(renderer.layer.bounds.size, renderer.contentSize)
        XCTAssertEqual(renderer.metalLayerForTesting.drawableSize,
                       CGSize(width: 20 * m.cellWidth * 2, height: 4 * m.cellHeight * 2))
        XCTAssertEqual(Set(renderer.rowBuildSerials.keys), [100, 101, 102, 103],
                       "only rows the store holds are built (the overscan's rows 98 and 99 were never received)")
        XCTAssertNotNil(renderer.cursorBuildSerial)
        let pixels = try await renderer.renderedPixels()
        XCTAssertEqual(
            pixels.rgb(Int(2.5 * m.cellWidth * 2), Int(m.cellHeight * 2) + 1), palette.cursorBg,
            "block cursor at column 2 of row 101")
        try await assertShowsReference(renderer)
    }

    func testOnlyChangedRowsAreRebuilt() async throws {
        var (renderer, store) = await start()
        let before = renderer.rowBuildSerials
        let cursorBefore = renderer.cursorBuildSerial
        let changes = store.apply(frame(data: [row(102, "edited")]))
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        let after = renderer.rowBuildSerials
        XCTAssertEqual(after[100], before[100])
        XCTAssertEqual(after[101], before[101])
        XCTAssertNotEqual(after[102], before[102])
        XCTAssertEqual(after[103], before[103])
        XCTAssertEqual(renderer.cursorBuildSerial, cursorBefore, "the cursor's row did not change")
        try await assertShowsReference(renderer)
    }

    func testLiveScrollBuildsOnlyTheNewRowAndTheCursorFollowsItsRow() async throws {
        var (renderer, store) = await start()
        let before = renderer.rowBuildSerials
        let changes = store.apply(frame(top: 101, cursor: (0, 104), data: [row(104, "new")]))
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        let after = renderer.rowBuildSerials
        for stableRow: Int64 in 100...103 { XCTAssertEqual(after[stableRow], before[stableRow], "row \(stableRow)") }
        XCTAssertNotNil(after[104])
        XCTAssertEqual(renderer.displayTop, 101)
        let m = renderer.metrics
        let pixels = try await renderer.renderedPixels()
        XCTAssertEqual(pixels.rgb(Int(0.5 * m.cellWidth * 2), Int(3 * m.cellHeight * 2) + 1), palette.cursorBg,
                       "the cursor is drawn with row 104, the bottom row")
        try await assertShowsReference(renderer)
    }

    func testCursorMoveRebuildsOnlyTheCursor() async throws {
        var (renderer, store) = await start()
        let before = renderer.rowBuildSerials
        let cursorBefore = renderer.cursorBuildSerial
        let changes = store.apply(frame(cursor: (5, 103), data: []))
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        XCTAssertEqual(renderer.rowBuildSerials, before)
        XCTAssertNotEqual(renderer.cursorBuildSerial, cursorBefore)
        try await assertShowsReference(renderer)
    }

    func testPureScrollRebuildsNothing() async throws {
        var (renderer, store) = await start()
        let changes = store.apply(frame(flags: PaneFrame.frameScrollback, data: (94..<100).map { row($0, "old \($0)") }))
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        XCTAssertEqual(Set(renderer.rowBuildSerials.keys), [98, 99, 100, 101, 102, 103], "overscan builds 2 rows above")
        XCTAssertEqual(renderer.maxScrollOffset, 10)

        let built = renderer.rowBuildSerials
        renderer.setScrollOffset(rows: 2)
        await renderer.drawn()
        XCTAssertEqual(renderer.displayTop, 98)
        for (stableRow, serial) in built { XCTAssertEqual(renderer.rowBuildSerials[stableRow], serial, "row \(stableRow)") }
        XCTAssertEqual(Set(renderer.rowBuildSerials.keys), [96, 97, 98, 99, 100, 101, 102, 103],
                       "rows entering the overscan are built once")
        let m = renderer.metrics
        let pixels = try await renderer.renderedPixels()
        XCTAssertEqual(pixels.rgb(Int(2.5 * m.cellWidth * 2), Int(3 * m.cellHeight * 2) + 1), palette.cursorBg,
                       "row 101 is now the bottom row")
        try await assertShowsReference(renderer)

        renderer.setScrollOffset(rows: 99)
        XCTAssertEqual(renderer.scrollOffsetRows, 10)
        await renderer.drawn()
        try await assertShowsReference(renderer)
    }

    func testGestureScalesThenRebuildsOnceAtTheNewSize() async throws {
        let (renderer, _) = await start()
        let before = renderer.rowBuildSerials
        renderer.setGestureScale(1.5)
        XCTAssertEqual(renderer.layer.affineTransform(), CGAffineTransform(scaleX: 1.5, y: 1.5))
        await renderer.drawn()
        XCTAssertEqual(renderer.rowBuildSerials, before, "no rebuild during the gesture")
        let frames = renderer.framesDrawn
        renderer.endGesture()
        XCTAssertEqual(renderer.fontSize, 18)
        await renderer.drawn()
        XCTAssertEqual(renderer.framesDrawn, frames + 1, "one frame, at the new size")
        XCTAssertEqual(renderer.layer.affineTransform(), .identity)
        XCTAssertEqual(renderer.layer.bounds.size, renderer.contentSize)
        XCTAssertEqual(renderer.metalLayerForTesting.drawableSize,
                       CGSize(width: renderer.contentSize.width * 2, height: renderer.contentSize.height * 2))
        let after = renderer.rowBuildSerials
        XCTAssertEqual(Set(after.keys), [100, 101, 102, 103])
        for (stableRow, serial) in after { XCTAssertNotEqual(serial, before[stableRow], "row \(stableRow)") }
        XCTAssertEqual(renderer.atlasForTesting?.rasterizer.metrics, renderer.metrics, "an atlas at the new size")
        try await assertShowsReference(renderer)
    }

    func testEpochPaletteAndFontChangesRebuildEveryRow() async throws {
        var (renderer, store) = await start()
        func assertAllRebuilt(_ what: String, since before: [Int64: Int]) {
            let after = renderer.rowBuildSerials
            XCTAssertFalse(after.isEmpty, what)
            for (stableRow, serial) in after where before[stableRow] != nil {
                XCTAssertNotEqual(serial, before[stableRow], "\(what): row \(stableRow)")
            }
        }

        var before = renderer.rowBuildSerials
        renderer.setPalette(TerminalPalette(
            fg: 0x00ff00, bg: 0x000040, cursorFg: 0, cursorBg: 0xff00ff, cursorBorder: 0, selectionFg: 0,
            selectionBg: 0, colors: []))
        await renderer.drawn()
        assertAllRebuilt("palette", since: before)
        try await assertShowsReference(renderer)

        before = renderer.rowBuildSerials
        renderer.setFont(size: 15, displayScale: 2)
        await renderer.drawn()
        assertAllRebuilt("font", since: before)
        try await assertShowsReference(renderer)

        var next = frame(flags: PaneFrame.frameFull, top: 500, cursor: (0, 500), data: (500..<504).map { row($0, "e2 \($0)") })
        next.layoutEpoch = 2
        let changes = store.apply(next)
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        XCTAssertEqual(Set(renderer.rowBuildSerials.keys), [500, 501, 502, 503])
        try await assertShowsReference(renderer)
    }

    func testDrawnReturnsOnceTheGPUCompleted() async {
        var (renderer, store) = await start()
        XCTAssertEqual(renderer.pendingWork.framePending, false)
        XCTAssertEqual(renderer.pendingWork.framesInFlight, 0)
        let framesBefore = renderer.framesDrawn
        // A main-queue block enqueued while the frame is encoded runs after its commit and before
        // its GPU completion reaches the main queue (the main queue is first in, first out).
        let encoded = EncodedFrameState()
        renderer.acquireDrawable = { [unowned renderer] layer in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    encoded.framesInFlight = renderer.pendingWork.framesInFlight
                    encoded.framesDrawn = renderer.framesDrawn
                }
            }
            return layer.nextDrawable()
        }
        let changes = store.apply(frame(data: [row(101, "again")]))
        renderer.update(store: store, changes: changes)
        XCTAssertTrue(renderer.pendingWork.framePending)
        await renderer.drawn()
        XCTAssertEqual(encoded.framesInFlight, 1, "the frame was committed")
        XCTAssertEqual(encoded.framesDrawn, framesBefore, "a frame counts once it completed on the GPU")
        XCTAssertEqual(renderer.pendingWork.framePending, false)
        XCTAssertEqual(renderer.pendingWork.framesInFlight, 0)
        XCTAssertEqual(renderer.framesDrawn, framesBefore + 1)
        await renderer.drawn()  // Nothing pending: returns at once.
    }

    /// TerminalPaneView.show updates the store, then sets the scroll offset in the same turn: a
    /// row changed there while the offset moves it out of the built window is drawn with its
    /// new content when it comes back.
    func testARowChangedWhileScrolledAwayIsRebuiltWhenItReturns() async throws {
        var (renderer, store) = await start()
        var changes = store.apply(frame(flags: PaneFrame.frameScrollback, data: (94..<100).map { row($0, "old \($0)") }))
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        let before = renderer.rowBuildSerials

        changes = store.apply(frame(data: [row(103, "edited while away")]))
        renderer.update(store: store, changes: changes)
        renderer.setScrollOffset(rows: 8)
        await renderer.drawn()
        XCTAssertEqual(renderer.displayTop, 92)
        XCTAssertNil(renderer.rowBuildSerials[103], "row 103 is outside the built window")

        renderer.setScrollOffset(rows: 0)
        await renderer.drawn()
        XCTAssertNotNil(renderer.rowBuildSerials[103])
        XCTAssertNotEqual(renderer.rowBuildSerials[103], before[103])
        try await assertShowsReference(renderer)
    }

    /// The same, scrolling by less than the overscan: the changed row leaves the screen but stays
    /// in the built window, so only `update` dropping its buffer keeps its old content from
    /// coming back.
    func testARowChangedWhileScrolledJustOffScreenIsDrawnWithItsNewContentWhenItReturns() async throws {
        var (renderer, store) = await start()
        var changes = store.apply(frame(flags: PaneFrame.frameScrollback, data: (94..<100).map { row($0, "old \($0)") }))
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        let before = renderer.rowBuildSerials

        changes = store.apply(frame(data: [row(103, "edited while away")]))
        renderer.update(store: store, changes: changes)
        renderer.setScrollOffset(rows: 1)
        await renderer.drawn()
        XCTAssertEqual(renderer.displayTop, 99, "row 103 is below the screen, in the overscan")
        XCTAssertNotEqual(renderer.rowBuildSerials[103], before[103], "rebuilt with its new content")

        renderer.setScrollOffset(rows: 0)
        await renderer.drawn()
        try await assertShowsReference(renderer)
    }

    /// Only `MODE_REVERSE_VIDEO` changes colors: `MODE_MOUSE_GRABBED` rebuilds nothing and keeps
    /// the scroll offset; reverse video rebuilds every row, also keeping the scroll offset.
    func testMouseGrabbedRebuildsNothingAndReverseVideoRecolorsWithoutScrolling() async throws {
        var (renderer, store) = await start()
        var changes = store.apply(frame(flags: PaneFrame.frameScrollback, data: (94..<100).map { row($0, "old \($0)") }))
        renderer.update(store: store, changes: changes)
        renderer.setScrollOffset(rows: 3)
        await renderer.drawn()
        let rows = renderer.rowBuildSerials
        let cursor = renderer.cursorBuildSerial

        changes = store.apply(frame(modeBits: PaneFrame.modeMouseGrabbed, data: []))
        XCTAssertTrue(changes.modesChanged)
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        XCTAssertEqual(renderer.scrollOffsetRows, 3)
        XCTAssertEqual(renderer.rowBuildSerials, rows)
        XCTAssertEqual(renderer.cursorBuildSerial, cursor)

        changes = store.apply(frame(modeBits: PaneFrame.modeMouseGrabbed | PaneFrame.modeReverseVideo, data: []))
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        XCTAssertEqual(renderer.scrollOffsetRows, 3)
        for (stableRow, serial) in renderer.rowBuildSerials {
            XCTAssertNotEqual(serial, rows[stableRow], "row \(stableRow) is recolored")
        }
        try await assertShowsReference(renderer)
    }

    // MARK: Drawn region (§6.5)

    /// A renderer showing a dense synthetic pane, with `visible` set before its first frame.
    private func synthetic(cols: Int, rows: Int, fontSize: CGFloat, visible: CGRect? = nil) async -> MetalAtlasRenderer {
        let renderer = MetalAtlasRenderer(fontSize: fontSize, displayScale: 2)
        if let visible { renderer.setVisibleRect(visible) }
        let (store, changes) = SyntheticPane.store(cols: cols, rows: rows, scrollbackRows: 0)
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        return renderer
    }

    /// The region a visible rect draws, in points: grown by the margin, within the content.
    private func expectedRegion(_ visible: CGRect, in renderer: MetalAtlasRenderer) -> CGRect {
        let scale = renderer.displayScale
        let margin = (MetalAtlasRenderer.visibleMargin * scale).rounded(.up)
        let minX = (visible.minX * scale).rounded(.down) - margin
        let minY = (visible.minY * scale).rounded(.down) - margin
        let maxX = (visible.maxX * scale).rounded(.up) + margin
        let maxY = (visible.maxY * scale).rounded(.up) + margin
        let content = CGRect(x: 0, y: 0, width: renderer.contentSize.width * scale, height: renderer.contentSize.height * scale)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            .intersection(content)
            .applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
    }

    func testAVisibleRectDrawsExactlyThatPartOfTheContent() async throws {
        let renderer = await synthetic(cols: 80, rows: 24, fontSize: 12)
        let full = try await renderer.renderedPixels()
        let visible = CGRect(x: 150.3, y: 60.7, width: 200, height: 120)
        renderer.setVisibleRect(visible)
        await renderer.drawn()

        let region = expectedRegion(visible, in: renderer)
        XCTAssertEqual(renderer.layer.frame, region, "the layer covers the drawn region, in content coordinates")
        XCTAssertEqual(renderer.metalLayerForTesting.drawableSize,
                       CGSize(width: region.width * 2, height: region.height * 2), "1:1 device pixels")

        let image = await renderer.renderImage(drawnRegion: true)
        let drawn = Pixels(try XCTUnwrap(image))
        XCTAssertEqual(drawn.width, Int(region.width * 2))
        XCTAssertEqual(drawn.height, Int(region.height * 2))
        let originX = Int(region.minX * 2), originY = Int(region.minY * 2)
        var worst = 0
        for y in 0..<drawn.height {
            for x in 0..<drawn.width {
                let a = drawn.rgb(x, y), b = full.rgb(originX + x, originY + y)
                for shift: UInt32 in [0, 8, 16] {
                    worst = max(worst, abs(Int(a >> shift & 0xff) - Int(b >> shift & 0xff)))
                }
            }
        }
        XCTAssertLessThanOrEqual(worst, 2, "the region matches the same part of the whole-content rendering")
    }

    /// A steady pan (4 pt per refresh, 480 pt/s at 120 Hz): the region on screen always still
    /// covers the view when the pan moves it, so no undrawn strip shows before the next frame;
    /// new regions are drawn only every few steps, and no row is rebuilt.
    func testAPanAlwaysShowsDrawnContentAndRedrawsOnlyNearTheMarginsEdge() async throws {
        let renderer = await synthetic(cols: 80, rows: 24, fontSize: 12)
        var visible = CGRect(x: 40, y: 40, width: 200, height: 120)
        renderer.setVisibleRect(visible)
        await renderer.drawn()
        let frames = renderer.framesDrawn
        let rows = renderer.rowBuildSerials

        let steps = 60
        for step in 0..<steps {
            visible.origin.x += 4
            if step % 3 == 0 { visible.origin.y += 1 }
            renderer.setVisibleRect(visible)
            XCTAssertTrue(renderer.layer.frame.contains(visible), "step \(step): drawn content covers the view")
            await renderer.drawn()
            XCTAssertTrue(renderer.layer.frame.contains(visible), "step \(step)")
        }
        let redraws = renderer.framesDrawn - frames
        XCTAssertGreaterThan(redraws, 0)
        XCTAssertLessThanOrEqual(redraws, steps / 3, "a pan within the margin draws nothing")
        XCTAssertEqual(renderer.rowBuildSerials, rows, "a pan changes the origin uniform only")
    }

    /// The first steps of a pinch zooming out keep the full-resolution frame while it still
    /// covers what the view shows.
    func testASlightPinchOutDrawsNoFrame() async throws {
        let renderer = await synthetic(cols: 80, rows: 24, fontSize: 12)
        let visible = CGRect(x: 100, y: 40, width: 200, height: 120)
        renderer.setVisibleRect(visible)
        await renderer.drawn()
        let frames = renderer.framesDrawn

        let zoom: CGFloat = 0.9
        renderer.setGestureScale(zoom)
        renderer.setVisibleRect(CGRect(
            x: visible.midX - visible.width / 2 / zoom, y: visible.midY - visible.height / 2 / zoom,
            width: visible.width / zoom, height: visible.height / zoom))
        XCTAssertFalse(renderer.pendingWork.framePending)
        await renderer.drawn()
        XCTAssertEqual(renderer.framesDrawn, frames)
        XCTAssertEqual(renderer.shownRegionForTesting?.resolution, 1)
    }

    /// The review's case (§6.5): a 160×55 pane at the 48 pt zoom limit on an iPad-sized view
    /// needed a 9280×6325 drawable for the whole grid; the drawable stays near the view's size.
    func testTheDrawableStaysViewSizedAtAnyZoomAndWidePanesAreNotClamped() async throws {
        let viewSize = CGSize(width: 1210, height: 834)
        let margin = MetalAtlasRenderer.visibleMargin
        func assertBounded(_ renderer: MetalAtlasRenderer, file: StaticString = #filePath, line: UInt = #line) {
            let drawable = renderer.metalLayerForTesting.drawableSize
            XCTAssertLessThanOrEqual(drawable.width, (viewSize.width + 4 * margin) * 2, file: file, line: line)
            XCTAssertLessThanOrEqual(drawable.height, (viewSize.height + 4 * margin) * 2, file: file, line: line)
        }

        let visible = CGRect(origin: CGPoint(x: 1000, y: 700), size: viewSize)
        let renderer = await synthetic(cols: 160, rows: 55, fontSize: 48, visible: visible)
        let content = renderer.contentSize
        XCTAssertGreaterThan(content.width, 3 * viewSize.width, "the whole grid is several screens wide")
        XCTAssertEqual(renderer.metalLayerForTesting.drawableSize,
                       CGSize(width: (viewSize.width + 2 * margin) * 2, height: (viewSize.height + 2 * margin) * 2))
        assertBounded(renderer)

        // Pinching out to a quarter: the view shows 4× the content, drawn at a quarter resolution.
        let focal = CGPoint(x: visible.midX, y: visible.midY)
        let zoom: CGFloat = 0.25
        renderer.setGestureScale(zoom)
        let zoomedOut = CGRect(
            x: focal.x - viewSize.width / 2 / zoom, y: focal.y - viewSize.height / 2 / zoom,
            width: viewSize.width / zoom, height: viewSize.height / zoom)
        renderer.setVisibleRect(zoomedOut)
        await renderer.drawn()
        let shown = try XCTUnwrap(renderer.shownRegionForTesting)
        XCTAssertEqual(shown.resolution, 0.25)
        XCTAssertTrue(shown.rect.contains(zoomedOut.intersection(CGRect(origin: .zero, size: content))))
        XCTAssertEqual(renderer.layer.frame.origin.x, shown.rect.minX * zoom, accuracy: 0.001,
                       "the layer scales about the content's origin")
        XCTAssertEqual(renderer.layer.frame.width, shown.rect.width * zoom, accuracy: 0.001)
        assertBounded(renderer)

        renderer.endGesture()
        XCTAssertEqual(renderer.fontSize, 12)
        renderer.setVisibleRect(CGRect(origin: CGPoint(x: zoomedOut.minX * zoom, y: zoomedOut.minY * zoom), size: viewSize))
        await renderer.drawn()
        XCTAssertEqual(renderer.layer.affineTransform(), .identity)
        XCTAssertEqual(renderer.shownRegionForTesting?.resolution, 1)
        assertBounded(renderer)

        // 300 columns at 48 pt are wider than a 16384-pixel texture; the visible part is not.
        let wideContent = CellMetrics(fontSize: 48, scale: 2).contentSize(columns: 300, rows: 20)
        XCTAssertGreaterThan(wideContent.width * 2, CGFloat(MetalContext.maxTextureSide))
        let wide = await synthetic(cols: 300, rows: 20, fontSize: 48, visible: CGRect(
            origin: CGPoint(x: wideContent.width - viewSize.width, y: 0), size: viewSize))
        XCTAssertEqual(wide.metalLayerForTesting.drawableSize.width, wide.layer.bounds.width * 2,
                       "1:1 device pixels, no clamping")
        XCTAssertEqual(wide.metalLayerForTesting.drawableSize.width, (viewSize.width + margin) * 2)
        assertBounded(wide)
    }

    /// Finding 3 (§6.2): without a drawable the frame stays pending and the layer keeps its
    /// geometry; the next refresh retries and draws.
    func testAFrameWithoutADrawableStaysPendingAndRetries() async throws {
        let (renderer, _) = await start()
        let frames = renderer.framesDrawn
        let oldBounds = renderer.layer.bounds
        var attempts = 0
        renderer.acquireDrawable = { [weak renderer] layer in
            attempts += 1
            guard attempts > 2 else {
                XCTAssertEqual(layer.bounds, oldBounds, "no geometry change before a drawable")
                XCTAssertEqual(renderer?.pendingWork.framePending, true)
                return nil
            }
            return layer.nextDrawable()
        }
        let visible = CGRect(x: 0, y: 0, width: 10, height: 5)
        renderer.setVisibleRect(visible)
        await renderer.drawn()
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(renderer.framesDrawn, frames + 1)
        XCTAssertEqual(renderer.layer.frame, expectedRegion(visible, in: renderer))
        XCTAssertNotEqual(renderer.layer.bounds, oldBounds)
    }

    func testAFontChangeRasterizesItsGlyphsOffTheMainThread() async throws {
        let (renderer, _) = await start()
        // 17.25 pt: a size no other test uses, so its shared atlas starts empty.
        renderer.setFont(size: 17.25, displayScale: 2)
        await renderer.drawn()
        let atlas = try XCTUnwrap(renderer.atlasForTesting)
        XCTAssertEqual(atlas.rasterizer.metrics.fontSize, 17.25)
        XCTAssertGreaterThan(atlas.entryCount, 0)
        XCTAssertEqual(atlas.mainThreadRasterizations, 0)
        XCTAssertEqual(Set(renderer.rowBuildSerials.keys), [100, 101, 102, 103])
        XCTAssertEqual(renderer.metalLayerForTesting.drawableSize,
                       CGSize(width: renderer.contentSize.width * 2, height: renderer.contentSize.height * 2))
        try await assertShowsReference(renderer)
        XCTAssertEqual(atlas.mainThreadRasterizations, 0)
    }

    /// Review finding (§6.5, §6.2): font changes landing while the previous size's glyphs load
    /// (a pinch end, Cmd+= repeating, a fit-width re-layout) still end with every glyph drawn.
    func testFontChangesDuringGlyphLoadsStillDrawEveryGlyph() async throws {
        let (renderer, _) = await start()
        let started = renderer.glyphLoadsForTesting.started
        // Sizes no other test uses, so each shared atlas starts empty. Each later size lands
        // while the glyphs of the one before it load, so the pending frame loads three times.
        renderer.glyphLoadStarted = { [unowned renderer] load in
            switch load - started {
            case 1: renderer.setFont(size: 15.25, displayScale: 2)
            case 2: renderer.setFont(size: 15.75, displayScale: 2)
            default: break
            }
        }
        renderer.setFont(size: 14.75, displayScale: 2)
        await renderer.drawn()
        renderer.glyphLoadStarted = nil
        XCTAssertEqual(renderer.fontSize, 15.75)
        XCTAssertGreaterThanOrEqual(renderer.glyphLoadsForTesting.started - started, 2)
        try await assertShowsReference(renderer)
    }

    /// Review finding (§6.5, §6.2): output needing new glyphs that arrives during each of a
    /// frame's glyph loads makes the frame draw without some of them; those rows are rebuilt and
    /// drawn once their glyphs are in.
    func testRowsDrawnWithoutGlyphsAreRepairedOnceTheGlyphsLoad() async throws {
        var (renderer, store) = await start()
        let started = renderer.glyphLoadsForTesting.started
        let repairs = renderer.glyphLoadsForTesting.repairs
        // A private empty atlas: the next frame loads every glyph. Row 102 lands during that
        // load, row 103 during the second; the third attempt is built without row 103's glyphs.
        renderer.glyphLoadStarted = { [unowned renderer] load in
            let edits: [Int: PaneFrame.Row] = [1: self.row(102, "ΑΒΓΔ ЖЗИЙ"), 2: self.row(103, "ÀÉÎÕÜ αβγδ жзий")]
            guard let edit = edits[load - started] else { return }
            let changes = store.apply(self.frame(data: [edit]))
            renderer.update(store: store, changes: changes)
        }
        renderer.useFreshAtlas()
        await renderer.drawn()
        renderer.glyphLoadStarted = nil
        XCTAssertEqual(renderer.glyphLoadsForTesting.started - started, 2)
        XCTAssertEqual(renderer.glyphLoadsForTesting.repairs, repairs + 1, "the frame was drawn without row 103's glyphs")
        XCTAssertEqual(renderer.store.row(103)?.text, "ÀÉÎÕÜ αβγδ жзий")
        try await assertShowsReference(renderer)
    }

    /// Review finding R6-3 (§6.5): a font change landing during the pending frame's last loading
    /// round starts that frame's rounds again at the new size, so no frame is drawn without its
    /// text.
    func testAFontChangeDuringTheLastGlyphLoadStillDrawsEveryGlyph() async throws {
        var (renderer, store) = await start()
        let started = renderer.glyphLoadsForTesting.started
        let repairs = renderer.glyphLoadsForTesting.repairs
        let frames = renderer.framesDrawn
        // A private empty atlas: row 102 lands during the first load, so the frame loads a second
        // time, its last round; the font changes during that one (16.25 pt, a size no other test
        // uses, so its shared atlas starts empty).
        renderer.glyphLoadStarted = { [unowned renderer] load in
            switch load - started {
            case 1:
                let changes = store.apply(self.frame(data: [self.row(102, "ΑΒΓΔ ЖЗИЙ")]))
                renderer.update(store: store, changes: changes)
            case 2:
                renderer.setFont(size: 16.25, displayScale: 2)
            default:
                break
            }
        }
        renderer.useFreshAtlas()
        await renderer.drawn()
        renderer.glyphLoadStarted = nil
        XCTAssertEqual(renderer.fontSize, 16.25)
        XCTAssertEqual(renderer.glyphLoadsForTesting.started - started, 3, "the new size's glyphs load before its frame")
        XCTAssertEqual(renderer.glyphLoadsForTesting.repairs, repairs, "no row or cursor was drawn without its glyphs")
        XCTAssertEqual(renderer.framesDrawn, frames + 1)
        try await assertShowsReference(renderer)
    }

    /// Review finding R6-2 (§6.5 120 Hz scrolling, §6.2): the frame clock counts a refresh as used
    /// when ``MetalAtlasRenderer/renderIfPending()`` says so. A frame that only starts loading its
    /// glyphs uses none, so the load's own request can still draw it within that refresh; a
    /// committed frame uses it, and so does one that found no drawable (it retries at the next).
    func testOnlyACommittedFrameOrAMissingDrawableUsesTheRefresh() async {
        let (renderer, _) = await start()
        let loads = renderer.glyphLoadsForTesting.started
        renderer.useFreshAtlas()
        XCTAssertFalse(renderer.renderIfPending(), "the frame waits for its glyphs")
        XCTAssertEqual(renderer.glyphLoadsForTesting.started, loads + 1)
        await renderer.drawn()

        var attempts = 0
        renderer.acquireDrawable = { layer in
            attempts += 1
            return attempts > 1 ? layer.nextDrawable() : nil
        }
        renderer.setPalette(TerminalPalette(
            fg: 0x00ff00, bg: 0x000040, cursorFg: 0, cursorBg: 0xff00ff, cursorBorder: 0, selectionFg: 0,
            selectionBg: 0, colors: []))
        XCTAssertTrue(renderer.renderIfPending(), "no drawable: the next refresh retries")
        XCTAssertTrue(renderer.pendingWork.framePending)
        await renderer.drawn()
        XCTAssertEqual(attempts, 2)

        renderer.setPalette(palette)
        XCTAssertTrue(renderer.renderIfPending(), "a committed frame")
        XCTAssertEqual(renderer.pendingWork.framesInFlight, 1)
        await renderer.drawn()
    }

    /// Review finding R6-1 (§12.3): an offscreen frame (the full-redraw benchmark's) is drawn as
    /// soon as its glyphs are in, not at the frame clock's next turn (on iOS, the display's next
    /// refresh), so the cold benchmark times the renderer rather than the display.
    func testAnOffscreenFrameIsDrawnAsSoonAsItsGlyphsAreIn() async {
        let (renderer, _) = await start()
        var pendingAfterLoads: [Bool] = []
        renderer.glyphLoadFinished = { [unowned renderer] in
            pendingAfterLoads.append(renderer.pendingWork.framePending)
        }
        renderer.useFreshAtlas()
        renderer.redrawAll(offscreen: true)
        await renderer.drawn()
        renderer.glyphLoadFinished = nil
        XCTAssertEqual(pendingAfterLoads, [false])
    }

    func testRenderersOfTheSameSizeShareOneAtlas() async {
        let (first, store) = await start()
        let second = MetalAtlasRenderer(fontSize: 12, displayScale: 2)
        second.update(store: store, changes: Self.everything)
        await second.drawn()
        let other = MetalAtlasRenderer(fontSize: 13, displayScale: 2)
        other.update(store: store, changes: Self.everything)
        await other.drawn()
        XCTAssertNotNil(first.atlasForTesting)
        XCTAssertTrue(first.atlasForTesting === second.atlasForTesting)
        XCTAssertFalse(first.atlasForTesting === other.atlasForTesting)
    }

    func testGlyphFloodGrowsThenEvictsTheAtlasAndStillRendersCorrectly() async throws {
        let renderer = MetalAtlasRenderer(fontSize: 12, displayScale: 2)
        renderer.overscanRows = 0
        renderer.useFreshAtlas(initialSide: 64, maxTextureSide: 192)
        let atlas = try XCTUnwrap(renderer.atlasForTesting)
        var store = PaneRowStore()
        // 3 rows × 10 distinct wide ideographs per screen. Glyphs reach the atlas in no set order
        // (set order and parallel rasterization lanes), and shelf packing depends on it. Measured
        // over 20 000 random orders and both height orders: one screen always fit a 192² atlas and
        // two never did (with 4 rows, one screen overflowed it in about 1.4 % of orders).
        func screen(_ first: UInt32) -> [PaneFrame.Row] {
            (0..<3).map { index in
                var text = String.UnicodeScalarView()
                for offset in 0..<10 { text.append(Unicode.Scalar(first + UInt32(index * 10 + offset))!) }
                return TestRows.row(Int64(index), [TestRows.run(String(text), attrs: PaneFrame.attrWide)])
            }
        }
        var changes = store.apply(TestRows.frame(cols: 20, rows: screen(0x4E00)))
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        XCTAssertGreaterThan(atlas.textureSizes.mono.width, 64, "the atlas grew")
        XCTAssertEqual(atlas.generation, 0)
        try await assertShowsReference(renderer)

        changes = store.apply(TestRows.frame(cols: 20, rows: screen(0x5E00)))
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        XCTAssertGreaterThan(atlas.generation, 0, "the full atlas was cleared")
        XCTAssertTrue(renderer.atlasForTesting === atlas)
        XCTAssertLessThanOrEqual(atlas.entryCount, 30, "only what the screen shows was rasterized again")
        try await assertShowsReference(renderer)
    }

    func testBlinkingCursorHidesInItsOffPhaseAndRestartsWhenItMoves() async throws {
        var (renderer, store) = await start()
        var now: CFTimeInterval = 100
        renderer.clock = { now }
        var blinking = frame(cursor: (2, 101), data: [])
        blinking.cursorShape = 1
        var changes = store.apply(blinking)
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        let m = renderer.metrics
        func cursorShown(atColumn column: CGFloat) async throws -> Bool {
            let pixels = try await renderer.renderedPixels()
            return pixels.rgb(Int((column + 0.5) * m.cellWidth * 2), Int(m.cellHeight * 2) + 1) == palette.cursorBg
        }
        let shownAtStart = try await cursorShown(atColumn: 2)
        XCTAssertTrue(shownAtStart)
        now += 0.9
        let shownAfter900ms = try await cursorShown(atColumn: 2)
        XCTAssertFalse(shownAfter900ms, "hidden in the second 0.8 s")
        blinking.cursorX = 3
        changes = store.apply(blinking)
        renderer.update(store: store, changes: changes)
        await renderer.drawn()
        let shownAfterMove = try await cursorShown(atColumn: 3)
        XCTAssertTrue(shownAfterMove, "a moved cursor restarts visible")
    }
}

/// `pendingWork.framesInFlight` and `framesDrawn` while a frame is on the GPU.
@MainActor
private final class EncodedFrameState {
    var framesInFlight: Int?
    var framesDrawn: Int?
}
