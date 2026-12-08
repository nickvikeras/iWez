import Foundation

/// A pane as shown: title verbatim (live title overlay applied), geometry for ordering.
public struct ShownPane: Sendable, Hashable, Identifiable {
    public var ref: PaneRef
    public var title: String
    public var cwd: String?
    public var cols: UInt16
    public var rows: UInt16
    public var left: UInt16
    public var top: UInt16
    public var isActive: Bool
    public var isZoomed: Bool

    public var id: PaneRef { ref }
}

public struct ShownTab: Sendable, Hashable, Identifiable {
    public var host: UUID
    public var tabID: UInt64
    public var windowID: UInt64
    /// The raw tab title (may be empty).
    public var rawTitle: String
    public var name: String
    /// Top-to-bottom, then left-to-right.
    public var panes: [ShownPane]

    public var id: String { "\(host.uuidString)/tab/\(tabID)" }
}

public struct ShownWorkspace: Sendable, Hashable, Identifiable {
    public var host: UUID
    public var rawName: String
    public var name: String
    /// The desktop's tab order.
    public var tabs: [ShownTab]

    public var id: String { "\(host.uuidString)/ws/\(rawName)" }

    public var panes: [ShownPane] { tabs.flatMap(\.panes) }
}

/// Display names and order (DESIGN §7.1). Titles are shown verbatim; nothing here knows any
/// particular program.
public enum Names {
    /// A workspace starting with the host's prefix loses the prefix; any other name (including
    /// `default`) is verbatim. A name that is only the prefix stays verbatim.
    public static func workspaceName(_ raw: String, prefix: String?) -> String {
        guard let prefix, !prefix.isEmpty, raw.hasPrefix(prefix), raw.count > prefix.count else { return raw }
        return String(raw.dropFirst(prefix.count))
    }

    /// A titled tab shows its title; an untitled one the last folder of its active pane's working
    /// directory, else that pane's title.
    public static func tabName(title: String, activePaneCwd: String?, activePaneTitle: String) -> String {
        if !title.isEmpty { return title }
        if let cwd = activePaneCwd, let folder = lastFolder(ofWorkingDirectory: cwd) { return folder }
        return activePaneTitle
    }

    /// Last path component of a working directory given as a path or a `file://` URL (with or
    /// without a host part). Returns nil when there is no folder name (empty, `/`, unparsable).
    public static func lastFolder(ofWorkingDirectory cwd: String) -> String? {
        var path = cwd
        if cwd.hasPrefix("file://") {
            // file://host/path or file:///path; percent-decoded.
            guard let url = URL(string: cwd) else { return nil }
            path = url.path(percentEncoded: false)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let last = components.last else { return nil }
        return String(last)
    }

    /// Panes top-to-bottom, then left-to-right; ties keep the mux's order.
    public static func orderedPanes(_ panes: [MuxPane]) -> [MuxPane] {
        panes.enumerated().sorted { a, b in
            if a.element.top != b.element.top { return a.element.top < b.element.top }
            if a.element.left != b.element.left { return a.element.left < b.element.left }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// `default` first, then alphabetical by shown name (case-insensitive, numbers by value), then
    /// by raw name so the order is total.
    public static func workspaceOrder(_ a: (shown: String, raw: String), _ b: (shown: String, raw: String)) -> Bool {
        let aDefault = a.shown == "default", bDefault = b.shown == "default"
        if aDefault != bDefault { return aDefault }
        switch a.shown.compare(b.shown, options: [.caseInsensitive, .numeric]) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.raw < b.raw
        }
    }

    /// The whole §7.1 mapping for one host. `titles` is the live title overlay (pane id → title).
    public static func shownWorkspaces(
        host: UUID, workspaces: [MuxWorkspace], prefix: String?, titles: [UInt64: String] = [:]
    ) -> [ShownWorkspace] {
        let shown = workspaces.map { workspace in
            ShownWorkspace(
                host: host,
                rawName: workspace.name,
                name: workspaceName(workspace.name, prefix: prefix),
                tabs: workspace.tabs.map { shownTab(host: host, tab: $0, titles: titles) }
            )
        }
        return shown.sorted { workspaceOrder(($0.name, $0.rawName), ($1.name, $1.rawName)) }
    }

    static func shownTab(host: UUID, tab: MuxTab, titles: [UInt64: String]) -> ShownTab {
        let panes = orderedPanes(tab.panes).map { pane in
            ShownPane(
                ref: PaneRef(host: host, pane: pane.paneID),
                title: titles[pane.paneID] ?? pane.title,
                cwd: pane.cwd,
                cols: pane.cols,
                rows: pane.rows,
                left: pane.left,
                top: pane.top,
                isActive: pane.isActive,
                isZoomed: pane.isZoomed
            )
        }
        let active = panes.first(where: \.isActive) ?? panes.first
        return ShownTab(
            host: host,
            tabID: tab.tabID,
            windowID: tab.windowID,
            rawTitle: tab.title,
            name: tabName(title: tab.title, activePaneCwd: active?.cwd, activePaneTitle: active?.title ?? ""),
            panes: panes
        )
    }
}
