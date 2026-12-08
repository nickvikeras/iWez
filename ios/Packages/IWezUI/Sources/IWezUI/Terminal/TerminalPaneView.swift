#if canImport(UIKit)
import IWezModel
import IWezRender
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The content area of the terminal (DESIGN §7.2): one pane drawn by IWezRender's
/// `MetalAtlasRenderer`, with the §7.3 content gestures (decided by `ContentGestureDecision`) and
/// native selection (§10.5). Nothing here resizes or zooms the remote pane; a single tap only
/// asks for the keyboard, a long-press selects text locally, and the only input a gesture sends
/// is wheel notches, while input is armed and the pane grabs the mouse (§4.3).
struct TerminalPaneView: UIViewRepresentable {
    let feed: TerminalPaneFeed
    let device: TerminalDeviceClass
    /// Gives the screen's commands (font size, §7.6) the view on display.
    let link: TerminalPaneViewLink
    /// A content swipe asked for a page; returns the haptic to play, nil when there is no page.
    let onPage: @MainActor (PageDirection) -> PageHaptic?
    /// A single tap on the content (raises the soft keyboard, §6.6).
    let onTap: @MainActor () -> Void
    /// The edit menu's "Copy visible / last N lines…" (the M1 copy sheet, §7.3).
    let onOpenCopySheet: @MainActor () -> Void
    /// A long-press, a selection handle drag or a tap on the selection began: a selection (or the
    /// edit menu with Select Visible) is in use in this pane, so the screen focuses it (§7.7, §10.5).
    let onSelectionBegan: @MainActor () -> Void
    /// A scroll, pan or page gesture began (true) or ended (false), for the key row's 0.3 s rule.
    let onScrollGesture: @MainActor (Bool) -> Void
    /// The two prototype gestures' Settings switches (§7.3).
    let gestureSettings: ContentGestureSettings
    /// Whether input is armed for this pane on this screen (§6.6), read when a drag begins.
    let inputArmed: @MainActor () -> Bool
    /// Wheel notches for this pane (§7.3, §4.3), to send under the armed grant.
    let onWheel: @MainActor ([InputItem]) -> Void
    /// The 2-finger tab swipe asked for a tab page (C5); returns the haptic to play, nil when
    /// there is no tab to page to.
    let onTabPage: @MainActor (PageDirection) -> PageHaptic?
    /// A pinch in past fit-width asked for the workspace overview (C5).
    let onOverview: @MainActor () -> Void
    /// A property, so covering or uncovering the view updates it.
    @Environment(\.isCoveredByAppLock) private var isCoveredByAppLock

    func makeUIView(context: Context) -> TerminalPaneUIView {
        let view = TerminalPaneUIView(feed: feed, device: device, onPage: onPage)
        update(view)
        // The newest view wins: during a page transition the outgoing view still updates.
        link.view = view
        return view
    }

    func updateUIView(_ view: TerminalPaneUIView, context: Context) {
        update(view)
        if link.view?.window == nil { link.view = view }
        view.setDevice(device)
        if view.feed !== feed { view.attach(feed) }
        view.hide(whileCovered: isCoveredByAppLock)
    }

    private func update(_ view: TerminalPaneUIView) {
        view.link = link
        view.onPage = onPage
        view.onTap = onTap
        view.onOpenCopySheet = onOpenCopySheet
        view.onSelectionBegan = onSelectionBegan
        view.onScrollGesture = onScrollGesture
        view.gestureSettings = gestureSettings
        view.inputArmed = inputArmed
        view.onWheel = onWheel
        view.onTabPage = onTabPage
        view.onOverview = onOverview
    }

    static func dismantleUIView(_ view: TerminalPaneUIView, coordinator: ()) {
        view.detach()
    }
}

/// The pane view on display, for commands that act on it (§7.6 font size, Cmd+C, the caret):
/// the newest view that claimed it (made, or moved into a window) and is still in a window
/// (``NewestClaim``). Weak: the view goes with its pane.
@MainActor
final class TerminalPaneViewLink {
    private var claims = NewestClaim<TerminalPaneUIView>()

    var view: TerminalPaneUIView? {
        get { claims.current { $0.window != nil } }
        set { if let newValue { claims.claim(newValue) } }
    }
}

extension PageHaptic {
    /// Plays the page haptic (§7.3) from `view`.
    @MainActor
    func play(in view: UIView) {
        UIImpactFeedbackGenerator(style: self == .boundary ? .heavy : .light, view: view).impactOccurred()
    }
}

