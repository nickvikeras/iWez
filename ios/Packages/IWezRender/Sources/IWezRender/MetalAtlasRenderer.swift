import CoreGraphics
import Foundation
import Metal
import QuartzCore
import os

/// How much a ``MetalAtlasRenderer`` draws.
public enum RenderDetail: Sendable {
    /// Everything: glyphs, decorations and the cursor's glyph.
    case glyphs
    /// Block mode for the overview's mini-renders (DESIGN §10.5):
    /// backgrounds plus one foreground-colored block per non-blank cell, no glyph lookups.
    case blocks
}

/// The Metal glyph-atlas renderer (DESIGN §6.5), the app's terminal renderer: it turns a pane's
/// ``PaneRowStore`` into layer content.
///
/// The renderer owns one ``layer``; a view (``TerminalSurfaceView`` on iOS) hosts it in a
/// coordinate space whose origin is the content's top-left, where the content is the pane's
/// `cols × rows` grid at the current font size (``contentSize`` points). The renderer places the
/// layer itself: over the whole content until the host reports what it shows with
/// ``setVisibleRect(_:)``, then over the part it draws, which covers the visible rect.
///
/// CoreText rasterizes each distinct glyph once into a shared ``GlyphAtlas`` (R8 coverage for
/// text, BGRA for color glyphs), always off the main thread (§6.2) and in parallel chunks: a
/// frame whose rows need glyphs the atlas lacks hands them to a background task and is drawn when
/// they are in; until then the previous frame, and during a zoom the previous transform, stay on
/// screen. A frame still lacking glyphs after ``maxGlyphLoadRounds`` loads for one atlas (an
/// eviction, or new output needing new glyphs, during each) is drawn without them; the rows and
/// the cursor built so are rebuilt, and drawn again, once those glyphs are in. Each row
/// has its own instance buffer of quads (backgrounds, glyphs, decorations), built on the main
/// thread from atlas lookups only when the row's content changes (``PaneRowStore/Changes/rows``)
/// or when everything goes stale (epoch, reverse video, palette, font, display scale, atlas
/// eviction). The cursor has its own instance buffer. The ``layer`` is a `CAMetalLayer`; one
/// draw per shown row places the row at `(row - topRow) × rowHeight - origin.y`, where `topRow`
/// and `origin` (the drawn region's top-left in the content) are per-frame uniforms, so
/// scrolling (``setScrollOffset(rows:)``) and panning (``setVisibleRect(_:)``) change uniforms
/// and rebuild nothing. A pinch scales the layer's transform (GPU compositing; the only frames
/// it draws are for content a zoom-out reveals, at the old font size) until ``endGesture()``
/// redraws once at the new font size with a new atlas.
///
/// Frames are drawn on demand (§6.2): changes mark the renderer dirty, and a `CADisplayLink`
/// asking for 80–120 Hz runs only while a frame is pending, pausing after two idle refreshes. A
/// change made after the link's tick in a refresh (by another display link's callback, such as a
/// scroll's momentum, by a gesture or by a finished glyph load) is drawn within that refresh while
/// half of it is left (``FramePacing``), so it is presented on the refresh it was made in; no
/// refresh draws two frames. Blinking (the cursor's shapes 1, 3 and 5, and blinking text)
/// schedules one timer per toggle, which marks the renderer dirty; a toggle flips a uniform and
/// rebuilds nothing. A frame acquires its drawable before it touches the layer's geometry; when
/// none is free it stays pending and the next refresh retries, with the previous frame and
/// geometry left on screen. The layer keeps three drawables: with one on screen and one queued
/// for the next refresh, a third is free for the frame after it, so a 120 Hz display gets a frame
/// every refresh (with two, the main thread waits for a drawable every other refresh). Only
/// frames that move or resize the layer, or reset a zoom's transform, present with the Core
/// Animation transaction (`presentsWithTransaction`), so a pan or a zoom shows no torn frame;
/// scrolling frames present on their own.
///
/// Drawn region (§6.5, §6.2): until the host calls ``setVisibleRect(_:)`` a frame draws the whole
/// content. After it, a frame draws only the visible rect grown by ``visibleMargin`` screen points
/// on each side and clipped to the content, and only the rows intersecting that region; the
/// layer covers exactly the region. The region is kept while it covers the visible rect grown by
/// half the margin (within the content), has at least the resolution the frame needs and, outside
/// a gesture, lies within twice the margin of the visible rect. So a pan asks for a new region
/// while half a margin of drawn content is still ahead of the view's edge (more than a refresh's
/// travel at normal pan speeds), and a pinch draws only when it comes near undrawn content. A
/// region drawn while a pinch zooms out uses a power-of-two fraction of the display scale no
/// larger than the pinch scale. The drawable is therefore at most `(W + 4M) × (H + 4M)` points
/// times `displayScale²` pixels at any zoom, for a host showing `W × H` points on screen and
/// `M` = ``visibleMargin``, and never exceeds the content. Without a visible rect each side of the
/// drawable is clamped to ``MetalContext/maxTextureSide`` (16384); a clamped drawable shows the
/// whole content at the lower resolution.
///
/// Images (§5, §6.5): a built row keeps its image placements as quads next to its instances. When
/// any shown row places an image, the frame draws in layers across the shown rows: every row's
/// backgrounds, then the `z < 0` placements, then every row's glyphs and decorations, then the
/// `z >= 0` placements (each in wire order, each image with its own draw and texture); the cursor
/// still draws last. Image quads are clipped to the drawn region but not to their row, since a
/// padded placement reaches into the next row (as in WezTerm's GUI); the layers keep such a
/// reach in the right place relative to that row's backgrounds and glyphs. The
/// texture is looked up by image id in the ``TerminalImageCache`` given to ``setImages(_:request:)``
/// when the frame is encoded, so dropping cached images or rebuilding rows never leaves a stale
/// texture. A placement whose image the cache lacks draws nothing and has the cache ask the pane's
/// host for it; once it is in, the renderer draws again. An animated image schedules a frame at its
/// next frame change, like a blink toggle. `.blocks` detail draws no images.
///
/// Signposts (``RendererSignposts``, DESIGN §12.3): `redraw` from the first change of a frame to
/// its GPU completion; `encode` around building rows and encoding one frame; `drawable` around
/// waiting for the layer's next drawable (inside `encode`); `scroll` per ``setScrollOffset(rows:)``.
@MainActor
public final class MetalAtlasRenderer {
    /// The container layer, anchored at its top-left and positioned by the renderer in the host's
    /// content coordinates; its transform is the live gesture scale.
    public var layer: CALayer { metalLayer }
    /// The font size, in points, that the next drawn content uses.
    public private(set) var fontSize: CGFloat
    /// Device pixels per point.
    public private(set) var displayScale: CGFloat
    /// Cell geometry at ``fontSize`` and ``displayScale``.
    public private(set) var metrics: CellMetrics
    /// The store currently displayed.
    public private(set) var store = PaneRowStore()
    /// The palette currently used.
    public private(set) var palette: TerminalPalette
    /// The rows shown above the live viewport (local scrollback), from 0 up to ``maxScrollOffset``.
    public private(set) var scrollOffsetRows = 0
    /// Frames drawn so far, each completed on the GPU.
    public private(set) var framesDrawn = 0
    public let detail: RenderDetail

