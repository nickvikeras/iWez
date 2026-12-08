import Foundation

/// A terminal size in cells.
public struct TerminalSize: Sendable, Hashable {
    public var cols: UInt16
    public var rows: UInt16

    public init(cols: UInt16, rows: UInt16) {
        self.cols = cols
        self.rows = rows
    }

    /// WezTerm's default `initial_cols` × `initial_rows`, sent for a new workspace on a host that
    /// has no tab to take a size from.
    public static let weztermDefault = TerminalSize(cols: 80, rows: 24)

    var cells: Int { Int(cols) * Int(rows) }
}

/// Builds the §7.10 action messages from the shown model. Sizes always come from the host's own
/// tabs, never from the phone's screen (§7.10 "Size"); the one exception is resize to phone
/// (§10.6), which sends the phone's size on purpose, after asking.
public enum ActionPlanner {
    /// A tab's size: the right and bottom edges of its panes' `ListPanes` geometry.
    ///
    /// A zoomed tab keeps its split layout in `ListPanes`: the other panes keep their sizes and
    /// places, and the zoomed pane keeps its split's `left` and `top` but has the tab's size (or a
    /// smaller one after a resize to phone, §10.6), so its edges are not the tab's. Its size is
    /// the larger of the zoomed pane's size and the other panes' edges: exact for a zoom at the
    /// tab's size, and at most the larger of the tab and its layout from before the zoom (a
    /// zoomed tab's resize resizes only the zoomed pane).
    public static func size(of tab: ShownTab) -> TerminalSize? {
        guard !tab.panes.isEmpty else { return nil }
        var cols = 0
        var rows = 0
        for pane in tab.panes {
            let edges = pane.isZoomed
                ? (cols: Int(pane.cols), rows: Int(pane.rows))
                : (cols: Int(pane.left) + Int(pane.cols), rows: Int(pane.top) + Int(pane.rows))
            cols = max(cols, edges.cols)
            rows = max(rows, edges.rows)
        }
        return TerminalSize(cols: UInt16(clamping: cols), rows: UInt16(clamping: rows))
    }

    /// The largest (most cells) of the tabs' sizes; the first one wins a tie.
    public static func largestSize(of tabs: [ShownTab]) -> TerminalSize? {
        var largest: TerminalSize?
        for size in tabs.compactMap(size(of:)) where size.cells > (largest?.cells ?? -1) {
            largest = size
        }
        return largest
    }

    /// New tab (§7.10): `SpawnV2` into the window of the current pane's tab, or of the workspace's
    /// first tab when the current pane is not in `workspace`, in `cwd` when given, else in the
    /// current pane's directory (else that of the window's first tab's active pane).
    ///
    /// The size is that of the window's largest tab. §7.10 asks for the size of the window's active
    /// tab, but `ListPanes` does not say which tab is active; tabs the desktop has shown are
    /// resized to fill the window, so the largest one stands in for the active one.
    ///
    /// Nil when the workspace has no tabs.
    public static func newTab(workspace: ShownWorkspace, currentPane: PaneRef?, cwd: String? = nil) -> PaneAction? {
        let currentTab = currentPane.flatMap { pane in workspace.tabs.first { $0.panes.contains { $0.ref == pane } } }
        guard let windowID = currentTab?.windowID ?? workspace.tabs.first?.windowID else { return nil }
        let windowTabs = workspace.tabs.filter { $0.windowID == windowID }
        guard let size = largestSize(of: windowTabs) else { return nil }
        let current = currentTab?.panes.first { $0.ref == currentPane }
        let firstTabPane = windowTabs.first.flatMap { tab in tab.panes.first(where: \.isActive) ?? tab.panes.first }
        let directory = cwd
            ?? (current?.cwd).flatMap(path(ofWorkingDirectory:)) ?? (firstTabPane?.cwd).flatMap(path(ofWorkingDirectory:))
        return .spawnTab(windowID: windowID, workspace: workspace.rawName, cwd: directory, cols: size.cols, rows: size.rows)
    }

