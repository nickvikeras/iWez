import Foundation
import Observation

/// Activity marks of a pane, or rolled up over a tab, workspace or host (§7.8).
public struct ActivityMarks: Sendable, Hashable {
    public var bell: Bool
    /// Latest notification text of the first pane (in display order) that has one.
    public var notification: String?
    public var progress: PaneProgress
    public var newOutput: Bool

    public static let none = ActivityMarks(bell: false, notification: nil, progress: .none, newOutput: false)

    public init(bell: Bool, notification: String?, progress: PaneProgress, newOutput: Bool) {
        self.bell = bell
        self.notification = notification
        self.progress = progress
        self.newOutput = newOutput
    }

    public init(_ activity: PaneActivity) {
        self.init(
            bell: activity.bell, notification: activity.notification, progress: activity.progress,
            newOutput: activity.newOutput
        )
    }

    public var isEmpty: Bool { self == .none }

    /// Roll-up: any bell or new output; the first notification; progress by severity
    /// (error, then the least complete percentage, then indeterminate).
    public func merged(with other: ActivityMarks) -> ActivityMarks {
        ActivityMarks(
            bell: bell || other.bell,
            notification: notification ?? other.notification,
            progress: Self.rollUp(progress, other.progress),
            newOutput: newOutput || other.newOutput
        )
    }

    static func rollUp(_ a: PaneProgress, _ b: PaneProgress) -> PaneProgress {
        switch (a, b) {
        case let (.error(x), .error(y)): .error(max(x, y))
        case (.error, _): a
        case (_, .error): b
        case let (.percent(x), .percent(y)): .percent(min(x, y))
        case (.percent, _): a
        case (_, .percent): b
        case (.indeterminate, _), (_, .indeterminate): .indeterminate
        case (.none, .none): .none
        }
    }
}

/// Per-pane marks, keyed by (host, pane). Marks live only in memory (§4.7).
@MainActor
@Observable
public final class ActivityStore {
    /// Only panes with at least one mark.
    public private(set) var panes: [PaneRef: ActivityMarks] = [:]

    public init() {}

    public func marks(for pane: PaneRef) -> ActivityMarks {
        panes[pane] ?? .none
    }

    public func marks(for tab: ShownTab) -> ActivityMarks {
        rollUp(tab.panes.map(\.ref))
    }

    public func marks(for workspace: ShownWorkspace) -> ActivityMarks {
        rollUp(workspace.panes.map(\.ref))
    }

    private func rollUp(_ refs: [PaneRef]) -> ActivityMarks {
        refs.reduce(ActivityMarks.none) { $0.merged(with: marks(for: $1)) }
    }

    func apply(_ activity: PaneActivity, host: UUID) {
        let ref = PaneRef(host: host, pane: activity.pane)
        panes[ref] = activity.hasMarks ? ActivityMarks(activity) : nil
    }

    func clear(_ pane: PaneRef) {
        panes[pane] = nil
    }

    func clearHost(_ host: UUID) {
        panes = panes.filter { $0.key.host != host }
    }

    func removeHosts(notIn keep: Set<UUID>) {
        panes = panes.filter { keep.contains($0.key.host) }
    }
}
