import CoreGraphics
import Foundation
import IWezModel

/// The paging recognizers' rules (DESIGN §7.3): axis-locked, faster than 400 pt/s or further than
/// 35 % of the width, never starting in the left-edge dead zone (the back swipe) or within 24 pt
/// of the top or bottom edge, and a finger that rested before moving (a long-press) never pages.
enum PagingGesture {
    static let minimumSpeed: CGFloat = 400
    static let minimumTravelFraction: CGFloat = 0.35
    /// Left-edge strip left to the navigation back swipe.
    static let leftEdgeDeadZone: CGFloat = 20
    /// Top and bottom strips left to the system (Control Center, home indicator).
    static let systemEdgeMargin: CGFloat = 24
    /// A finger resting this long before it moves is a long-press, not a flick (`ux.md` §2).
    static let longPressDuration: TimeInterval = 0.4

    enum Axis: Sendable, Hashable {
        case horizontal
        case vertical
    }

    /// The axis a drag locks to: the dominant direction of its movement from `start` (where the
    /// finger went down) to `location`. A drag that has not moved is vertical, which never pages.
    static func axis(from start: CGPoint, to location: CGPoint) -> Axis {
        abs(location.x - start.x) > abs(location.y - start.y) ? .horizontal : .vertical
    }

    /// Whether a drag starting at `start` (window points) may begin. Every custom gesture keeps
    /// clear of the top and bottom edges; horizontal ones also of the left edge.
    static func accepts(start: CGPoint, windowSize: CGSize, axis: Axis) -> Bool {
        guard start.y >= systemEdgeMargin, start.y <= windowSize.height - systemEdgeMargin else { return false }
        return axis == .vertical || start.x >= leftEdgeDeadZone
    }

    /// The page a finished horizontal drag asks for: a swipe left is the next pane, a swipe right
    /// the previous one. `heldBeforeMoving` is how long the finger rested before the drag began.
    static func direction(
        translation: CGPoint, velocity: CGPoint, width: CGFloat, heldBeforeMoving: TimeInterval
    ) -> PageDirection? {
        guard heldBeforeMoving < longPressDuration else { return nil }
        guard abs(translation.x) > abs(translation.y), translation.x != 0 else { return nil }
        let sameDirection = (velocity.x < 0) == (translation.x < 0)
        let fast = abs(velocity.x) > minimumSpeed
        // A long drag pages unless the finger flicked back at the end.
        let far = abs(translation.x) > minimumTravelFraction * width && (sameDirection || !fast)
        guard (fast && sameDirection) || far else { return nil }
        return translation.x < 0 ? .next : .previous
    }
}

/// Where a pan's touches went down (window points), for the edge and axis rules: the centroid of
/// the first touches of the sequence, as many as the pan tracks, which is the point its
/// `location(in:)` moves from. A later finger never moves the start of an earlier one.
struct PanTouchDown: Sendable, Hashable {
    private(set) var points: [CGPoint] = []

    /// A touch went down on the pan; `maximumTouches` is how many touches it tracks.
    mutating func touchWentDown(at point: CGPoint, maximumTouches: Int) {
        guard points.count < maximumTouches else { return }
        points.append(point)
    }

    /// The pan's touch sequence ended (the recognizer reset).
    mutating func reset() {
        points.removeAll()
    }

    /// The centroid of the recorded touch-down points; nil before any.
    var start: CGPoint? {
        guard !points.isEmpty else { return nil }
        let count = CGFloat(points.count)
        return CGPoint(x: points.map(\.x).reduce(0, +) / count, y: points.map(\.y).reduce(0, +) / count)
    }
}

/// The haptic of a page (§7.3): stronger when it crosses a tab boundary or changes workspace.
enum PageHaptic: Sendable, Hashable {
    case pane
    case boundary
}