/// Hosts a `TerminalSurfaceView` inside a clipping view and moves it for pans, scrollback and
/// zoom (§7.3 content gestures, §7.4 defaults), with a `TerminalSelectionView` over it for native
/// selection (§10.5).
@MainActor
final class TerminalPaneUIView: UIView {
    private(set) var feed: TerminalPaneFeed
    var onPage: @MainActor (PageDirection) -> PageHaptic?
    var onTap: @MainActor () -> Void = {}
    var onOpenCopySheet: @MainActor () -> Void = {} {
        didSet { selectionView.onOpenCopySheet = onOpenCopySheet }
    }
    var onSelectionBegan: @MainActor () -> Void = {}
    var onScrollGesture: @MainActor (Bool) -> Void = { _ in }
    var gestureSettings = ContentGestureSettings()
    var inputArmed: @MainActor () -> Bool = { false }
    var onWheel: @MainActor ([InputItem]) -> Void = { _ in }
    var onTabPage: @MainActor (PageDirection) -> PageHaptic? = { _ in nil }
    var onOverview: @MainActor () -> Void = {}
    /// The link of the screen whose pane this view shows; the view claims it on entering a window.
    weak var link: TerminalPaneViewLink?

    private let surface = TerminalSurfaceView(renderer: MetalAtlasRenderer())
    var renderer: MetalAtlasRenderer { surface.renderer }
    /// Native selection over the surface (§10.5); the gestures below drive it.
    let selectionView = TerminalSelectionView()
    private var device: TerminalDeviceClass
    private var viewport = TerminalViewport()
    /// nil until the pane's width and the view's size are known.
    private var zoomMode: TerminalZoomMode?
    /// The mode is the §7.4 default (not chosen by a double-tap or pinch), so it follows rotation.
    private var zoomModeIsDefault = true
    private var laidOutSize: CGSize = .zero

    private let gestureRules = TerminalGestureRules()
    private let oneFinger = TouchDownPanGestureRecognizer()
    private let twoFingers = TouchDownPanGestureRecognizer()
    private let pointerScroll = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()
    private let doubleTap = UITapGestureRecognizer()
    private let singleTap = UITapGestureRecognizer()
    private let longPress = UILongPressGestureRecognizer()
    /// Drags a selection handle; begins only on a handle (§10.5).
    private let handleDrag = TouchDownPanGestureRecognizer()
    /// Scroll, pan and page gestures in progress (one finger, two fingers, trackpad).
    private var activeScrollGestures = 0
    /// The visible text VoiceOver last heard about, and when (§12.2).
    private var announcedText: String?
    private var lastLayoutAnnouncement: ContinuousClock.Instant?
    /// The decision the 1-finger drag in progress was classified with, and what it does.
    private var dragDecision: ContentGestureDecision?
    private var drag = ContentDrag.none
    private var pageTranslation = CGPoint.zero
    private var pageHeld: TimeInterval = 0
    /// The wheel drag in progress: its travel short of a notch, and the live-viewport cell where
    /// it went down, which every notch of the drag reports (a wheel's pointer does not move).
    private var wheelNotches = WheelNotches()
    private var wheelCell: (column: UInt16, row: UInt16) = (0, 0)
    /// The 2-finger drag in progress.
    private var twoFingerDrag: TwoFingerDrag?
    private var isPinching = false
    private var pinchFocal = CGPoint.zero
    private var pinchOrigin = CGPoint.zero
    /// The live pinch scale, which the selection's geometry follows until the pinch ends.
    private var pinchScale: CGFloat = 1
    /// The font size and the view's position and cursor following when the pinch began, to
    /// decide the overview and to put the view back when it opens.
    private var pinchStartFontSize: CGFloat = 0
    private var pinchStartViewport = TerminalViewport()
    private var momentum = CGPoint.zero
    private var momentumLink: CADisplayLink?

