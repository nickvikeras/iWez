import Foundation
import IWezModel

/// One row of the jump palette: a workspace, a tab or a pane of some host, a place of a host's
/// places program that has no tab, or one of its create commands (§7.12).
public struct PaletteEntry: Sendable, Hashable, Identifiable {
    /// The palette's sections, in order.
    public enum Kind: Sendable, Hashable, CaseIterable {
        case pane
        case tab
        case workspace
        /// A places program's create command.
        case create
    }

    /// What choosing the row does.
    public enum Target: Sendable, Hashable {
        /// Shows the pane.
        case pane(PaneRef)
        /// Opens a place that has no tab (§7.12): a `○` tab row, or a `□` workspace row (its
        /// workspace's first place).
        case place(host: UUID, Place)
        /// Runs a create command (§7.12).
        case create(host: UUID, PlaceCreator)
    }

    public var kind: Kind
    public var host: UUID
    public var hostAlias: String
    /// The workspace's shown name (§7.1).
    public var workspace: String
    /// Shown tab name; nil for workspace and create entries.
    public var tab: String?
    /// Pane title, verbatim; nil for workspace, tab and create entries.
    public var pane: String?
    /// A create command's label; nil for the other kinds.
    public var label: String?
    public var target: Target
    /// The latest visit's stamp (`VisitHistory`), 0 when never visited.
    public var recency: UInt64 = 0
    /// The pane on display, or the tab or workspace holding it.
    public var isCurrent = false

    /// False for a place with no tab and a create command: choosing it creates something.
    public var isOpen: Bool {
        if case .pane = target { true } else { false }
    }

    public var id: String {
        switch (kind, target) {
        case let (.workspace, .pane(pane)): "ws/\(host.uuidString)/\(workspace)/\(pane.pane)"
        case let (.tab, .pane(pane)): "tab/\(pane)"
        case let (.pane, .pane(pane)): "pane/\(pane)"
        case let (_, .place(_, place)): "place/\(kind)/\(host.uuidString)/\(place.workspace)/\(place.tab)"
        case let (_, .create(_, creator)):
            "create/\(host.uuidString)/\(creator.workspace)/\(creator.label)/\(creator.cwd)/\(creator.command)"
        default: "\(kind)/\(host.uuidString)/\(path)"
        }
    }

    /// The entry's own name: what a query should hit first.
    public var name: String {
        switch kind {
        case .workspace: workspace
        case .tab: tab ?? ""
        case .pane: pane ?? ""
        case .create: label ?? ""
        }
    }

    /// `workspace › tab · pane`, as far as this entry goes; `label · workspace` for a create
    /// command.
    public var path: String {
        if let label { return label + " · " + workspace }
        var text = workspace
        if let tab { text += " › " + tab }
        if let pane { text += " · " + pane }
        return text
    }

    /// Host alias plus the path: lets a query span fields (`dev iwez` finds devhost's iWez).
    var searchText: String { hostAlias + " " + path }
}

/// Builds, orders and searches the palette's entries across every host (§7.2 item 3, §7.12).
public enum PaletteIndex {
    /// Extra score when the query matches the entry's own name, so a pane titled `relay` ranks
    /// above the panes of a tab called `relay`.
    static let ownNameBonus = 48

    public struct Host: Sendable, Hashable {
        public var id: UUID
        public var alias: String
        /// Shown workspaces in §7.1 order.
        public var workspaces: [ShownWorkspace]
        /// The host record's workspace prefix (§7.1), added to place workspaces.
        public var prefix: String?
        /// The host's places program list (§7.12), nil without one.
        public var places: PlacesList?

        public init(
            id: UUID, alias: String, workspaces: [ShownWorkspace], prefix: String? = nil, places: PlacesList? = nil
        ) {
            self.id = id
            self.alias = alias
            self.workspaces = workspaces
            self.prefix = prefix
            self.places = places
        }
    }

