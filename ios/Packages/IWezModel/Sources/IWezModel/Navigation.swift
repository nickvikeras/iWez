import Foundation

public enum PageDirection: Sendable, Hashable {
    case previous
    case next
}

/// One page of the bottom-bar pager.
public struct PageStep: Sendable, Hashable {
    public var pane: PaneRef
    /// True when the step moves into another tab (the stronger haptic, §7.3).
    public var crossesTabBoundary: Bool
}

/// A workspace's panes in tab-major order: tab by tab in desktop order, each tab's panes
/// top-to-bottom then left-to-right (§7.3).
public struct PaneSequence: Sendable, Hashable {
    public struct Entry: Sendable, Hashable {
        public var pane: PaneRef
        public var tabID: UInt64
        public var tabIndex: Int
    }

    public let entries: [Entry]

    public init(workspace: ShownWorkspace) {
        entries = workspace.tabs.enumerated().flatMap { index, tab in
            tab.panes.map { Entry(pane: $0.ref, tabID: tab.tabID, tabIndex: index) }
        }
    }

    public var panes: [PaneRef] { entries.map(\.pane) }

    public func index(of pane: PaneRef) -> Int? {
        entries.firstIndex { $0.pane == pane }
    }

    /// The next or previous pane; nil at either end (the pager does not wrap).
    public func step(from pane: PaneRef, _ direction: PageDirection) -> PageStep? {
        guard let i = index(of: pane) else { return nil }
        let j = direction == .next ? i + 1 : i - 1
        guard entries.indices.contains(j) else { return nil }
        return PageStep(pane: entries[j].pane, crossesTabBoundary: entries[j].tabIndex != entries[i].tabIndex)
    }

    /// The ±1 neighbours of `pane` that exist.
    public func neighbours(of pane: PaneRef) -> [PaneRef] {
        [step(from: pane, .previous)?.pane, step(from: pane, .next)?.pane].compactMap(\.self)
    }

    /// The first pane of the tab `offset` tabs away from `pane`'s tab, if that tab exists.
    public func firstPane(ofTabOffset offset: Int, from pane: PaneRef) -> PaneRef? {
        guard let i = index(of: pane) else { return nil }
        let target = entries[i].tabIndex + offset
        return entries.first { $0.tabIndex == target }?.pane
    }
}

/// Identifies a workspace across hosts.
public struct WorkspaceRef: Sendable, Hashable, Codable {
    public var host: UUID
    public var rawName: String

    public init(host: UUID, rawName: String) {
        self.host = host
        self.rawName = rawName
    }
}

/// Workspace order for the header swipe (§7.3): hosts in the given order, each host's workspaces
/// in §7.1 order. Does not wrap.
public struct WorkspaceSequence: Sendable, Hashable {
    public let workspaces: [WorkspaceRef]

    /// `hosts` in Board order, each with its shown workspaces (already in §7.1 order).
    public init(hosts: [[ShownWorkspace]]) {
        workspaces = hosts.flatMap { $0.map { WorkspaceRef(host: $0.host, rawName: $0.rawName) } }
    }

    public func step(from workspace: WorkspaceRef, _ direction: PageDirection) -> WorkspaceRef? {
        guard let i = workspaces.firstIndex(of: workspace) else { return nil }
        let j = direction == .next ? i + 1 : i - 1
        return workspaces.indices.contains(j) ? workspaces[j] : nil
    }
}

/// Parameters of one pane subscription.
public struct SubscriptionParams: Sendable, Hashable {
    public var lod: Lod
    public var maxHz: Float

    public init(lod: Lod, maxHz: Float) {
        self.lod = lod
        self.maxHz = maxHz
    }