    init(feed: TerminalPaneFeed, device: TerminalDeviceClass, onPage: @escaping @MainActor (PageDirection) -> PageHaptic?) {
        self.feed = feed
        self.device = device
        self.onPage = onPage
        super.init(frame: .zero)
        clipsToBounds = true
        // The renderer's container masks itself; a pinch scales it past the surface's bounds.
        surface.clipsToBounds = false
        surface.isUserInteractionEnabled = false
        addSubview(surface)
        selectionView.rowsOnScreen = { [weak self] in self?.rowsOnScreen ?? (0, 0) }
        addSubview(selectionView)
        accessibilityIdentifier = "terminal.content"
        installGestures()
        attach(feed)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Feed

    func attach(_ newFeed: TerminalPaneFeed) {
        let id = ObjectIdentifier(self)
        if newFeed !== feed { feed.stopObserving(id) }
        feed = newFeed
        newFeed.observe(id, TerminalPaneFeed.Observer(
            rows: { [weak self] store, changes in self?.show(store: store, changes: changes) },
            palette: { [weak self] palette in self?.setPalette(palette) }))
        zoomMode = nil
        zoomModeIsDefault = true
        viewport = TerminalViewport()
        selectionView.clearSelection()
        stopMomentum()
        renderer.setPalette(newFeed.palette)
        renderer.setImages(newFeed.imageCache) { [weak newFeed] id in newFeed?.requestImage(id: id) }
        var everything = PaneRowStore.Changes()
        everything.epochChanged = true
        show(store: newFeed.store, changes: everything)
        updateBackground()
    }

    func detach() {
        stopMomentum()
        feed.stopObserving(ObjectIdentifier(self))
    }

    func setDevice(_ newDevice: TerminalDeviceClass) {
        guard newDevice != device else { return }
        device = newDevice
        if zoomModeIsDefault { applyDefaultZoom() }
    }

    private func show(store: PaneRowStore, changes: PaneRowStore.Changes) {
        let previous = renderer.store
        surface.update(store: store, changes: changes)
        selectionView.update(store: store)
        if changes.modesChanged { updateBackground() }
        if zoomMode == nil || (zoomModeIsDefault && store.cols != previous.cols) {
            applyDefaultZoom()
        } else if zoomMode == .fitWidth, store.cols != previous.cols {
            setZoom(.fitWidth, isDefault: false)
        }
        refreshViewport()
        if changes.epochChanged || !previous.hasFrame || previous.layoutEpoch != store.layoutEpoch {
            viewport.returnToLiveBottom()
        } else {
            // A view scrolled back stays on its stable rows while the live bottom moves on.
            viewport.liveViewportMoved(byRows: Int(clamping: store.top &- previous.top))
        }
        if viewport.followsCursor, changes.cursorChanged || changes.viewportChanged || changes.epochChanged {
            revealCursor()
        }
        applyLayout()
        announceRowsIfChanged()
    }

    private func setPalette(_ palette: TerminalPalette) {
        renderer.setPalette(palette)
        updateBackground()
    }

    private func updateBackground() {
        let rgb = renderer.palette.defaultBackground(modeBits: renderer.store.modeBits)
        backgroundColor = UIColor(cgColor: TerminalPalette.cgColor(rgb))
    }

    // MARK: Zoom (§7.4)

    private func applyDefaultZoom() {
        guard renderer.store.cols > 0, bounds.width > 0 else { return }
        let mode = TerminalZoom.defaultMode(
            device: device, columns: renderer.store.cols, width: bounds.width, scale: renderer.displayScale)
        setZoom(mode, isDefault: true)
    }

    private func setZoom(_ mode: TerminalZoomMode, isDefault: Bool) {
        guard renderer.store.cols > 0, bounds.width > 0 else { return }
        zoomMode = mode
        zoomModeIsDefault = isDefault
        let size = TerminalZoom.fontSize(
            for: mode, current: renderer.fontSize, columns: renderer.store.cols, width: bounds.width,
            scale: renderer.displayScale)
        setFontSize(size)
        viewport.setCursorFollowingMode(TerminalZoom.followsCursor(mode))
        refreshViewport()
        viewport.showBottomLeft()
        if viewport.followsCursor { revealCursor() }
        applyLayout()
    }

    /// Changes the font; while rows are on screen the old rows are scaled to the new size until
    /// the rows drawn at that size replace them (one redraw, §6.5).
    private func setFontSize(_ size: CGFloat) {
        guard abs(size - renderer.fontSize) > 0.001 else { return }
        if renderer.store.hasFrame, window != nil {
            renderer.setGestureScale(size / renderer.fontSize)
            renderer.endGesture()
        } else {
            surface.setFontSize(size)
        }
    }

    /// Cmd+= / Cmd+- (§7.6): one point larger or smaller, a local zoom like a pinch, keeping the
    /// middle of the view in place.
    func stepFontSize(larger: Bool) {
        guard renderer.store.cols > 0, bounds.width > 0, !isPinching else { return }
        let size = TerminalZoom.steppedFontSize(renderer.fontSize, larger: larger)
        guard abs(size - renderer.fontSize) > 0.001 else { return }
        stopMomentum()
        let previousCellWidth = renderer.metrics.cellWidth
        setFontSize(size)
        zoomMode = .pinched
        zoomModeIsDefault = false
        viewport.setCursorFollowingMode(TerminalZoom.followsCursor(.pinched))
        viewport.rescale(
            by: renderer.metrics.cellWidth / previousCellWidth, around: CGPoint(x: bounds.midX, y: bounds.midY),
            contentSize: renderer.contentSize, cellWidth: renderer.metrics.cellWidth,
            cellHeight: renderer.metrics.cellHeight, maxScrollbackRows: renderer.maxScrollOffset)
        applyLayout()
    }

    /// Cmd+0 (§7.6): back to the §7.4 default mode, which then follows rotation again.
    func resetFontSize() {
        guard !isPinching else { return }
        stopMomentum()
        zoomModeIsDefault = true
        applyDefaultZoom()
    }

    /// The cells a resize to phone asks for when this view's pane shows alone in `contentArea`,
    /// at this view's phone font (§10.6, `TerminalZoom.phoneFitSize`); nil before layout.
    func phoneFitSize(contentArea: CGSize) -> TerminalSize? {
        TerminalZoom.phoneFitSize(
            contentArea: contentArea, mode: zoomMode, current: renderer.fontSize, scale: renderer.displayScale)
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != laidOutSize {
            laidOutSize = bounds.size
            if zoomModeIsDefault {
                applyDefaultZoom()
            } else if zoomMode == .fitWidth {
                setZoom(.fitWidth, isDefault: false)
            }
        }
        selectionView.frame = bounds
        refreshViewport()
        applyLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopMomentum() } else { link?.view = self }
    }