    /// A new tab at `cwd` in the workspace named `rawName` (§7.12, opening a place or running a
    /// create command): a new tab as `newTab` makes it, into the window of `currentPane` when it is
    /// in that workspace; or, when the host has no tab in that workspace, a new window with that
    /// name, sized as `newWorkspace` sizes one. `rawName` already carries the host's prefix.
    public static func spawn(
        inWorkspace rawName: String, cwd: String, currentPane: PaneRef?, hostWorkspaces: [ShownWorkspace]
    ) -> PaneAction {
        if let workspace = hostWorkspaces.first(where: { $0.rawName == rawName }),
           let action = newTab(workspace: workspace, currentPane: currentPane, cwd: cwd) {
            return action
        }
        let size = largestSize(of: hostWorkspaces.flatMap(\.tabs)) ?? .weztermDefault
        return .spawnWorkspace(workspace: rawName, cwd: cwd, cols: size.cols, rows: size.rows)
    }

    /// New workspace (§7.10): `SpawnV2` with a new window named `prefix` + the trimmed `name` (a
    /// name typed with the prefix gets it once), in `cwd` (an absolute path; empty means none),
    /// sized like the host's largest tab, or `TerminalSize.weztermDefault` when the host has no
    /// tab. Nil when the name is empty.
    public static func newWorkspace(
        name: String, prefix: String?, cwd: String?, hostWorkspaces: [ShownWorkspace]
    ) -> PaneAction? {
        guard let raw = rawWorkspaceName(typed: name, prefix: prefix) else { return nil }
        let size = largestSize(of: hostWorkspaces.flatMap(\.tabs)) ?? .weztermDefault
        let directory = cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .spawnWorkspace(
            workspace: raw, cwd: directory?.isEmpty == false ? directory : nil, cols: size.cols, rows: size.rows
        )
    }

    /// The working directories of the host's open panes as absolute paths, unique and sorted (the
    /// new-workspace sheet's list, §7.10 "Directory").
    public static func directories(hostWorkspaces: [ShownWorkspace]) -> [String] {
        Set(hostWorkspaces.flatMap(\.panes).compactMap { $0.cwd.flatMap(path(ofWorkingDirectory:)) }).sorted()
    }

    /// Close tab: one `KillPane` per pane of the tab (§7.10).
    public static func closeTab(_ tab: ShownTab) -> [PaneAction] {
        tab.panes.map { .killPane(pane: $0.ref.pane) }
    }