    /// Every workspace, tab and pane, the places with no tab and the create commands, in the
    /// empty-query order of §7.12: most recently visited first; then rows never visited in display
    /// order (hosts in Board order, each in §7.1 order, places in the program's order), live rows
    /// before places; the pane on display, its tab and its workspace last. A workspace or tab opens
    /// its most recently visited pane, else its first. Workspaces and tabs without panes are left
    /// out: there is nothing to open.
    ///
    /// - Parameters:
    ///   - displayed: the pane on display, if any.
    ///   - stamp: a key's latest visit stamp (`VisitHistory.stamp`), nil when never visited.
    public static func entries(
        hosts: [Host], displayed: PaneRef? = nil, stamp: (VisitHistory.Key) -> UInt64? = { _ in nil }
    ) -> [PaletteEntry] {
        var result: [PaletteEntry] = []
        for host in hosts {
            result += liveEntries(host, displayed: displayed, stamp: stamp)
            if let places = host.places { result += placeEntries(host, places, stamp: stamp) }
        }
        return ordered(result)
    }

    /// The entry's score for `query`, or nil when it does not match.
    public static func score(_ query: String, _ entry: PaletteEntry) -> Int? {
        let own = FuzzyMatcher.score(query, in: entry.name).map { $0 + ownNameBonus }
        let whole = FuzzyMatcher.score(query, in: entry.searchText)
        switch (own, whole) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    /// Matching entries, best first; equal scores keep the order of `entries`. An empty query
    /// returns every entry in that order.
    public static func search(_ query: String, in entries: [PaletteEntry]) -> [PaletteEntry] {
        entries.enumerated()
            .compactMap { offset, entry in score(query, entry).map { (offset, entry, $0) } }
            .sorted { $0.2 != $1.2 ? $0.2 > $1.2 : $0.0 < $1.0 }
            .map(\.1)
    }

    /// The row Return opens: the first row of the first section that has one.
    public static func firstRow(of results: [PaletteEntry]) -> PaletteEntry? {
        PaletteEntry.Kind.allCases.lazy.compactMap { kind in results.first { $0.kind == kind } }.first
    }

    /// The tab a place matches on its host (§7.12 "Matching"): in workspace `rawWorkspace`, the
    /// first tab titled `place.tab`, else the first untitled tab whose active pane's working
    /// directory is `place.cwd`; tabs in `taken` are skipped.
    static func matchingTab(
        for place: Place, rawWorkspace: String, in workspaces: [ShownWorkspace], taken: Set<UInt64>
    ) -> ShownTab? {
        guard let workspace = workspaces.first(where: { $0.rawName == rawWorkspace }) else { return nil }
        let free = workspace.tabs.filter { !taken.contains($0.tabID) }
        if let titled = free.first(where: { $0.rawTitle == place.tab }) { return titled }
        let cwd = normalized(place.cwd)
        return free.first { tab in
            guard tab.rawTitle.isEmpty, let active = tab.panes.first(where: \.isActive) ?? tab.panes.first,
                  let path = active.cwd.flatMap(ActionPlanner.path(ofWorkingDirectory:))
            else { return false }
            return normalized(path) == cwd
        }
    }

    // MARK: Private

    private static func liveEntries(
        _ host: Host, displayed: PaneRef?, stamp: (VisitHistory.Key) -> UInt64?
    ) -> [PaletteEntry] {
        var result: [PaletteEntry] = []
        /// The most recently visited of `panes`, else the first.
        func newest(_ panes: [ShownPane]) -> ShownPane? {
            let visited = panes.compactMap { pane in stamp(.pane(pane.ref)).map { (pane, $0) } }
            return visited.max { $0.1 < $1.1 }?.0 ?? panes.first
        }
        func holdsDisplayed(_ panes: [ShownPane]) -> Bool {
            displayed.map { shown in panes.contains { $0.ref == shown } } ?? false
        }
        for workspace in host.workspaces {
            guard let entry = newest(workspace.panes) else { continue }
            result.append(PaletteEntry(
                kind: .workspace, host: host.id, hostAlias: host.alias, workspace: workspace.name,
                tab: nil, pane: nil, label: nil, target: .pane(entry.ref),
                recency: stamp(.workspace(host: host.id, name: workspace.rawName)) ?? 0,
                isCurrent: holdsDisplayed(workspace.panes)
            ))
            for tab in workspace.tabs {
                guard let tabEntry = newest(tab.panes) else { continue }
                result.append(PaletteEntry(
                    kind: .tab, host: host.id, hostAlias: host.alias, workspace: workspace.name,
                    tab: tab.name, pane: nil, label: nil, target: .pane(tabEntry.ref),
                    recency: stamp(.tab(host: host.id, workspace: workspace.rawName, name: tab.name)) ?? 0,
                    isCurrent: holdsDisplayed(tab.panes)
                ))
                for pane in tab.panes {
                    result.append(PaletteEntry(
                        kind: .pane, host: host.id, hostAlias: host.alias, workspace: workspace.name,
                        tab: tab.name, pane: pane.title, label: nil, target: .pane(pane.ref),
                        recency: stamp(.pane(pane.ref)) ?? 0, isCurrent: pane.ref == displayed
                    ))
                }
            }
        }
        return result
    }

    /// A `○` row per place no tab matches, a `□` row per place workspace with no window (opening
    /// its first place), and a row per create command.
    private static func placeEntries(
        _ host: Host, _ list: PlacesList, stamp: (VisitHistory.Key) -> UInt64?
    ) -> [PaletteEntry] {
        let prefix = host.prefix ?? ""
        var result: [PaletteEntry] = []
        var taken: Set<UInt64> = []
        var closedWorkspaces: [String: Place] = [:]
        var closedOrder: [String] = []
        for place in list.places {
            let raw = prefix + place.workspace
            if let tab = matchingTab(for: place, rawWorkspace: raw, in: host.workspaces, taken: taken) {
                taken.insert(tab.tabID)
                continue
            }
            let shown = Names.workspaceName(raw, prefix: host.prefix)
            result.append(PaletteEntry(
                kind: .tab, host: host.id, hostAlias: host.alias, workspace: shown, tab: place.tab, pane: nil,
                label: nil, target: .place(host: host.id, place),
                recency: stamp(.tab(host: host.id, workspace: raw, name: place.tab)) ?? 0
            ))
            if !host.workspaces.contains(where: { $0.rawName == raw }), closedWorkspaces[raw] == nil {
                closedWorkspaces[raw] = place
                closedOrder.append(raw)
            }
        }
        for raw in closedOrder {
            guard let place = closedWorkspaces[raw] else { continue }
            result.append(PaletteEntry(
                kind: .workspace, host: host.id, hostAlias: host.alias,
                workspace: Names.workspaceName(raw, prefix: host.prefix), tab: nil, pane: nil, label: nil,
                target: .place(host: host.id, place), recency: stamp(.workspace(host: host.id, name: raw)) ?? 0
            ))
        }
        for creator in list.creators {
            result.append(PaletteEntry(
                kind: .create, host: host.id, hostAlias: host.alias,
                workspace: Names.workspaceName(prefix + creator.workspace, prefix: host.prefix), tab: nil, pane: nil,
                label: creator.label, target: .create(host: host.id, creator)
            ))
        }
        return result
    }

    /// §7.12 "Order": most recent first, then live before places, then the order built; the
    /// current entries last.
    private static func ordered(_ entries: [PaletteEntry]) -> [PaletteEntry] {
        entries.enumerated().sorted { a, b in
            let (x, y) = (a.element, b.element)
            if x.isCurrent != y.isCurrent { return !x.isCurrent }
            if x.recency != y.recency { return x.recency > y.recency }
            if x.isOpen != y.isOpen { return x.isOpen }
            return a.offset < b.offset
        }
        .map(\.element)
    }

    /// A path without trailing slashes (`/` stays `/`).
    private static func normalized(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