    private func refreshViewport() {
        viewport.update(
            viewSize: bounds.size, contentSize: renderer.contentSize, cellWidth: renderer.metrics.cellWidth,
            cellHeight: renderer.metrics.cellHeight, maxScrollbackRows: renderer.maxScrollOffset)
        viewport.setRowsInUse(TerminalViewport.rowsInUse(of: renderer.store))
    }

    private func applyLayout() {
        guard !isPinching else { return }
        surface.frame = CGRect(origin: viewport.surfaceOrigin, size: renderer.contentSize)
        renderer.setScrollOffset(rows: viewport.scrollbackRows)
        updateVisibleRect(scale: 1)
        updateSelectionGeometry()
        requestScrollbackIfNeeded()
    }

    /// Tells the renderer which part of the grid the view shows (§6.5): the view's bounds in the
    /// surface's coordinates, mapped back through a pinch's `scale`.
    private func updateVisibleRect(scale: CGFloat) {
        let origin = surface.frame.origin
        renderer.setVisibleRect(CGRect(
            x: (bounds.minX - origin.x) / scale, y: (bounds.minY - origin.y) / scale,
            width: bounds.width / scale, height: bounds.height / scale))
    }

    /// Tells the selection where the rows are on screen: the surface's origin, the cell size
    /// scaled by a pinch in progress, and the displayed top row.
    private func updateSelectionGeometry() {
        selectionView.update(geometry: selectionGeometry)
    }

    private var selectionGeometry: TerminalSelectionGeometry {
        let metrics = renderer.metrics
        let scale = isPinching ? pinchScale : 1
        return TerminalSelectionGeometry(
            origin: surface.frame.origin, cellWidth: metrics.cellWidth * scale, cellHeight: metrics.cellHeight * scale,
            displayTop: renderer.displayTop, viewSize: bounds.size)
    }

    private func revealCursor() {
        let store = renderer.store
        guard store.hasFrame else { return }
        let row = Int(clamping: store.cursor.row - store.top)
        guard (0..<store.rows).contains(row) else { return }
        viewport.reveal(column: store.cursor.x, row: row)
    }

    /// Local scrollback (§7.3): asks for older rows as rows the store lacks come near the display.
    private func requestScrollbackIfNeeded() {
        guard !viewport.isLive else { return }
        let visibleRows = Int((bounds.height / max(renderer.metrics.cellHeight, 1)).rounded(.up))
        guard let request = ScrollbackPlanner.request(
            displayTop: renderer.displayTop, visibleRows: visibleRows, store: renderer.store)
        else { return }
        feed.fetchScrollback(beforeRow: request.beforeRow, count: request.count)
    }

    // MARK: Gestures (§7.3)

