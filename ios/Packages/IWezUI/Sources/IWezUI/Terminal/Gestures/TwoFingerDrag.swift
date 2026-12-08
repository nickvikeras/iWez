import CoreGraphics

/// A 2-finger drag on the terminal content in progress (DESIGN §7.3): what it does, decided when
/// it begins or when its axis locks, and its movement so far. The pinch recognizes together with
/// it, so a pinch can take part in the drag.
struct TwoFingerDrag {
    private let decision: ContentGestureDecision
    /// What the drag does; nil until its axis locks, while it may become a tab swipe.
    private(set) var action: ContentDrag?
    private(set) var translation = CGPoint.zero
    /// A pinch took part in the drag: lifting it keeps the selection (§10.5), and it never pages.
    private(set) var pinched: Bool

    /// A drag beginning with `decision`, while a pinch is in progress or not.
    init(decision: ContentGestureDecision, pinching: Bool) {
        self.decision = decision
        pinched = pinching
        action = decision.twoFingerDragNeedsAxis(pinching: pinching) ? nil : .freePan
    }

    /// A pinch began during the drag.
    mutating func pinchBegan() {
        pinched = true
    }

    /// The pinch opened the workspace overview: the rest of the drag neither moves the view nor
    /// starts momentum or a page when it lifts.
    mutating func pinchOpenedOverview() {
        action = ContentDrag.none
    }

    /// Moves the drag by `step`. Returns how far the view pans and scrolls: `step` for a free pan,
    /// the whole movement so far when the axis locks to a free pan, nil when the view stays.
    mutating func move(by step: CGPoint) -> CGPoint? {
        translation.x += step.x
        translation.y += step.y
        guard let action else {
            guard let axis = ContentGestureDecision.lockedAxis(translation: translation) else { return nil }
            let locked = decision.twoFingerDrag(axis: axis, pinching: pinched)
            self.action = locked
            return locked == .freePan ? translation : nil
        }
        return action == .freePan ? step : nil
    }

    /// What the drag does when it lifts at `velocity` in a view `width` points wide.
    func release(velocity: CGPoint, width: CGFloat) -> ContentRelease {
        guard let action else { return .none }
        return decision.release(action, translation: translation, velocity: velocity, width: width, pinched: pinched)
    }
}