    /// Rename tab to the trimmed `title`; an empty title clears it (the tab is then named after its
    /// directory, §7.1). Nil when the title does not change.
    public static func renameTab(_ tab: ShownTab, title: String) -> PaneAction? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != tab.rawTitle else { return nil }
        return .renameTab(tabID: tab.tabID, title: trimmed)
    }

    /// Rename workspace to the trimmed `name`. A workspace whose raw name carries the host's prefix
    /// keeps it (the user edits the shown name, §7.1); any other workspace gets `name` verbatim.
    /// Nil when the name is empty or the raw name does not change.
    public static func renameWorkspace(_ workspace: ShownWorkspace, to name: String, prefix: String?) -> PaneAction? {
        let hasPrefix = Names.workspaceName(workspace.rawName, prefix: prefix) != workspace.rawName
        let newRaw: String?
        if hasPrefix {
            newRaw = rawWorkspaceName(typed: name, prefix: prefix)
        } else {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            newRaw = trimmed.isEmpty ? nil : trimmed
        }
        guard let newRaw, newRaw != workspace.rawName else { return nil }
        return .renameWorkspace(old: workspace.rawName, new: newRaw)
    }

    public static func split(pane: PaneRef, direction: SplitDirection) -> PaneAction {
        .split(pane: pane.pane, direction: direction)
    }

    public static func closePane(_ pane: PaneRef) -> PaneAction {
        .killPane(pane: pane.pane)
    }

    public static func showOnDesktop(_ pane: PaneRef) -> PaneAction {
        .showOnDesktop(pane: pane.pane)
    }

    /// The smallest size a resize to phone sends (§10.6).
    public static let minimumPhoneSize = TerminalSize(cols: 20, rows: 5)

    /// Why a pane is not offered resize to phone (§10.6).
    public enum PhoneSizeRefusal: Sendable, Hashable {
        /// Zooming focuses the pane it zooms, so only the tab's active pane is offered: the
        /// desktop's focus does not change.
        case notActivePane
        /// A pane of the tab is already zoomed (by the desktop, or by an earlier resize).
        case tabIsZoomed
    }

    /// Nil when `pane` may be resized to phone: it is `tab`'s active pane and no pane of `tab` is
    /// zoomed. A pane that is not in `tab` is not its active pane.
    public static func phoneSizeRefusal(pane: PaneRef, in tab: ShownTab) -> PhoneSizeRefusal? {
        if tab.panes.contains(where: \.isZoomed) { return .tabIsZoomed }
        guard tab.panes.first(where: { $0.ref == pane })?.isActive == true else { return .notActivePane }
        return nil
    }

    /// The size a resize to phone sends: `fit` (the cells the phone's terminal view shows at its
    /// font size) clamped to at least `minimumPhoneSize` and at most the tab's size, which is the
    /// size the pane gets when zoomed. Nil when the tab has no size.
    public static func phoneSize(fitting fit: TerminalSize, tab: ShownTab) -> TerminalSize? {
        guard let zoomed = size(of: tab) else { return nil }
        let cols = min(max(fit.cols, minimumPhoneSize.cols), zoomed.cols)
        let rows = min(max(fit.rows, minimumPhoneSize.rows), zoomed.rows)
        guard cols > 0, rows > 0 else { return nil }
        return TerminalSize(cols: cols, rows: rows)
    }

    /// Resize to phone (§10.6): zoom `pane`, then resize it to `phoneSize(fitting:tab:)`. Nil when
    /// the pane is refused (`phoneSizeRefusal`) or the tab has no size.
    public static func resizeToPhone(_ pane: PaneRef, in tab: ShownTab, fitting fit: TerminalSize) -> PaneAction? {
        guard phoneSizeRefusal(pane: pane, in: tab) == nil, let size = phoneSize(fitting: fit, tab: tab) else { return nil }
        return .resizeToPhone(tabID: tab.tabID, pane: pane.pane, cols: size.cols, rows: size.rows)
    }

    /// The restore of a resize to phone (§10.6): unzoom `pane` in tab `tabID`.
    public static func restorePaneSize(_ pane: PaneRef, tabID: UInt64) -> PaneAction {
        .restorePaneSize(tabID: tabID, pane: pane.pane)
    }

    /// The absolute path of a working directory as `ListPanes` reports it: a `file://host/path`
    /// URL loses its host part and is percent-decoded; an absolute path is returned as is. Nil for
    /// anything else.
    public static func path(ofWorkingDirectory cwd: String) -> String? {
        let scheme = "file://"
        guard cwd.lowercased().hasPrefix(scheme) else { return cwd.hasPrefix("/") ? cwd : nil }
        let afterScheme = cwd.dropFirst(scheme.count)
        guard let slash = afterScheme.firstIndex(of: "/") else { return nil }
        let encoded = String(afterScheme[slash...])
        return encoded.removingPercentEncoding ?? encoded
    }

    /// `prefix` + the typed name, trimmed; a name typed with the prefix gets it once. Nil when no
    /// name is left.
    private static func rawWorkspaceName(typed: String, prefix: String?) -> String? {
        var name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prefix, !prefix.isEmpty else { return name.isEmpty ? nil : name }
        if name.hasPrefix(prefix) {
            name = String(name.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return name.isEmpty ? nil : prefix + name
    }
}