    /// Screen points drawn beyond each edge of the visible rect, so a pan shows drawn content
    /// until the next frame moves the region.
    static let visibleMargin: CGFloat = 32

    /// Rows kept built above and below the displayed rows, so short scrolls find them ready.
    var overscanRows = 4 {
        didSet { setNeedsRender() }
    }

    /// The clock blinking follows (seconds, `CACurrentMediaTime` by default).
    var clock: () -> CFTimeInterval = { CACurrentMediaTime() }

    private let metalLayer = CAMetalLayer()
    private let context: MetalContext
    private var atlas: GlyphAtlas?
    /// The atlas generation the built rows refer to.
    private var builtAtlasGeneration = -1
    private var rowBuffers: [Int64: RowBuffer] = [:]
    private var cursorBuffer: RowBuffer?
    private var cursorClip = SIMD4<Float>.zero
    private var cursorStale = true
    private var cursorBlinkStart: CFTimeInterval = 0
    /// Stable rows are drawn relative to this, so they fit the shader's 32-bit row numbers.
    private var rowAnchor: Int64 = 0
    private var buildCount = 0
    private var gestureScale: CGFloat = 1
    private var gestureActive = false
    private var transformResetPending = false
    private var framePending = false
    private var framesInFlight = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var redrawSignpost: OSSignpostIntervalState?
    private var blinkTimer: Timer?
    private let frameClock = FrameClock()
    private var offscreenTexture: (any MTLTexture)?
    /// The pending frame goes to ``offscreenTexture`` (``redrawAll(offscreen:)``).
    private var offscreenPending = false
    /// Glyphs the pending frame needs are being rasterized off the main thread.
    private var glyphsLoading = false
    /// Loading rounds for the pending frame with the current atlas. An atlas eviction or new
    /// output during a round can leave glyphs missing again; after ``maxGlyphLoadRounds`` the
    /// frame is built with what the atlas holds (and repaired, see ``incompleteRows``).
    private var glyphLoadRounds = 0
    private static let maxGlyphLoadRounds = 2
    /// Built rows, and whether the cursor, lack glyphs the atlas did not hold when they were
    /// built (after the loading rounds ran out); ``incompleteGlyphs`` are those glyphs. Once they
    /// are loaded (``repairIncompleteRows()``), exactly these are rebuilt.
    private var incompleteRows: Set<Int64> = []
    private var cursorIncomplete = false
    private var incompleteGlyphs: Set<GlyphKey> = []
    /// Repair loads in flight: ``drawn()`` waits for them and the frames they ask for.
    private var glyphRepairs = 0
    /// Background glyph loads started for pending frames, and repair loads started (test hooks).
    private var glyphLoadsStarted = 0
    private var glyphRepairsStarted = 0
    /// Called with ``glyphLoadsStarted`` right after a load starts (a test hook: a change made
    /// in it lands while that load runs).
    var glyphLoadStarted: ((Int) -> Void)?
    /// Called on the main actor once a load's glyphs are in and its frame was drawn or asked for
    /// (a test hook).
    var glyphLoadFinished: (() -> Void)?
    /// Called on the main thread with the `presentedTime` of every on-screen frame the display
    /// showed (``ScrollHitchProbe`` counts presented frames with it).
    var framePresented: ((CFTimeInterval) -> Void)?
    /// The part of the content the host shows (``setVisibleRect(_:)``); nil: all of it.
    private var visibleRect: CGRect?
    /// The region the layer shows: the latest on-screen frame's.
    private var shownRegion: DrawRegion?
    /// Takes the layer's next drawable (a test hook can make it fail).
    var acquireDrawable: (CAMetalLayer) -> (any CAMetalDrawable)? = { $0.nextDrawable() }
    /// The images placements draw (``setImages(_:request:)``).
    private var imageCache: TerminalImageCache?
    /// Asks this renderer's pane's host for an image.
    private var requestImage: (@MainActor (UInt64) -> Void)?
    /// Images the latest frame placed without having them: a load of one draws again.
    private var awaitedImages: Set<UInt64> = []
    /// Images the latest frame placed, drawn or not: on screen until the next frame, so the image
    /// cache does not drop them to stay within its budget.
    private(set) var placedImages: Set<UInt64> = []
    /// Renderer time of the latest frame's next animation frame change or image re-request, or
    /// infinity.
    private var nextImageRedraw = CFTimeInterval.infinity

    /// Creates a renderer with nothing to show until ``update(store:changes:)``.
    public init(
        fontSize: CGFloat = 13, displayScale: CGFloat = 2, palette: TerminalPalette = .default,
        detail: RenderDetail = .glyphs
    ) {
        guard let context = MetalContext.shared else {
            fatalError("MetalAtlasRenderer: this device has no Metal GPU")
        }
        self.context = context
        self.fontSize = max(fontSize, 1)
        self.displayScale = max(displayScale, 1)
        self.palette = palette
        self.detail = detail
        self.metrics = CellMetrics(fontSize: self.fontSize, scale: self.displayScale)
        metalLayer.device = context.device
        metalLayer.pixelFormat = MetalContext.pixelFormat
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.anchorPoint = .zero
        metalLayer.position = .zero
        metalLayer.needsDisplayOnBoundsChange = false
        metalLayer.masksToBounds = true
        metalLayer.maximumDrawableCount = 3
        withoutAnimation {
            metalLayer.contentsScale = self.displayScale
            metalLayer.backgroundColor = TerminalPalette.cgColor(palette.defaultBackground(modeBits: 0))
        }
        frameClock.renderer = self
    }

    isolated deinit {
        frameClock.invalidate()
        blinkTimer?.invalidate()
    }

    // MARK: Rendering

    /// The size of the pane's viewport grid at ``metrics``.
    public var contentSize: CGSize { metrics.contentSize(columns: store.cols, rows: store.rows) }

    /// How far back ``setScrollOffset(rows:)`` can go: `top - scrollback_top`.
    public var maxScrollOffset: Int { max(0, Int(clamping: store.top &- store.scrollbackTop)) }

    /// The stable row shown at the top of the container.
    public var displayTop: Int64 { store.top - Int64(scrollOffsetRows) }

    /// Sets the font size and display scale; redraws everything if either changed.
    public func setFont(size: CGFloat, displayScale: CGFloat) {
        let size = max(size, 1)
        let displayScale = max(displayScale, 1)
        guard size != fontSize || displayScale != self.displayScale else { return }
        fontSize = size
        self.displayScale = displayScale
        metrics = CellMetrics(fontSize: size, scale: displayScale)
        invalidateAll()
        setNeedsRender()
    }

