import Foundation
import IWezModel

/// An arrow the D-pad key sends (§7.5).
public enum DPadDirection: Sendable, Hashable, CaseIterable {
    case up, down, left, right

    /// The arrow key it sends, through the same path as the bar's arrow keys.
    public var key: AccessoryBarKey {
        switch self {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        }
    }
}

/// How fast a D-pad drag repeats (`ux.md` §3: speed follows drag distance, 3 gears as in
/// Termius).
public enum DPadGear: Int, Sendable, Hashable, CaseIterable {
    case slow = 1
    case medium
    case fast

    /// The drag distance, along the arrow's axis, at which each faster gear starts.
    public static let mediumDistance: CGFloat = 40
    public static let fastDistance: CGFloat = 80

    public init(distance: CGFloat) {
        self = if distance >= Self.fastDistance { .fast } else if distance >= Self.mediumDistance { .medium } else { .slow }
    }

    public var repeatInterval: Duration {
        switch self {
        case .slow: .milliseconds(150)
        case .medium: .milliseconds(75)
        case .fast: .milliseconds(30)
        }
    }
}

/// One touch on the D-pad key `✥` (§7.5, `ux.md` §3): a tap sends nothing; a swipe sends one
/// arrow; a drag held past the finger's first arrow repeats it.
/// - The finger leaving the `activationDistance` dead zone around its touch-down point sends one
///   arrow at once, in the drag's direction: the dominant axis of the translation, 4-way.
/// - While the finger stays out, the arrow repeats from `repeatDelay` after that first arrow, at
///   the interval of the gear its distance selects. A swipe lifts before `repeatDelay`, so it sent
///   exactly one arrow.
/// - A drag that turns to another direction sends that arrow at once and waits `repeatDelay`
///   again; near the diagonal the direction holds until the other axis leads by `axisSwitchRatio`.
/// - Back inside the dead zone the repeats stop; leaving it again starts over.
///
/// The view feeds it the finger's translation from touch-down (y grows downward) and calls
/// `tick(at:)` at `nextRepeatAt`; times come from the caller.
public struct DPadTracker: Sendable, Hashable {
    public static let activationDistance: CGFloat = 12
    public static let repeatDelay: Duration = .milliseconds(300)
    public static let axisSwitchRatio: CGFloat = 1.25

    /// The arrow the drag points at; nil inside the dead zone.
    public private(set) var direction: DPadDirection?
    public private(set) var gear: DPadGear = .slow
    /// When the next repeat is due; nil while none is scheduled.
    public private(set) var nextRepeatAt: ContinuousClock.Instant?

    public init() {}

    /// The finger is at `translation` from its touch-down point. Returns the arrow to send now, if
    /// the finger just left the dead zone or turned to another direction.
    public mutating func move(to translation: CGPoint, at instant: ContinuousClock.Instant) -> DPadDirection? {
        guard max(abs(translation.x), abs(translation.y)) >= Self.activationDistance else {
            direction = nil
            nextRepeatAt = nil
            return nil
        }
        let newDirection = Self.direction(of: translation, holding: direction)
        gear = DPadGear(distance: newDirection == .left || newDirection == .right ? abs(translation.x) : abs(translation.y))
        guard newDirection != direction else { return nil }
        direction = newDirection
        nextRepeatAt = instant + Self.repeatDelay
        return newDirection
    }

    /// Returns the repeat due at `instant`, if any, and schedules the next one at the gear's
    /// interval.
    public mutating func tick(at instant: ContinuousClock.Instant) -> DPadDirection? {
        guard let direction, let due = nextRepeatAt, instant >= due else { return nil }
        nextRepeatAt = instant + gear.repeatInterval
        return direction
    }

    /// The finger lifted or the touch was cancelled: nothing more is sent.
    public mutating func end() {
        direction = nil
        nextRepeatAt = nil
    }

    /// The translation's direction: its dominant axis (horizontal on an exact diagonal), except
    /// that a held direction keeps its axis until the other axis leads by `axisSwitchRatio`.
    static func direction(of translation: CGPoint, holding held: DPadDirection?) -> DPadDirection {
        let horizontal = abs(translation.x)
        let vertical = abs(translation.y)
        let isHorizontal = switch held {
        case .left, .right: vertical <= horizontal * axisSwitchRatio
        case .up, .down: horizontal > vertical * axisSwitchRatio
        case nil: horizontal >= vertical
        }
        if isHorizontal { return translation.x < 0 ? .left : .right }
        return translation.y < 0 ? .up : .down
    }
}
