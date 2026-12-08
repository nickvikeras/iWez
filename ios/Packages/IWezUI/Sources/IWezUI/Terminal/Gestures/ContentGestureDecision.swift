import CoreGraphics
import Foundation
import IWezModel
import IWezRender

/// What a drag on the terminal content does (DESIGN §7.3 content gestures).
enum ContentDrag: Sendable, Hashable {
    /// Local scrollback (`GetLines`), vertical only.
    case scroll
    /// Wheel notches to the pane (§4.3 wheel-only `SendMouseEvent`); the view does not move.
    case wheel
    /// A local horizontal pan of a zoomed view.
    case pan
    /// Two fingers or a trackpad: a local pan and scroll on both axes.
    case freePan
    /// The next or previous pane once the drag ends (1 finger, fit-width, not on iPad).
    case page
    /// The next or previous tab once the drag ends (the 2-finger tab swipe, behind its switch).
    case tabPage
    /// Nothing.
    case none
}

/// What a finished content drag asks for.
enum ContentRelease: Sendable, Hashable {
    /// Keep moving the view with this velocity (points per second).
    case momentum(CGPoint)
    /// Page to the next or previous pane.
    case page(PageDirection)
    /// Page to the next or previous tab.
    case tabPage(PageDirection)
    /// Nothing more.
    case none
}

/// What a finished pinch does.
enum PinchRelease: Sendable, Hashable {
    /// Keep the size the pinch left (§7.3 visual zoom).
    case zoom
    /// Open the workspace overview and put the size back to what it was before the pinch.
    case overview
}

/// The Settings switches of the two prototype content gestures (§7.3 "deferred behind an
/// on-device prototype"). Both off keeps the §7.3 table as it is.
struct ContentGestureSettings: Sendable, Hashable {
    /// A 2-finger horizontal swipe pages tabs while the view cannot pan horizontally.
    var twoFingerTabSwipe = false
    /// Pinching in well past fit-width opens the workspace overview.
    var pinchToOverview = false

    init(twoFingerTabSwipe: Bool = false, pinchToOverview: Bool = false) {
        self.twoFingerTabSwipe = twoFingerTabSwipe
        self.pinchToOverview = pinchToOverview
    }

    /// The switches as Settings has them (`AppSettings`).
    @MainActor
    init(_ settings: AppSettings) {
        self.init(twoFingerTabSwipe: settings.twoFingerTabSwipe, pinchToOverview: settings.pinchToOverview)
    }
}

/// Decides what the §7.3 content gestures do, from the view's state when a gesture begins or
/// ends. With both `settings` switches off it is the §7.3 table:
///
/// | Gesture | Action |
/// |---|---|
/// | 1-finger vertical | local scrollback; wheel notches while input is armed for the pane and it has `MOUSE_GRABBED` |
/// | 1-finger horizontal | a local pan when the view can pan horizontally, else a pane page (not on iPad) |
/// | 2 fingers | a local pan and scroll |
/// | Pinch | visual zoom |
///
/// With `twoFingerTabSwipe` on, a 2-finger drag that locks to the horizontal axis pages tabs
/// instead, but only while the view cannot pan horizontally (fit-width or smaller) and not on
/// iPad (§7.3 "iPad: no content swipes"); a vertical one still scrolls. With `pinchToOverview`
/// on, a pinch whose requested size ends below `overviewFraction` of the fit-width size opens the
/// overview (`ux.md` §2 "pinch in past fit-to-screen").
struct ContentGestureDecision: Sendable, Hashable {
    /// A 2-finger drag decides its axis after this much movement (`ux.md` §2: axis lock after 10 pt).
    static let axisLockDistance: CGFloat = 10
    /// A pinch opens the overview when the size it asks for is below this fraction of the
    /// fit-width size: a clear margin past fit-width, so a pinch back to fit-width only zooms.
    static let overviewFraction: CGFloat = 0.8