    /// Shows `store`; `changes` is what the latest ``PaneRowStore/apply(_:)`` calls reported
    /// (merged with ``PaneRowStore/Changes/formUnion(_:)`` if several frames arrived).
    public func update(store newStore: PaneRowStore, changes: PaneRowStore.Changes) {
        let old = store
        store = newStore
        if changes.epochChanged {
            invalidateAll()
            scrollOffsetRows = 0
            rowAnchor = newStore.top
        } else {
            // Of the mode bits only reverse video changes colors (of every cell, §6.5).
            if (old.modeBits ^ newStore.modeBits) & PaneFrame.modeReverseVideo != 0 { invalidateAll() }
            for row in changes.rows { rowBuffers[row] = nil }
            // Keep scrolled-back content still while live output moves the viewport.
            if scrollOffsetRows > 0 { scrollOffsetRows += Int(clamping: newStore.top &- old.top) }
        }
        scrollOffsetRows = min(max(scrollOffsetRows, 0), maxScrollOffset)
        if changes.cursorChanged || changes.rows.contains(newStore.cursor.row) { cursorStale = true }
        setNeedsRender()
    }

    /// Recolors everything with `palette`.
    public func setPalette(_ palette: TerminalPalette) {
        guard palette != self.palette else { return }
        self.palette = palette
        invalidateAll()
        setNeedsRender()
    }

    /// Draws image placements with `cache`'s images (the app's one cache); `request` asks this
    /// renderer's pane's host for an image the cache lacks. Until this is called, placements draw
    /// nothing.
    public func setImages(_ cache: TerminalImageCache, request: @escaping @MainActor (UInt64) -> Void) {
        cache.register(self)
        imageCache = cache
        requestImage = request
        awaitedImages.removeAll()
        setNeedsRender()
    }

    /// The image cache loaded image `id`: draws again if the latest frame lacked it.
    func imageLoaded(_ id: UInt64) {
        guard awaitedImages.remove(id) != nil else { return }
        setNeedsRender()
    }

    /// Shows the rows `rows` above the live viewport (clamped to `0...maxScrollOffset`).
    public func setScrollOffset(rows: Int) {
        let clamped = min(max(rows, 0), maxScrollOffset)
        guard clamped != scrollOffsetRows else { return }
        RendererSignposts.signposter.withIntervalSignpost("scroll", id: .exclusive, "offset=\(clamped)") {
            scrollOffsetRows = clamped
            setNeedsRender()
        }
    }

    /// Tells the renderer which part of the content its host shows, in content coordinates:
    /// points at ``fontSize`` from the content's top-left, before any gesture scale (during a
    /// pinch, the host's bounds mapped back through the scale). The renderer then draws only that
    /// part, plus a small margin, so its drawable stays about the host's size at any zoom (§6.5,
    /// §6.2); a pan within the margin draws nothing. Hosts that never call it get the whole content.
    public func setVisibleRect(_ rect: CGRect) {
        let rect = rect.standardized
        guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else { return }
        visibleRect = rect
        requestFrameIfRegionChanged()
    }

    /// Scales the container during a pinch or fit-width animation, keeping the font size: the
    /// drawn content is scaled, and only a zoom-out that shows undrawn content draws it (at the
    /// current font size, at a resolution no finer than the scale).
    public func setGestureScale(_ scale: CGFloat) {
        gestureActive = true
        gestureScale = max(scale, 0.01)
        withoutAnimation { placeLayer(scale: gestureScale) }
        requestFrameIfRegionChanged()
    }

    /// Ends a gesture: the font size becomes `fontSize × gestureScale` and everything is drawn
    /// once at the new size; the transform resets when the new content is on screen.
    public func endGesture() {
        gestureActive = false
        let scale = gestureScale
        gestureScale = 1
        guard scale != 1 else {
            withoutAnimation { placeLayer(scale: 1) }
            requestFrameIfRegionChanged()
            return
        }
        transformResetPending = true
        let before = fontSize
        setFont(size: min(max(fontSize * scale, 2), 256), displayScale: displayScale)
        if fontSize == before {
            transformResetPending = false
            withoutAnimation { placeLayer(scale: 1) }
            requestFrameIfRegionChanged()
        }
    }

    /// Puts the layer over the shown region at `scale`: the transform scales about the layer's
    /// top-left, so the region's origin in the content moves with the scale too.
    private func placeLayer(scale: CGFloat) {
        let origin = shownRegion?.rect.origin ?? .zero
        metalLayer.setAffineTransform(scale == 1 ? .identity : CGAffineTransform(scaleX: scale, y: scale))
        metalLayer.position = CGPoint(x: origin.x * scale, y: origin.y * scale)
    }