    private func installGestures() {
        gestureRules.owner = self
        let direct = [NSNumber(value: UITouch.TouchType.direct.rawValue)]

        oneFinger.addTarget(self, action: #selector(handleOneFinger(_:)))
        oneFinger.maximumNumberOfTouches = 1
        oneFinger.allowedTouchTypes = direct

        twoFingers.addTarget(self, action: #selector(handleFreePan(_:)))
        twoFingers.minimumNumberOfTouches = 2
        twoFingers.maximumNumberOfTouches = 2

        // Trackpad and mouse-wheel scrolling only pans or scrolls (§7.3 iPad).
        pointerScroll.addTarget(self, action: #selector(handleFreePan(_:)))
        pointerScroll.allowedTouchTypes = []
        pointerScroll.allowedScrollTypesMask = .all

        pinch.addTarget(self, action: #selector(handlePinch(_:)))

        doubleTap.addTarget(self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2

        // A long-press beats a flick (§7.3): it selects the word under the finger, and moving
        // on extends the selection by words (§10.5).
        longPress.addTarget(self, action: #selector(handleLongPress(_:)))
        longPress.allowedTouchTypes = direct

        // Begins only when the touch went down on a selection handle; the 1-finger pan and the
        // long-press stand aside for it then (`shouldBegin`).
        handleDrag.addTarget(self, action: #selector(handleSelectionHandleDrag(_:)))
        handleDrag.maximumNumberOfTouches = 1

        // A single tap waits for the double-tap to fail, so a zoom toggle never raises the keyboard.
        singleTap.addTarget(self, action: #selector(handleSingleTap(_:)))
        singleTap.require(toFail: doubleTap)
        singleTap.require(toFail: longPress)

        for recognizer in [oneFinger, twoFingers, pointerScroll, pinch, doubleTap, longPress, handleDrag, singleTap]
            as [UIGestureRecognizer]
        {
            recognizer.delegate = gestureRules
            addGestureRecognizer(recognizer)
        }
    }

    /// Counts the scroll, pan and page gestures in progress and reports the first to begin and the
    /// last to end (the key row's 0.3 s rule, §6.6).
    private func scrollGesture(_ recognizer: UIGestureRecognizer) {
        switch recognizer.state {
        case .began:
            activeScrollGestures += 1
            if activeScrollGestures == 1 { onScrollGesture(true) }
        case .ended, .cancelled:
            guard activeScrollGestures > 0 else { return }
            activeScrollGestures -= 1
            if activeScrollGestures == 0 { onScrollGesture(false) }
        default:
            break
        }
    }

    /// Whether `recognizer` may begin (the edge rules, §7.3), judged from the window point where
    /// its touches went down (see `dragFromTouchDown`). A touch on a selection handle belongs to
    /// the handle drag alone.
    fileprivate func shouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        if recognizer === handleDrag { return touchedHandle(recognizer) != nil }
        if recognizer === oneFinger || recognizer === longPress, touchedHandle(recognizer) != nil { return false }
        guard let pan = recognizer as? UIPanGestureRecognizer, pan !== pointerScroll, let window else { return true }
        let drag = dragFromTouchDown(pan, in: window)
        return PagingGesture.accepts(start: drag.start, windowSize: window.bounds.size, axis: drag.axis)
    }

    /// The selection handle under the point where `recognizer`'s touch went down (a pan's
    /// recorded touch-down, or where a long-press is).
    private func touchedHandle(_ recognizer: UIGestureRecognizer) -> TerminalSelectionGeometry.Handle? {
        guard selectionView.hasSelection else { return nil }
        return selectionView.handle(at: touchDownPoint(recognizer))
    }

    private func touchDownPoint(_ recognizer: UIGestureRecognizer) -> CGPoint {
        guard let windowPoint = (recognizer as? TouchDownPanGestureRecognizer)?.touchDown.start
        else { return recognizer.location(in: self) }
        return convert(windowPoint, from: nil)
    }

    /// Where `pan`'s touches went down (window points; for two fingers, their centroid, the point
    /// `location(in:)` reports) and the axis of the movement since then. A pan's own translation
    /// when it asks to begin, and when it begins, does not cover all the movement since touch-down
    /// and can be zero, so neither the start nor the axis comes from it.
    private func dragFromTouchDown(_ pan: UIPanGestureRecognizer, in window: UIWindow) -> (start: CGPoint, axis: PagingGesture.Axis) {
        let location = pan.location(in: window)
        let translation = pan.translation(in: window)
        let start = (pan as? TouchDownPanGestureRecognizer)?.touchDown.start
            ?? CGPoint(x: location.x - translation.x, y: location.y - translation.y)
        return (start, PagingGesture.axis(from: start, to: location))
    }

    fileprivate func allowsSimultaneous(_ first: UIGestureRecognizer, _ second: UIGestureRecognizer) -> Bool {
        let pair: Set<ObjectIdentifier> = [ObjectIdentifier(first), ObjectIdentifier(second)]
        return pair == [ObjectIdentifier(pinch), ObjectIdentifier(twoFingers)]
    }

    /// Time the touch that may start a 1-finger drag went down.
    fileprivate var oneFingerTouchDown: TimeInterval = 0

    fileprivate func isOneFinger(_ recognizer: UIGestureRecognizer) -> Bool { recognizer === oneFinger }

    /// The content gestures' decision from the view as it is now (§7.3); the agent-run exercise
    /// reads it for what a gesture should do.
    var gestureDecision: ContentGestureDecision {
        ContentGestureDecision(
            device: device, canPanHorizontally: viewport.canPanHorizontally, inputArmed: inputArmed(),
            mouseGrabbed: ContentGestureDecision.mouseGrabbed(modeBits: renderer.store.modeBits),
            settings: gestureSettings)
    }

    /// One finger: local scrollback or wheel notches vertically, a pan or a page horizontally.
    /// Internal so the agent-run exercise can drive it with a recognizer of its own.
    @objc func handleOneFinger(_ recognizer: UIPanGestureRecognizer) {
        scrollGesture(recognizer)
        switch recognizer.state {
        case .began:
            stopMomentum()
            // Scrolling, panning or paging ends a selection (§10.5).
            selectionView.clearSelection()
            let axis = window.map { dragFromTouchDown(recognizer, in: $0).axis }
                ?? PagingGesture.axis(from: .zero, to: recognizer.translation(in: self))
            let decision = gestureDecision
            dragDecision = decision
            drag = decision.oneFingerDrag(axis: axis)
            switch drag {
            case .page:
                pageTranslation = .zero
                pageHeld = ProcessInfo.processInfo.systemUptime - oneFingerTouchDown
            case .wheel:
                wheelNotches = WheelNotches()
                wheelCell = liveCell(at: touchDownPoint(recognizer))
            default:
                break
            }
            moveOneFinger(recognizer)
        case .changed:
            moveOneFinger(recognizer)
        case .ended:
            moveOneFinger(recognizer)
            let release = dragDecision?.release(
                drag, translation: pageTranslation, velocity: recognizer.velocity(in: self), width: bounds.width,
                heldBeforeMoving: pageHeld) ?? .none
            finish(release)
            drag = .none
            dragDecision = nil
        case .cancelled, .failed:
            drag = .none
            dragDecision = nil
        default:
            break
        }
    }

    private func moveOneFinger(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        switch drag {
        case .scroll: viewport.scroll(by: translation.y)
        case .pan: viewport.pan(by: translation.x)
        case .page:
            pageTranslation.x += translation.x
            pageTranslation.y += translation.y
            return
        case .wheel:
            if let notches = wheelNotches.add(travel: translation.y, cellHeight: renderer.metrics.cellHeight) {
                onWheel(WheelNotches.items(notches.direction, count: notches.count, at: wheelCell))
            }
            return
        case .freePan, .tabPage, .none: return
        }
        applyLayout()
    }

    /// The live-viewport cell under `point` (§7.3 wheel notches), clamped into the pane.
    private func liveCell(at point: CGPoint) -> (column: UInt16, row: UInt16) {
        let store = renderer.store
        let cell = selectionGeometry.cell(at: point, in: store)
        return WheelNotches.liveCell(
            stableRow: cell.row, column: cell.column, liveTop: store.top, columns: store.cols, rows: store.rows)
    }

    /// Carries out what a finished drag asks for.
    private func finish(_ release: ContentRelease) {
        switch release {
        case let .momentum(velocity):
            startMomentum(velocity)
        case let .page(direction):
            onPage(direction)?.play(in: self)
        case let .tabPage(direction):
            onTabPage(direction)?.play(in: self)
        case .none:
            break
        }
    }

    @objc private func handleFreePan(_ recognizer: UIPanGestureRecognizer) {
        freePanGesture(recognizer, twoFingers: recognizer === twoFingers)
    }

    /// Two fingers or a trackpad: a local pan and scroll. With the 2-finger tab swipe on, a
    /// 2-finger drag that can page tabs locks its axis first, and a horizontal one pages tabs
    /// instead (§7.3). A trackpad scroll ends a selection at once; a two-finger drag ends it when
    /// it lifts, unless it was part of a pinch (which keeps the selection, §10.5). Internal so the
    /// agent-run exercise can drive it with a recognizer of its own.
    func freePanGesture(_ recognizer: UIPanGestureRecognizer, twoFingers isTwoFingers: Bool) {
        scrollGesture(recognizer)
        switch recognizer.state {
        case .began:
            stopMomentum()
            if isTwoFingers {
                twoFingerDrag = TwoFingerDrag(decision: gestureDecision, pinching: isPinching)
            } else {
                selectionView.clearSelection()
            }
            fallthrough
        case .changed, .ended:
            let translation = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            if isTwoFingers {
                if let pan = twoFingerDrag?.move(by: translation) { freePan(by: pan) }
            } else {
                freePan(by: translation)
            }
            if recognizer.state == .ended {
                let velocity = recognizer.velocity(in: self)
                if isTwoFingers {
                    if twoFingerDrag?.pinched != true { selectionView.clearSelection() }
                    finish(twoFingerDrag?.release(velocity: velocity, width: bounds.width) ?? .none)
                    twoFingerDrag = nil
                } else {
                    startMomentum(velocity)
                }
            }
        case .cancelled:
            if isTwoFingers {
                if twoFingerDrag?.pinched != true { selectionView.clearSelection() }
                twoFingerDrag = nil
            }
        default:
            break
        }
    }

    private func freePan(by translation: CGPoint) {
        viewport.pan(by: translation.x)
        viewport.scroll(by: translation.y)
        applyLayout()
    }

    /// Visual zoom only (§7.3): the renderer scales its container during the pinch and draws
    /// once at the new size when it ends. With pinch-to-overview on, a pinch that ends well
    /// below fit-width opens the overview instead and leaves the zoom as it was. Internal so the
    /// agent-run exercise can drive it with a recognizer of its own.
    @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            stopMomentum()
            isPinching = true
            twoFingerDrag?.pinchBegan()
            pinchStartFontSize = renderer.fontSize
            pinchStartViewport = viewport
            viewport.stopFollowingCursor()
            pinchFocal = recognizer.location(in: self)
            pinchOrigin = surface.frame.origin
            fallthrough
        case .changed:
            let scale = TerminalZoom.clampedPinchScale(recognizer.scale, fontSize: renderer.fontSize)
            renderer.setGestureScale(scale)
            surface.frame.origin = CGPoint(
                x: pinchFocal.x - (pinchFocal.x - pinchOrigin.x) * scale,
                y: pinchFocal.y - (pinchFocal.y - pinchOrigin.y) * scale)
            pinchScale = scale
            updateVisibleRect(scale: scale)
            updateSelectionGeometry()
        case .ended, .cancelled, .failed:
            guard isPinching else { return }
            if recognizer.state == .ended, pinchRelease(scale: recognizer.scale) == .overview {
                restoreZoomBeforePinch()
                onOverview()
                return
            }
            let previousCellWidth = renderer.metrics.cellWidth
            renderer.endGesture()
            isPinching = false
            zoomMode = .pinched
            viewport.setCursorFollowingMode(TerminalZoom.followsCursor(.pinched))
            zoomModeIsDefault = false
            viewport.rescale(
                by: renderer.metrics.cellWidth / previousCellWidth, around: pinchFocal,
                contentSize: renderer.contentSize, cellWidth: renderer.metrics.cellWidth,
                cellHeight: renderer.metrics.cellHeight, maxScrollbackRows: renderer.maxScrollOffset)
            applyLayout()
        default:
            break
        }
    }

    /// What a pinch ending at the recognizer's `scale` does: the size it asks for, before the
    /// pinch limits, against the fit-width size.
    private func pinchRelease(scale: CGFloat) -> PinchRelease {
        guard renderer.store.cols > 0, bounds.width > 0 else { return .zoom }
        let fit = TerminalZoom.fitWidthFontSize(
            columns: renderer.store.cols, width: bounds.width, scale: renderer.displayScale)
        return gestureDecision.pinchRelease(requestedFontSize: pinchStartFontSize * scale, fitWidthFontSize: fit)
    }

    /// Drops the pinch's scale and stops the 2-finger drag it took part in: the size, position
    /// and cursor following are what they were before it. Rows that arrived meanwhile shift a view
    /// scrolled back into the scrollback by as many rows.
    private func restoreZoomBeforePinch() {
        stopMomentum()
        twoFingerDrag?.pinchOpenedOverview()
        renderer.setGestureScale(1)
        renderer.endGesture()
        isPinching = false
        pinchScale = 1
        refreshViewport()
        viewport.restorePosition(from: pinchStartViewport)
        if viewport.followsCursor { revealCursor() }
        applyLayout()
    }

    /// Toggles fit-width and 1:1 with follow-cursor (§7.3). Internal so the agent-run exercise
    /// can drive it with a recognizer of its own.
    @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        stopMomentum()
        setZoom(TerminalZoom.toggled(zoomMode ?? .fitWidth), isDefault: false)
    }

    /// Raises the soft keyboard (§6.6); the screen decides whether it may. With a selection on
    /// screen a tap on it (or a handle) shows its menu again and focuses this pane like the start
    /// of a selection, and a tap elsewhere ends it.
    /// Internal so the agent-run exercise can drive it with a recognizer of its own.
    @objc func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        if selectionView.hasSelection {
            let point = recognizer.location(in: self)
            if selectionView.selectionContains(point) || selectionView.handle(at: point) != nil {
                onSelectionBegan()
                selectionView.presentMenu(at: nil)
            } else {
                selectionView.clearSelection()
            }
            return
        }
        onTap()
    }

    /// Selection (§7.3 long-press, §10.5): the word under the finger, extended by words as it
    /// moves; the edit menu when it lifts. On an empty row the menu comes up alone, with Select
    /// Visible and the M1 copy sheet.
    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        longPress(recognizer.state, at: recognizer.location(in: self))
    }

    /// A long-press in `state` at `point` (view coordinates); the recognizer's handler, and the
    /// agent-run exercise's way to select.
    func longPress(_ state: UIGestureRecognizer.State, at point: CGPoint) {
        switch state {
        case .began:
            stopMomentum()
            onSelectionBegan()
            if !selectionView.beginPress(at: point) { selectionView.clearSelection() }
        case .changed:
            selectionView.movePress(to: point)
        case .ended:
            selectionView.endPress(at: point)
        case .cancelled, .failed:
            selectionView.cancelPress()
        default:
            break
        }
    }

    /// Moves the selection end whose handle the touch went down on (§10.5).
    @objc private func handleSelectionHandleDrag(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            stopMomentum()
            let start = touchDownPoint(recognizer)
            guard let handle = selectionView.handle(at: start) else { return }
            onSelectionBegan()
            selectionView.beginHandleDrag(handle, at: start)
            selectionView.moveHandleDrag(to: recognizer.location(in: self))
        case .changed:
            selectionView.moveHandleDrag(to: recognizer.location(in: self))
        case .ended, .cancelled, .failed:
            selectionView.endHandleDrag()
        default:
            break
        }
    }

    // MARK: Momentum (the only animation; the display link runs only while it lasts)

    /// Continues a drag that ended with `velocity`; a slow end settles the view at once.
    private func startMomentum(_ velocity: CGPoint) {
        guard hypot(velocity.x, velocity.y) > 60 else {
            settleScroll()
            return
        }
        momentum = velocity
        guard momentumLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(stepMomentum(_:)))
        link.add(to: .main, forMode: .common)
        momentumLink = link
    }