    var device: TerminalDeviceClass
    /// The content is wider than the view (zoomed in past fit-width).
    var canPanHorizontally: Bool
    /// Input is armed for this pane on this screen (§6.6).
    var inputArmed: Bool
    /// The pane reports `MODE_MOUSE_GRABBED` (§7.3).
    var mouseGrabbed: Bool
    var settings: ContentGestureSettings

    init(
        device: TerminalDeviceClass, canPanHorizontally: Bool, inputArmed: Bool, mouseGrabbed: Bool,
        settings: ContentGestureSettings
    ) {
        self.device = device
        self.canPanHorizontally = canPanHorizontally
        self.inputArmed = inputArmed
        self.mouseGrabbed = mouseGrabbed
        self.settings = settings
    }

    /// Whether the pane's `modeBits` hold `MODE_MOUSE_GRABBED`.
    static func mouseGrabbed(modeBits: UInt8) -> Bool {
        modeBits & PaneFrame.modeMouseGrabbed != 0
    }

    /// A 1-finger drag that locked to `axis`.
    func oneFingerDrag(axis: PagingGesture.Axis) -> ContentDrag {
        switch axis {
        case .vertical:
            return inputArmed && mouseGrabbed ? .wheel : .scroll
        case .horizontal:
            if canPanHorizontally { return .pan }
            return device.pagesWithContentSwipes ? .page : .none
        }
    }

    /// Whether a 2-finger drag must lock its axis before it moves anything: only when it could
    /// become a tab swipe. Otherwise it is a free pan from its first movement.
    func twoFingerDragNeedsAxis(pinching: Bool) -> Bool {
        settings.twoFingerTabSwipe && !canPanHorizontally && device.pagesWithContentSwipes && !pinching
    }

    /// The axis a 2-finger drag locks to after moving `translation` in total, nil until it has
    /// moved `axisLockDistance`.
    static func lockedAxis(translation: CGPoint) -> PagingGesture.Axis? {
        guard hypot(translation.x, translation.y) >= axisLockDistance else { return nil }
        return PagingGesture.axis(from: .zero, to: translation)
    }

    /// A 2-finger drag that locked to `axis` (or began without needing an axis: pass nil).
    func twoFingerDrag(axis: PagingGesture.Axis?, pinching: Bool) -> ContentDrag {
        guard let axis, axis == .horizontal, twoFingerDragNeedsAxis(pinching: pinching) else { return .freePan }
        return .tabPage
    }

    /// What `drag` does when it ends after moving `translation` in total and lifting at
    /// `velocity`. `heldBeforeMoving` is how long the finger rested before a 1-finger drag began;
    /// `pinched` says a pinch took part in a 2-finger drag, which then never pages.
    func release(
        _ drag: ContentDrag, translation: CGPoint, velocity: CGPoint, width: CGFloat,
        heldBeforeMoving: TimeInterval = 0, pinched: Bool = false
    ) -> ContentRelease {
        switch drag {
        case .scroll:
            return .momentum(CGPoint(x: 0, y: velocity.y))
        case .pan:
            return .momentum(CGPoint(x: velocity.x, y: 0))
        case .freePan:
            return .momentum(velocity)
        case .page:
            return PagingGesture.direction(
                translation: translation, velocity: velocity, width: width, heldBeforeMoving: heldBeforeMoving
            ).map(ContentRelease.page) ?? .none
        case .tabPage:
            guard !pinched else { return .none }
            return PagingGesture.direction(translation: translation, velocity: velocity, width: width, heldBeforeMoving: 0)
                .map(ContentRelease.tabPage) ?? .none
        case .wheel, .none:
            return .none
        }
    }

    /// A pinch that ends asking for `requestedFontSize` (the size before the pinch times the
    /// pinch's own scale, before the pinch limits) with the fit-width size `fitWidthFontSize`.
    func pinchRelease(requestedFontSize: CGFloat, fitWidthFontSize: CGFloat) -> PinchRelease {
        guard settings.pinchToOverview, fitWidthFontSize > 0,
              requestedFontSize < fitWidthFontSize * Self.overviewFraction
        else { return .zoom }
        return .overview
    }
}