    /// Returns once every change submitted so far has been drawn and has completed on the GPU.
    public func drawn() async {
        guard !isIdle else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    /// No frame pending, none on the GPU, and no glyph repair loading.
    private var isIdle: Bool { !framePending && framesInFlight == 0 && glyphRepairs == 0 }

    // MARK: Scheduling

    /// Drops every row and the cursor: everything is rebuilt for the next frame.
    private func invalidateAll() {
        rowBuffers.removeAll()
        cursorBuffer = nil
        cursorStale = true
        incompleteRows.removeAll()
        cursorIncomplete = false
        incompleteGlyphs.removeAll()
    }

    private func setNeedsRender() {
        if !framePending {
            framePending = true
            let signposter = RendererSignposts.signposter
            redrawSignpost = signposter.beginInterval("redraw", id: signposter.makeSignpostID())
        }
        frameClock.request()
    }

    /// Asks for a frame when the next one would draw a region other than the shown one.
    private func requestFrameIfRegionChanged() {
        if frameRegion() != shownRegion { setNeedsRender() }
    }

    /// The region the next frame draws (see the type's "Drawn region"): the whole content without
    /// a visible rect; otherwise the shown region while it still fits the visible rect, else the
    /// visible rect grown by ``visibleMargin`` screen points, clipped to the content.
    private func frameRegion() -> DrawRegion {
        let content = contentPixels
        let full = DrawRegion(maxX: content.width, maxY: content.height, metrics: metrics)
        guard let visibleRect else { return full }
        let scale = metrics.scale
        let zoom = gestureActive ? gestureScale : 1
        let resolution: CGFloat = zoom >= 1 ? 1 : pow(2, log2(zoom).rounded(.down))
        func pixel(_ value: CGFloat, _ rule: FloatingPointRoundingRule, limit: Int) -> Int {
            Int(min(max((value * scale).rounded(rule), 0), CGFloat(limit)))
        }
        var visible = DrawRegion(
            minX: pixel(visibleRect.minX, .down, limit: content.width),
            minY: pixel(visibleRect.minY, .down, limit: content.height),
            maxX: pixel(visibleRect.maxX, .up, limit: content.width),
            maxY: pixel(visibleRect.maxY, .up, limit: content.height), metrics: metrics)
        visible.resolution = resolution
        guard !visible.isEmpty else { return DrawRegion(metrics: metrics) }
        let margin = Int((Self.visibleMargin / zoom * scale).rounded(.up))
        if let shown = shownRegion, shown.metrics == metrics, shown.resolution >= resolution,
           full.contains(shown), shown.contains(visible.grown(by: margin / 2).clipped(to: full)),
           gestureActive || visible.grown(by: 2 * margin).contains(shown)
        {
            return shown
        }
        return visible.grown(by: margin).clipped(to: full)
    }

    /// Draws the pending frame, if any, as far as it can; returns whether that used the display
    /// refresh: a frame was committed, or no drawable was free (the frame stays pending for the
    /// next refresh). A frame that only started loading its glyphs used none: the load's own
    /// request draws it, within the same refresh while half of it is left (``FramePacing``).
    /// Called by the frame clock.
    @discardableResult
    func renderIfPending() -> Bool {
        guard framePending, !glyphsLoading else { return false }
        return renderFrame()
    }

    /// Rebuilds every row and the cursor and draws them as soon as their glyphs are in, as a
    /// font, palette or epoch change does
    /// (``RendererBenchmark/fullRedraw(cols:rows:iterations:fontSize:scale:logger:)``).
    /// With `offscreen`, the frame goes to an offscreen texture of the frame's region instead of
    /// the layer's next drawable, so waiting for a free drawable (display pacing) is left out;
    /// the layer is left as it is.
    func redrawAll(offscreen: Bool = false) {
        invalidateAll()
        offscreenPending = offscreen
        setNeedsRender()
        renderIfPending()
    }

    /// The stable rows kept built: the displayed rows plus overscan, within the server's rows.
    private var builtWindow: Range<Int64> {
        guard store.hasFrame else { return 0..<0 }
        let overscan = Int64(max(overscanRows, 0))
        let lower = max(displayTop - overscan, store.scrollbackTop)
        let upper = min(displayTop + Int64(store.rows) + overscan, store.top + Int64(store.rows))
        return lower < upper ? lower..<upper : lower..<lower
    }

    // MARK: Building

    /// Brings the atlas, the row buffers of the built window and the cursor up to date and
    /// returns the glyphs that are not in the atlas yet. Rows and a cursor that need missing
    /// glyphs are left unbuilt until the pending frame's loading rounds for the current atlas ran
    /// out (or as `allowMissingGlyphs` says); then they are built without them and recorded in
    /// ``incompleteRows``. A different atlas (a font change) or a cleared one starts the pending
    /// frame's loading rounds again before anything is built against it.
    private func prepareContent(allowMissingGlyphs override: Bool? = nil) -> Set<GlyphKey> {
        if detail == .glyphs {
            if atlas?.rasterizer.metrics != metrics {
                atlas = GlyphAtlasCache.atlas(fontSize: fontSize, scale: displayScale, device: context.device)
                invalidateAll()
                glyphLoadRounds = 0
            }
        } else {
            atlas = nil
        }
        if abs(displayTop - rowAnchor) > 1 << 30 { rowAnchor = displayTop }
        let window = builtWindow
        rowBuffers = rowBuffers.filter { window.contains($0.key) && store.row($0.key) != nil }

        // An eviction (by this renderer or another sharing the atlas) makes every built row
        // stale; one that happens while building rebuilds once more.
        var missing: Set<GlyphKey> = []
        for _ in 0..<2 {
            let generation = atlas?.generation ?? 0
            if generation != builtAtlasGeneration {
                builtAtlasGeneration = generation
                invalidateAll()
                glyphLoadRounds = 0
            }
            let allowMissingGlyphs = override ?? (glyphLoadRounds >= Self.maxGlyphLoadRounds)
            missing = buildMissingRows(in: window, allowMissingGlyphs: allowMissingGlyphs)
            if cursorStale {
                let cursorMissing = buildCursor(allowMissingGlyphs: allowMissingGlyphs)
                if cursorMissing.isEmpty || allowMissingGlyphs {
                    cursorStale = false
                    cursorBlinkStart = clock()
                }
                missing.formUnion(cursorMissing)
            }
            if (atlas?.generation ?? 0) == builtAtlasGeneration { break }
        }
        return missing
    }

    private func builder() -> RowInstanceBuilder {
        RowInstanceBuilder(metrics: metrics, palette: palette, modeBits: store.modeBits, detail: detail, atlas: atlas)
    }

    /// Builds the window's rows that have no buffer; returns the glyphs they lack. Serial on the
    /// main thread and lookup-only: a warm full 160×55 build takes about 1 ms on an M1 in release.
    private func buildMissingRows(in window: Range<Int64>, allowMissingGlyphs: Bool) -> Set<GlyphKey> {
        let builder = builder()
        var missing: Set<GlyphKey> = []
        for stableRow in window where rowBuffers[stableRow] == nil {
            guard let row = store.row(stableRow) else { continue }
            let output = builder.build(row)
            if output.missingGlyphs.isEmpty {
                incompleteRows.remove(stableRow)
            } else {
                missing.formUnion(output.missingGlyphs)
                if !allowMissingGlyphs { continue }
                incompleteRows.insert(stableRow)
                incompleteGlyphs.formUnion(output.missingGlyphs)
            }
            buildCount += 1
            rowBuffers[stableRow] = RowBuffer(
                instances: output.instances, blinkClasses: output.blinkClasses, serial: buildCount,
                device: context.device, backgroundCount: output.backgroundCount,
                imagesBelowText: output.imagesBelowText, imagesAboveText: output.imagesAboveText)
        }
        return missing
    }

    /// Builds the cursor's instances; returns the glyph it lacks, if any (then nothing is built
    /// unless `allowMissingGlyphs`).
    private func buildCursor(allowMissingGlyphs: Bool) -> Set<GlyphKey> {
        guard store.hasFrame else {
            cursorBuffer = nil
            return []
        }
        let cursor = store.cursor
        let (output, clip) = builder().buildCursor(cursor, row: store.row(cursor.row))
        if !output.missingGlyphs.isEmpty, !allowMissingGlyphs { return output.missingGlyphs }
        buildCount += 1
        cursorBuffer = RowBuffer(instances: output.instances, blinkClasses: 0, serial: buildCount, device: context.device)
        cursorClip = clip
        cursorIncomplete = !output.missingGlyphs.isEmpty
        incompleteGlyphs.formUnion(output.missingGlyphs)
        return output.missingGlyphs
    }

    /// Parallel rasterization lanes: CoreText rasterizes on any thread and the atlas uploads
    /// under its lock, so the glyphs of a cold screen (after a font change) load in parallel
    /// (a cold 160×55 full redraw on a loaded M-series Mac: p50 6.7 ms serial, 5.7 ms in lanes).
    private nonisolated static let rasterizationLanes = max(1, min(ProcessInfo.processInfo.activeProcessorCount - 1, 4))
    /// Fewer glyphs than this per lane are rasterized serially: a task costs more than they do.
    private nonisolated static let minimumGlyphsPerLane = 16

    /// Rasterizes `keys` into `atlas` on the global executor, in up to ``rasterizationLanes``
    /// parallel chunks.
    @concurrent
    private nonisolated static func rasterize(_ keys: [GlyphKey], into atlas: GlyphAtlas) async {
        let lanes = min(rasterizationLanes, keys.count / minimumGlyphsPerLane)
        guard lanes > 1 else {
            for key in keys { _ = atlas.entry(for: key) }
            return
        }
        await withTaskGroup(of: Void.self) { group in
            for lane in 0..<lanes {
                let chunk = Array(keys[(keys.count * lane / lanes)..<(keys.count * (lane + 1) / lanes)])
                group.addTask {
                    for key in chunk { _ = atlas.entry(for: key) }
                }
            }
        }
    }

    /// Rasterizes the pending frame's missing glyphs off the main thread, then draws an offscreen
    /// frame (``redrawAll(offscreen:)``) at once, or asks the frame clock for an on-screen one.
    private func loadGlyphs(_ keys: Set<GlyphKey>) {
        guard let atlas else { return }
        glyphsLoading = true
        glyphLoadsStarted += 1
        let keys = Array(keys)
        Task { [weak self] in
            await Self.rasterize(keys, into: atlas)
            guard let self else { return }
            self.glyphsLoading = false
            // An offscreen frame waits for no drawable, so no display refresh either.
            if self.offscreenPending { self.renderIfPending() } else { self.frameClock.request() }
            self.glyphLoadFinished?()
        }
        glyphLoadStarted?(glyphLoadsStarted)
    }

    /// Loads the glyphs the incompletely built rows and cursor lack, off the main thread, then
    /// rebuilds exactly those rows (and the cursor) and asks for a frame. Unlike ``loadGlyphs(_:)``
    /// it holds no frame back: what the screen shows meanwhile keeps drawing.
    private func repairIncompleteRows() {
        guard let atlas, !incompleteGlyphs.isEmpty else { return }
        let keys = Array(incompleteGlyphs)
        let rows = incompleteRows
        let cursor = cursorIncomplete
        incompleteGlyphs.removeAll()
        incompleteRows.removeAll()
        cursorIncomplete = false
        glyphRepairs += 1
        glyphRepairsStarted += 1
        Task { [weak self] in
            await Self.rasterize(keys, into: atlas)
            guard let self else { return }
            self.glyphRepairs -= 1
            for row in rows { self.rowBuffers[row] = nil }
            if cursor { self.cursorStale = true }
            self.setNeedsRender()
        }
    }

    // MARK: Drawing

    /// Content size in device pixels.
    private var contentPixels: (width: Int, height: Int) {
        let size = metrics.contentSize(columns: store.cols, rows: store.rows)
        return (Int((size.width * metrics.scale).rounded()), Int((size.height * metrics.scale).rounded()))
    }

    /// Draws the pending frame; returns false when it only started loading the glyphs the frame
    /// needs (it stays pending), true when it committed the frame or found no drawable.
    private func renderFrame() -> Bool {
        let signposter = RendererSignposts.signposter
        let encodeState = signposter.beginInterval("encode", id: signposter.makeSignpostID())
        let buildsBefore = buildCount
        let missing = prepareContent()
        if !missing.isEmpty, glyphLoadRounds < Self.maxGlyphLoadRounds {
            // The frame stays pending: the previous one stays on screen until the glyphs are in.
            glyphLoadRounds += 1
            signposter.endInterval("encode", encodeState, "glyphs_pending=\(missing.count)")
            loadGlyphs(missing)
            return false
        }
        let offscreen = offscreenPending
        let region = frameRegion()
        let target = region.targetSize
        let targetSize = CGSize(width: target.width, height: target.height)

        // The drawable first: without one the layer keeps its geometry and its previous frame, and
        // the frame stays pending for the next refresh.
        var drawable: (any CAMetalDrawable)?
        if !offscreen, !region.isEmpty {
            if metalLayer.drawableSize != targetSize { metalLayer.drawableSize = targetSize }
            drawable = signposter.withIntervalSignpost("drawable") { acquireDrawable(metalLayer) }
            if drawable == nil {
                signposter.endInterval("encode", encodeState, "drawable=false")
                frameClock.request()
                return true
            }
        }
        glyphLoadRounds = 0
        framePending = false
        offscreenPending = false
        let redraw = redrawSignpost
        redrawSignpost = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !offscreen {
            let rect = region.rect
            let bounds = CGRect(origin: .zero, size: rect.size)
            let layerScale = gestureActive ? gestureScale : 1
            let position = CGPoint(x: rect.minX * layerScale, y: rect.minY * layerScale)
            let resetTransform = transformResetPending && !gestureActive
            metalLayer.presentsWithTransaction =
                metalLayer.bounds != bounds || metalLayer.position != position || resetTransform
            if resetTransform { transformResetPending = false }
            shownRegion = region
            if metalLayer.bounds != bounds { metalLayer.bounds = bounds }
            placeLayer(scale: layerScale)
            // A bounds change can resize the drawable pool; the next frame's size is this one's.
            if !region.isEmpty, metalLayer.drawableSize != targetSize { metalLayer.drawableSize = targetSize }
            if metalLayer.contentsScale != displayScale { metalLayer.contentsScale = displayScale }
            metalLayer.backgroundColor = TerminalPalette.cgColor(palette.defaultBackground(modeBits: store.modeBits))
        }

        let commandBuffer = context.queue.makeCommandBuffer()!
        commandBuffer.label = "iwez.frame"
        var drew = false
        if offscreen, !region.isEmpty {
            encode(into: offscreenTarget(width: target.width, height: target.height), region: region,
                   commandBuffer: commandBuffer)
            drew = true
        } else if let drawable {
            encode(into: drawable.texture, region: region, commandBuffer: commandBuffer)
            drew = true
        }
        framesInFlight += 1
        commandBuffer.addCompletedHandler { [weak self, drew] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.frameCompleted(drew: drew, redraw: redraw) }
            }
        }
        #if targetEnvironment(simulator)
        // The Simulator SDK has no presented handler: the frame's GPU completion stands in.
        if drawable != nil, framePresented != nil {
            commandBuffer.addCompletedHandler { [weak self] _ in
                let time = CACurrentMediaTime()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.framePresented?(time) }
                }
            }
        }
        #else
        if let drawable, framePresented != nil {
            drawable.addPresentedHandler { [weak self] presented in
                let time = presented.presentedTime
                // 0: the drawable was never shown (a later one replaced it first).
                guard time > 0 else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.framePresented?(time) }
                }
            }
        }
        #endif
        let presentsWithTransaction = metalLayer.presentsWithTransaction
        if let drawable, !presentsWithTransaction { commandBuffer.present(drawable) }
        commandBuffer.commit()
        if let drawable, presentsWithTransaction {
            commandBuffer.waitUntilScheduled()
            drawable.present()
        }
        CATransaction.commit()
        signposter.endInterval(
            "encode", encodeState,
            "rows_built=\(self.buildCount - buildsBefore) cols=\(self.store.cols) region=\(region.width)x\(region.height) target=\(target.width)x\(target.height) offscreen=\(offscreen)")
        repairIncompleteRows()
        scheduleBlink(region: region)
        return true
    }

    /// A reused offscreen render target of `width × height` pixels.
    private func offscreenTarget(width: Int, height: Int) -> any MTLTexture {
        if let texture = offscreenTexture, texture.width == width, texture.height == height { return texture }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: MetalContext.pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .private
        guard let texture = context.device.makeTexture(descriptor: descriptor) else {
            fatalError("MetalAtlasRenderer: cannot allocate a \(width)×\(height) render target")
        }
        offscreenTexture = texture
        return texture
    }

    private func frameCompleted(drew: Bool, redraw: OSSignpostIntervalState?) {
        framesInFlight -= 1
        if drew { framesDrawn += 1 }
        if let redraw { RendererSignposts.signposter.endInterval("redraw", redraw) }
        guard isIdle else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Encodes the rows and the cursor intersecting `region` into `texture`, which shows exactly
    /// the region (at the region's resolution). With image placements in the shown rows, it draws
    /// in layers (see the type's "Images"); images the cache lacks are asked for
    /// (``TerminalImageCache/need(_:request:)``).
    private func encode(into texture: any MTLTexture, region: DrawRegion, commandBuffer: any MTLCommandBuffer) {
        nextImageRedraw = .infinity
        placedImages = []
        let background = palette.defaultBackground(modeBits: store.modeBits)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(background >> 16 & 0xff) / 255, green: Double(background >> 8 & 0xff) / 255,
            blue: Double(background & 0xff) / 255, alpha: 1)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        defer { encoder.endEncoding() }
        guard !region.isEmpty else { return }

        encoder.setRenderPipelineState(context.pipeline)
        encoder.setViewport(MTLViewport(
            originX: 0, originY: 0, width: Double(texture.width), height: Double(texture.height), znear: 0, zfar: 1))
        let textures = atlas?.textures ?? context.emptyTextures
        encoder.setFragmentTexture(textures.mono, index: 0)
        encoder.setFragmentTexture(textures.color, index: 1)

        let now = clock()
        let rowHeight = Float(metrics.cellHeight * metrics.scale)
        var frame = FrameUniforms(
            viewport: SIMD2(Float(region.width), Float(region.height)),
            origin: SIMD2(Float(region.minX), Float(region.minY)), topRow: Int32(displayTop - rowAnchor),
            rowHeight: rowHeight, hiddenBlink: hiddenBlinkClasses(at: now))
        encoder.setVertexBytes(&frame, length: MemoryLayout<FrameUniforms>.stride, index: 1)

        // Row-local clip: quads left or right of the region produce no fragments.
        let rowClip = SIMD4<Float>(Float(region.minX), 0, Float(region.maxX), rowHeight)
        // Image quads are clipped to the region only, not to their row: a padded placement can
        // reach into the next row, as WezTerm's GUI draws it.
        let imageClip = SIMD4<Float>(Float(region.minX), -.greatestFiniteMagnitude, Float(region.maxX), .greatestFiniteMagnitude)
        let rows = displayedRows(in: region)
        // A padded placement of the row just above or below the region can reach into it; those
        // rows are built (overscan) and their images drawn too.
        let imageRows = (rows.lowerBound == .min ? rows.lowerBound : rows.lowerBound - 1)
            ..< (rows.upperBound == .max ? rows.upperBound : rows.upperBound + 1)
        let cellPipeline = context.pipeline
        var imagePipelineBound = false
        var missingImages: Set<UInt64> = []
        var placed: Set<UInt64> = []
        // Images sample fragment texture 2, so the atlas bindings (0 and 1) stay put.
        func drawCells(_ row: RowBuffer, _ instances: Range<Int>) {
            guard let buffer = row.buffer, !instances.isEmpty else { return }
            if imagePipelineBound {
                encoder.setRenderPipelineState(cellPipeline)
                imagePipelineBound = false
            }
            encoder.setVertexBuffer(buffer, offset: instances.lowerBound * MemoryLayout<CellInstance>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: instances.count)
        }
        func drawImages(_ quads: [ImageQuad]) {
            guard let imageCache else { return }
            for quad in quads {
                placed.insert(quad.image)
                guard let shown = imageCache.frame(of: quad.image, at: now) else {
                    missingImages.insert(quad.image)
                    continue
                }
                if !imagePipelineBound {
                    encoder.setRenderPipelineState(context.imagePipeline)
                    imagePipelineBound = true
                }
                encoder.setFragmentTexture(shown.texture, index: 2)
                var instance = quad.instance
                encoder.setVertexBytes(&instance, length: MemoryLayout<ImageInstance>.stride, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                nextImageRedraw = min(nextImageRedraw, shown.nextChange)
            }
        }

        func forEachRow(in stableRows: Range<Int64>, _ body: (Int64, RowBuffer) -> Void) {
            for stableRow in stableRows {
                if let row = rowBuffers[stableRow] { body(stableRow, row) }
            }
        }
        func setDraw(clip: SIMD4<Float>, row stableRow: Int64) {
            var draw = DrawUniforms(clip: clip, row: Int32(stableRow - rowAnchor))
            encoder.setVertexBytes(&draw, length: MemoryLayout<DrawUniforms>.stride, index: 2)
        }

        var placesImages = false
        forEachRow(in: imageRows) { _, row in
            placesImages = placesImages || !row.imagesBelowText.isEmpty || !row.imagesAboveText.isEmpty
        }
        if !placesImages {
            forEachRow(in: rows) { stableRow, row in
                setDraw(clip: rowClip, row: stableRow)
                drawCells(row, 0..<row.count)
            }
        } else {
            // In layers across the rows, so an image reaching into a neighbouring row stays above
            // that row's backgrounds and below its glyphs (`z < 0`), or above its glyphs (`z >= 0`).
            forEachRow(in: rows) { stableRow, row in
                setDraw(clip: rowClip, row: stableRow)
                drawCells(row, 0..<row.backgroundCount)
            }
            forEachRow(in: imageRows) { stableRow, row in
                guard !row.imagesBelowText.isEmpty else { return }
                setDraw(clip: imageClip, row: stableRow)
                drawImages(row.imagesBelowText)
            }
            forEachRow(in: rows) { stableRow, row in
                setDraw(clip: rowClip, row: stableRow)
                drawCells(row, row.backgroundCount..<row.count)
            }
            forEachRow(in: imageRows) { stableRow, row in
                guard !row.imagesAboveText.isEmpty else { return }
                setDraw(clip: imageClip, row: stableRow)
                drawImages(row.imagesAboveText)
            }
        }
        if cursorShown(in: rows), !cursorBlinkHidden(at: now), let cursor = cursorBuffer {
            setDraw(clip: cursorClip, row: store.cursor.row)
            drawCells(cursor, 0..<cursor.count)
        }

        awaitedImages = missingImages
        placedImages = placed
        if !missingImages.isEmpty, let imageCache,
           let retryAfter = imageCache.need(missingImages, request: requestImage) {
            nextImageRedraw = min(nextImageRedraw, now + retryAfter)
        }
    }

    /// The displayed stable rows intersecting `region`.
    private func displayedRows(in region: DrawRegion) -> Range<Int64> {
        let rowHeight = Double(metrics.cellHeight * metrics.scale)
        guard !region.isEmpty, rowHeight > 0 else { return displayTop..<displayTop }
        let first = min(max(Int64((Double(region.minY) / rowHeight).rounded(.down)), 0), Int64(store.rows))
        let end = min(max(Int64((Double(region.maxY) / rowHeight).rounded(.up)), first), Int64(store.rows))
        return (displayTop + first)..<(displayTop + end)
    }

    // MARK: Blinking

    /// Half-periods (seconds shown, then seconds hidden): the cursor as WezTerm's default
    /// `cursor_blink_rate` (800 ms), slow and rapid text as `text_blink_rate` (500 ms) and
    /// `text_blink_rate_rapid` (250 ms).
    static let cursorBlinkInterval: CFTimeInterval = 0.8
    static let textBlinkIntervals: [PaneFrame.Blink: CFTimeInterval] = [.slow: 0.5, .rapid: 0.25]

    private func cursorShown(in rows: Range<Int64>) -> Bool {
        let cursor = store.cursor
        return store.hasFrame && cursor.visible && rows.contains(cursor.row)
    }

    private var cursorBlinks: Bool { [1, 3, 5].contains(store.cursor.shape) }

    /// Whether a blinking cursor is in its hidden half at `now`; it restarts shown when rebuilt.
    private func cursorBlinkHidden(at now: CFTimeInterval) -> Bool {
        guard cursorBlinks else { return false }
        return Int(((now - cursorBlinkStart) / Self.cursorBlinkInterval).rounded(.down)) % 2 == 1
    }

    private func hiddenBlinkClasses(at now: CFTimeInterval) -> UInt32 {
        var mask: UInt32 = 0
        for (blink, interval) in Self.textBlinkIntervals where Int((now / interval).rounded(.down)) % 2 == 1 {
            mask |= 1 << UInt32(blink.rawValue)
        }
        return mask
    }

    /// Schedules a frame at the next blink toggle of anything in `region`, the next frame change of
    /// an animated image the latest frame drew, or the next re-request of an image it lacked;
    /// or nothing.
    private func scheduleBlink(region: DrawRegion) {
        blinkTimer?.invalidate()
        blinkTimer = nil
        let now = clock()
        let rows = displayedRows(in: region)
        var next = CFTimeInterval.infinity
        if cursorShown(in: rows), cursorBlinks {
            let elapsed = now - cursorBlinkStart
            next = min(next, cursorBlinkStart
                + ((elapsed / Self.cursorBlinkInterval).rounded(.down) + 1) * Self.cursorBlinkInterval)
        }
        var classes: UInt8 = 0
        for stableRow in rows { classes |= rowBuffers[stableRow]?.blinkClasses ?? 0 }
        for (blink, interval) in Self.textBlinkIntervals where classes & (1 << blink.rawValue) != 0 {
            next = min(next, ((now / interval).rounded(.down) + 1) * interval)
        }
        next = min(next, nextImageRedraw)
        guard next.isFinite else { return }
        let timer = Timer(timeInterval: max(next - now, 0.001), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.setNeedsRender() }
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        blinkTimer = timer
    }

    private func withoutAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    // MARK: Offscreen

    /// Renders the current state offscreen into an sRGB image of the content size in device
    /// pixels, once every glyph it needs is in the atlas (rasterized off the main thread). Nil
    /// without content. With `drawnRegion`, the image is what the next on-screen frame draws
    /// instead: its region (``setVisibleRect(_:)``) at the region's resolution. For pixel tests;
    /// it does not touch the layer.
    func renderImage(drawnRegion: Bool = false) async -> CGImage? {
        var rounds = 0
        while true {
            let missing = prepareContent(allowMissingGlyphs: rounds >= Self.maxGlyphLoadRounds)
            guard !missing.isEmpty, rounds < Self.maxGlyphLoadRounds, let atlas else { break }
            rounds += 1
            await Self.rasterize(Array(missing), into: atlas)
        }
        let content = contentPixels
        let region = drawnRegion ? frameRegion() : DrawRegion(maxX: content.width, maxY: content.height, metrics: metrics)
        let size = drawnRegion ? region.targetSize : content
        guard !region.isEmpty, size.width > 0, size.height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: MetalContext.pixelFormat, width: size.width, height: size.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = context.device.makeTexture(descriptor: descriptor),
              let commandBuffer = context.queue.makeCommandBuffer()
        else { return nil }
        encode(into: texture, region: region, commandBuffer: commandBuffer)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            commandBuffer.addCompletedHandler { _ in continuation.resume() }
            commandBuffer.commit()
        }
        let bytesPerRow = size.width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * size.height)
        bytes.withUnsafeMutableBytes { buffer in
            texture.getBytes(
                buffer.baseAddress!, bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0)
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData)
        else { return nil }
        return CGImage(
            width: size.width, height: size.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: Test hooks

    /// Build serial of each built row: a row's serial changes exactly when it is rebuilt.
    var rowBuildSerials: [Int64: Int] { rowBuffers.mapValues(\.serial) }
    /// Build serial of the cursor's instances.
    var cursorBuildSerial: Int? { cursorBuffer?.serial }
    /// The atlas used by the latest frame.
    var atlasForTesting: GlyphAtlas? { atlas }
    /// Whether a frame is waiting to be drawn, and how many are on the GPU.
    var pendingWork: (framePending: Bool, framesInFlight: Int) { (framePending, framesInFlight) }
    /// Background glyph loads started for pending frames, and repair loads started for rows
    /// built without glyphs.
    var glyphLoadsForTesting: (started: Int, repairs: Int) { (glyphLoadsStarted, glyphRepairsStarted) }
    var metalLayerForTesting: CAMetalLayer { metalLayer }
    /// The drawn region of the latest on-screen frame, in content points, and its resolution.
    var shownRegionForTesting: (rect: CGRect, resolution: CGFloat)? { shownRegion.map { ($0.rect, $0.resolution) } }

    /// Switches to a fresh private atlas (not shared), so the next frame rasterizes every glyph.
    func useFreshAtlas(initialSide: Int = 512, maxTextureSide: Int = MetalContext.maxTextureSide) {
        guard detail == .glyphs else { return }
        atlas = GlyphAtlas(
            rasterizer: GlyphRasterizer(fontSize: fontSize, scale: displayScale), device: context.device,
            initialSide: initialSide, maxTextureSide: maxTextureSide)
        invalidateAll()
        setNeedsRender()
    }
}