    private func stopMomentum() {
        momentumLink?.invalidate()
        momentumLink = nil
        momentum = .zero
    }

    @objc private func stepMomentum(_ link: CADisplayLink) {
        let elapsed = min(max(link.targetTimestamp - link.timestamp, 1.0 / 240), 1.0 / 30)
        let before = viewport
        viewport.pan(by: momentum.x * elapsed)
        viewport.scroll(by: momentum.y * elapsed)
        // UIScrollView's normal deceleration: 0.998 per millisecond.
        let decay = pow(0.998, elapsed * 1000)
        momentum = CGPoint(x: momentum.x * decay, y: momentum.y * decay)
        applyLayout()
        if viewport == before || hypot(momentum.x, momentum.y) < 20 {
            stopMomentum()
            settleScroll()
        }
    }

    /// A scroll ended: a view showing the live bottom lands exactly on it.
    private func settleScroll() {
        viewport.settle()
        applyLayout()
    }

    // MARK: VoiceOver (§12.2)
    // While the app lock covers the view (`hide(whileCovered:)` hides it), it is no element, reads
    // nothing and has no children: the host's accessibility node still asks these getters, and
    // without an element of its own the view would offer its subviews instead, among them the
    // selection view, a `UITextInput` whose text is the pane's rows (§6.3).