    /// A pane on screen: full detail at 10 Hz (§4.5).
    public static let viewed = SubscriptionParams(lod: .full, maxHz: 10)
    /// A ±1 neighbour of a pane on screen: full detail at 2 Hz, so a page never waits on a fetch
    /// (§7.3).
    public static let neighbour = SubscriptionParams(lod: .full, maxHz: 2)
    /// A live mini-render (the workspace overview, §10.5): full detail at 2 Hz.
    public static let thumbnail = SubscriptionParams(lod: .full, maxHz: 2)

    /// The parameters that satisfy both `self` and `other`: the more detailed LOD and the higher
    /// rate.
    public func merged(with other: SubscriptionParams) -> SubscriptionParams {
        SubscriptionParams(lod: lod == .full || other.lod == .full ? .full : .thumb, maxHz: max(maxHz, other.maxHz))
    }
}

public enum SubscriptionOp: Sendable, Hashable {
    case subscribe(pane: UInt64, SubscriptionParams)
    case update(pane: UInt64, SubscriptionParams)
    case cancel(pane: UInt64)
}

/// Which panes of one host are subscribed (§7.3): the union over the host's viewers of each pane
/// on screen, its ±1 neighbours in the tab-major sequence, and each thumbnail; nothing else. With
/// no viewer (Board, background) nothing is.
public enum SubscriptionPolicy {
    /// What one viewer (a screen) shows of a host.
    public struct Viewer: Sendable, Hashable {
        /// Panes on screen, the focused one first.
        public var panes: [UInt64]
        /// Panes shown as live mini-renders.
        public var thumbnails: [UInt64]

        public init(panes: [UInt64], thumbnails: [UInt64] = []) {
            self.panes = panes
            self.thumbnails = thumbnails
        }

        public var isEmpty: Bool { panes.isEmpty && thumbnails.isEmpty }
    }

    /// Desired subscriptions, in priority order: every viewer's panes on screen, then their
    /// neighbours (previous, then next), then thumbnails, viewers in the given order. A pane
    /// wanted more than once appears once, at its first place, with the merged parameters (the
    /// highest rate wins). `sequence` returns the tab-major sequence holding a pane (empty when
    /// unknown).
    public static func desired(
        viewers: [Viewer], sequence: (UInt64) -> [UInt64]
    ) -> [(pane: UInt64, params: SubscriptionParams)] {
        var order: [UInt64] = []
        var params: [UInt64: SubscriptionParams] = [:]
        func want(_ pane: UInt64, _ wanted: SubscriptionParams) {
            if let existing = params[pane] {
                params[pane] = existing.merged(with: wanted)
            } else {
                order.append(pane)
                params[pane] = wanted
            }
        }
        for viewer in viewers {
            for pane in viewer.panes { want(pane, .viewed) }
        }
        for viewer in viewers {
            for pane in viewer.panes {
                let panes = sequence(pane)
                guard let i = panes.firstIndex(of: pane) else { continue }
                for j in [i - 1, i + 1] where panes.indices.contains(j) && panes[j] != pane {
                    want(panes[j], .neighbour)
                }
            }
        }
        for viewer in viewers {
            for pane in viewer.thumbnails { want(pane, .thumbnail) }
        }
        return order.map { ($0, params[$0]!) }
    }

    /// Operations turning `current` into `desired`. A pane that stays subscribed with other
    /// parameters is updated in place (paging promotes a neighbour without resubscribing).
    /// Subscribes and updates come first, in `desired`'s priority order; cancels follow by pane id.
    public static func transition(
        from current: [UInt64: SubscriptionParams],
        to desired: [(pane: UInt64, params: SubscriptionParams)]
    ) -> [SubscriptionOp] {
        var ops: [SubscriptionOp] = []
        var wanted = Set<UInt64>()
        for (pane, params) in desired where wanted.insert(pane).inserted {
            switch current[pane] {
            case nil: ops.append(.subscribe(pane: pane, params))
            case let existing? where existing != params: ops.append(.update(pane: pane, params))
            default: break
            }
        }
        for pane in current.keys.sorted() where !wanted.contains(pane) {
            ops.append(.cancel(pane: pane))
        }
        return ops
    }
}