/// A built row (or the cursor): its instance buffer, its image placements and what it needs at
/// draw time.
private struct RowBuffer {
    var buffer: (any MTLBuffer)?
    var count: Int
    /// The first `backgroundCount` instances are backgrounds, drawn before ``imagesBelowText``.
    var backgroundCount: Int
    /// Placements drawn after the backgrounds (`z < 0`) and after every instance (`z >= 0`).
    var imagesBelowText: [ImageQuad]
    var imagesAboveText: [ImageQuad]
    var blinkClasses: UInt8
    /// Changes with every build (a test hook for "was this row rebuilt").
    var serial: Int

    init(
        instances: [CellInstance], blinkClasses: UInt8, serial: Int, device: any MTLDevice, backgroundCount: Int = 0,
        imagesBelowText: [ImageQuad] = [], imagesAboveText: [ImageQuad] = []
    ) {
        count = instances.count
        self.backgroundCount = backgroundCount
        self.imagesBelowText = imagesBelowText
        self.imagesAboveText = imagesAboveText
        self.blinkClasses = blinkClasses
        self.serial = serial
        buffer = instances.isEmpty ? nil : instances.withUnsafeBytes { bytes in
            device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
        }
    }
}

/// A part of the content in device pixels at ``metrics`` (half-open, `min` inclusive): what one
/// frame draws, and how many target pixels it has per content pixel.
private struct DrawRegion: Equatable {
    var minX = 0
    var minY = 0
    var maxX = 0
    var maxY = 0
    /// Target pixels per content pixel: 1, or a power of two below 1 while a pinch zooms out.
    var resolution: CGFloat = 1
    var metrics: CellMetrics