    override var isAccessibilityElement: Bool {
        get { !isHidden }
        set { super.isAccessibilityElement = newValue }
    }

    override var accessibilityElements: [Any]? {
        get { isHidden ? [] : super.accessibilityElements }
        set { super.accessibilityElements = newValue }
    }

    override var automationElements: [Any]? {
        get { isHidden ? [] : super.automationElements }
        set { super.automationElements = newValue }
    }

    override var accessibilityIdentifier: String? {
        get { isHidden ? nil : super.accessibilityIdentifier }
        set { super.accessibilityIdentifier = newValue }
    }

    override var accessibilityTraits: UIAccessibilityTraits {
        get { isHidden ? [] : [.staticText, .updatesFrequently] }
        set { super.accessibilityTraits = newValue }
    }

    /// VoiceOver hears of new rows at most this often; `.updatesFrequently` covers the rest.
    private static let announcementInterval: Duration = .seconds(1)

    override var accessibilityLabel: String? {
        get { isHidden ? nil : "Terminal" }
        set { super.accessibilityLabel = newValue }
    }

    /// The text of the rows on screen, one line per row, trailing blanks and blank bottom rows
    /// dropped.
    override var accessibilityValue: String? {
        get { isHidden ? nil : visibleText }
        set { super.accessibilityValue = newValue }
    }

