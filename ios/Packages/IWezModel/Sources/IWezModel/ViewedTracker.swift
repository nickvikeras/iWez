import Foundation

/// Decides when a pane counts as viewed (§4.7): at least 50 % visible in a foreground scene for
/// 1.5 s. Each viewing episode reports `.seen` once; when a seen pane stops qualifying it reports
/// `.stoppedViewing`. Pure state machine: the caller feeds visibility and foreground changes, calls
/// `poll()` at `nextDeadline`, and forwards `.seen` to `HostActor.markSeen(pane:viewer:)`.
public struct ViewedTracker {
    public enum Event: Sendable, Hashable {
        case seen(PaneRef)
        case stoppedViewing(PaneRef)
    }

    private struct PaneState {
        var fraction: Double
        var qualifyingSince: ContinuousClock.Instant?
        var seen: Bool
    }

    public let minimumVisibleFraction: Double
    public let dwell: Duration
    private let now: () -> ContinuousClock.Instant
    private var foreground = true
    private var panes: [PaneRef: PaneState] = [:]

    public init(
        minimumVisibleFraction: Double = 0.5,
        dwell: Duration = .milliseconds(1500),
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.minimumVisibleFraction = minimumVisibleFraction
        self.dwell = dwell
        self.now = now
    }

    /// Fraction (0…1) of `pane` visible in this scene.
    public mutating func setVisibleFraction(_ fraction: Double, for pane: PaneRef) -> [Event] {
        var state = panes[pane] ?? PaneState(fraction: 0, qualifyingSince: nil, seen: false)
        state.fraction = fraction
        panes[pane] = state
        return reevaluate()
    }

    public mutating func setForeground(_ isForeground: Bool) -> [Event] {
        foreground = isForeground
        return reevaluate()
    }

    /// Reports panes whose dwell has elapsed.
    public mutating func poll() -> [Event] {
        reevaluate()
    }

    /// When the next `.seen` can fire, if any pane is waiting for its dwell.
    public var nextDeadline: ContinuousClock.Instant? {
        panes.values.compactMap { $0.seen ? nil : $0.qualifyingSince.map { $0 + dwell } }.min()
    }

    /// Panes currently in a viewing episode that has reported `.seen`.
    public var viewedPanes: Set<PaneRef> {
        Set(panes.filter(\.value.seen).keys)
    }

    private mutating func reevaluate() -> [Event] {
        let instant = now()
        var events: [Event] = []
        for pane in panes.keys.sorted(by: Self.order) {
            guard var state = panes[pane] else { continue }
            if foreground && state.fraction >= minimumVisibleFraction {
                let since = state.qualifyingSince ?? instant
                state.qualifyingSince = since
                if !state.seen && instant - since >= dwell {
                    state.seen = true
                    events.append(.seen(pane))
                }
            } else {
                state.qualifyingSince = nil
                if state.seen {
                    state.seen = false
                    events.append(.stoppedViewing(pane))
                }
            }
            if state.fraction <= 0 && state.qualifyingSince == nil && !state.seen {
                panes[pane] = nil
            } else {
                panes[pane] = state
            }
        }
        return events
    }

    private static func order(_ a: PaneRef, _ b: PaneRef) -> Bool {
        a.host == b.host ? a.pane < b.pane : a.host.uuidString < b.host.uuidString
    }
}