    var width: Int { max(maxX - minX, 0) }
    var height: Int { max(maxY - minY, 0) }
    var isEmpty: Bool { width == 0 || height == 0 }

    /// The region in content coordinates (points).
    var rect: CGRect {
        CGRect(
            x: CGFloat(minX) / metrics.scale, y: CGFloat(minY) / metrics.scale,
            width: CGFloat(width) / metrics.scale, height: CGFloat(height) / metrics.scale)
    }

    /// The render target's size: the region at ``resolution``, each side at most
    /// ``MetalContext/maxTextureSide``.
    var targetSize: (width: Int, height: Int) {
        guard !isEmpty else { return (0, 0) }
        func side(_ pixels: Int) -> Int {
            min(max(Int((CGFloat(pixels) * resolution).rounded(.up)), 1), MetalContext.maxTextureSide)
        }
        return (side(width), side(height))
    }

    func contains(_ other: DrawRegion) -> Bool {
        other.minX >= minX && other.minY >= minY && other.maxX <= maxX && other.maxY <= maxY
    }

    func grown(by margin: Int) -> DrawRegion {
        var grown = self
        grown.minX -= margin
        grown.minY -= margin
        grown.maxX += margin
        grown.maxY += margin
        return grown
    }

    /// This region (keeping its resolution) within `bounds`.
    func clipped(to bounds: DrawRegion) -> DrawRegion {
        var clipped = self
        clipped.minX = min(max(minX, bounds.minX), bounds.maxX)
        clipped.minY = min(max(minY, bounds.minY), bounds.maxY)
        clipped.maxX = min(max(maxX, clipped.minX), bounds.maxX)
        clipped.maxY = min(max(maxY, clipped.minY), bounds.maxY)
        return clipped
    }
}