    private var visibleText: String {
        let top = renderer.displayTop
        var lines = viewport.visibleRows.map { row in
            let text = renderer.store.row(top + Int64(row))?.text ?? ""
            return text.lastIndex(where: { !$0.isWhitespace }).map { String(text[...$0]) } ?? ""
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// The stable row at the top of the view and how many rows the view shows (partly shown rows
    /// included): what "Copy visible" and Cmd+C without a selection copy (§7.3).
    var rowsOnScreen: (top: Int64, count: Int) {
        let rows = viewport.visibleRows
        return (renderer.displayTop + Int64(rows.lowerBound), rows.count)
    }

    /// Cmd+C with a selection on screen (§7.6, §10.5): puts the selected text on the pasteboard;
    /// false when there is no selection.
    func copySelection() -> Bool {
        selectionView.copySelection()
    }

    /// The terminal cursor's cell in `view`'s coordinates, nil while the cursor is off screen:
    /// where dictation and the keyboard's candidate UI appear (§10.5 "dictation at the cursor").
    func cursorRect(in view: UIView) -> CGRect? {
        guard let window, view.window === window,
              let rect = selectionGeometry.cursorRect(of: renderer.store)
        else { return nil }
        return convert(rect, to: view)
    }

    /// Tells VoiceOver the rows changed, while it runs, when the visible text differs from what it
    /// was last told, at most once per `announcementInterval`.
    private func announceRowsIfChanged() {
        guard UIAccessibility.isVoiceOverRunning, window != nil, !isHidden else { return }
        let now = ContinuousClock.now
        if let last = lastLayoutAnnouncement, now - last < Self.announcementInterval { return }
        let text = visibleText
        guard text != announcedText else { return }
        announcedText = text
        lastLayoutAnnouncement = now
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }
}

/// The content gestures' delegate: edge rules, the touch-down time for the long-press rule, and
/// pinching while panning with two fingers.
@MainActor
private final class TerminalGestureRules: NSObject, UIGestureRecognizerDelegate {
    weak var owner: TerminalPaneUIView?

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        owner?.shouldBegin(recognizer) ?? false
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let owner, owner.isOneFinger(recognizer) { owner.oneFingerTouchDown = touch.timestamp }
        return true
    }

    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        owner?.allowsSimultaneous(recognizer, other) ?? false
    }
}

/// A pan that remembers where its touches went down (`PanTouchDown`): every touch it receives
/// before it begins, up to `maximumNumberOfTouches`, forgotten when UIKit resets it after the
/// gesture ends, fails or is cancelled.
@MainActor
private final class TouchDownPanGestureRecognizer: UIPanGestureRecognizer {
    private(set) var touchDown = PanTouchDown()

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible {
            for touch in touches {
                touchDown.touchWentDown(at: touch.location(in: nil), maximumTouches: maximumNumberOfTouches)
            }
        }
        super.touchesBegan(touches, with: event)
    }

    override func reset() {
        super.reset()
        touchDown.reset()
    }
}
#endif