/// When the frame clock draws a pending frame within one display refresh (DESIGN §6.2, §6.5 120 Hz
/// scrolling): at the display link's tick that starts the refresh, and, when that tick found
/// nothing to draw, at a request that comes while at least half of the refresh is left. Display
/// link callbacks within a refresh run in no set order, so a scroll another link (a momentum or
/// the scroll probe) makes after the clock's tick is presented on the refresh it was made in
/// rather than one later. No refresh draws two frames.
struct FramePacing {
    /// The latest refresh: from `timestamp` (the display's previous frame) to `targetTimestamp`
    /// (when a frame drawn now is shown).
    private var refreshStart = -CFTimeInterval.infinity
    private var refreshTarget = -CFTimeInterval.infinity
    private var drewThisRefresh = false

    /// The clock's tick at the start of a refresh.
    mutating func tick(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) {
        refreshStart = timestamp
        refreshTarget = targetTimestamp
        drewThisRefresh = false
    }

    /// A frame was drawn in the latest refresh.
    mutating func didDraw() {
        drewThisRefresh = true
    }

    /// Whether a frame requested at `now` is drawn right away, within the latest refresh.
    func drawsInCurrentRefresh(at now: CFTimeInterval) -> Bool {
        guard !drewThisRefresh, refreshTarget > refreshStart else { return false }
        return now <= refreshStart + (refreshTarget - refreshStart) / 2
    }
}

/// Drives ``MetalAtlasRenderer`` frames on demand (DESIGN §6.2). On iOS a `CADisplayLink` asking
/// for 80–120 Hz runs while a frame is pending and pauses after two idle refreshes; a request
/// after an idle tick is drawn within the same refresh as ``FramePacing`` allows. On macOS (tests
/// and tools) a frame is drawn on the next main-queue turn.
@MainActor
private final class FrameClock: NSObject {
    weak var renderer: MetalAtlasRenderer?
    #if canImport(UIKit)
    private var link: CADisplayLink?
    private var idleTicks = 0
    private var pacing = FramePacing()
    private var drawInRefreshScheduled = false

    func request() {
        idleTicks = 0
        if let link {
            link.isPaused = false
        } else {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        guard !drawInRefreshScheduled, pacing.drawsInCurrentRefresh(at: CACurrentMediaTime()) else { return }
        // Once the caller (another link's callback, a gesture, a glyph load) has made all its
        // changes, still before this run-loop turn's Core Animation commit.
        drawInRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.drawInRefreshScheduled = false
                guard let renderer = self.renderer, self.pacing.drawsInCurrentRefresh(at: CACurrentMediaTime())
                else { return }
                if renderer.renderIfPending() { self.pacing.didDraw() }
            }
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let renderer else {
            invalidate()
            return
        }
        pacing.tick(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp)
        if renderer.renderIfPending() {
            pacing.didDraw()
            idleTicks = 0
        } else {
            idleTicks += 1
            if idleTicks >= 2 { link.isPaused = true }
        }
    }

    func invalidate() {
        link?.invalidate()
        link = nil
    }
    #else
    private var scheduled = false

    func request() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scheduled = false
                self.renderer?.renderIfPending()
            }
        }
    }

    func invalidate() {}
    #endif
}

/// The renderer's `os_signpost` intervals (DESIGN §12.3, on-device frame times): subsystem
/// `dev.nickv.iwez`, category `renderer`. Intervals cost a flag check while nothing records.
enum RendererSignposts {
    static let signposter = OSSignposter(subsystem: "dev.nickv.iwez", category: "renderer")
}
