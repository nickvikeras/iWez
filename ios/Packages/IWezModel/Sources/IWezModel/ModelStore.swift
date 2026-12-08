import Foundation
import Observation

/// Workspaces, tabs and panes per host, named and ordered per §7.1, with live titles.
@MainActor
@Observable
public final class ModelStore {
    public struct HostModel: Sendable, Hashable {
        public var generation: UInt64
        /// As the mux reported them.
        public var rawWorkspaces: [MuxWorkspace]
        /// Live titles newer than the last model (pane id → title).
        public var titleOverlay: [UInt64: String]
        public var workspaces: [ShownWorkspace]
        /// When the restored snapshot was saved; nil once a live model arrived.
        public var restoredFrom: Date?
    }

    public private(set) var hosts: [UUID: HostModel] = [:]
    /// Latest palette per pane, kept for the snapshot cache.
    @ObservationIgnored public private(set) var palettes: [PaneRef: PanePalette] = [:]
    @ObservationIgnored private var prefixes: [UUID: String] = [:]
    @ObservationIgnored private var dirty: Set<UUID> = []

    public init() {}

    public func workspaces(host: UUID) -> [ShownWorkspace] {
        hosts[host]?.workspaces ?? []
    }

    public func workspace(_ ref: WorkspaceRef) -> ShownWorkspace? {
        hosts[ref.host]?.workspaces.first { $0.rawName == ref.rawName }
    }

    /// The workspace and tab holding `pane`.
    public func location(of pane: PaneRef) -> (workspace: ShownWorkspace, tab: ShownTab, pane: ShownPane)? {
        for workspace in workspaces(host: pane.host) {
            for tab in workspace.tabs {
                if let shown = tab.panes.first(where: { $0.ref == pane }) { return (workspace, tab, shown) }
            }
        }
        return nil
    }

    /// `stale · N m` while the host shows a restored snapshot (§4.6), else nil.
    public func staleLabel(host: UUID, now: Date = Date()) -> String? {
        guard let savedAt = hosts[host]?.restoredFrom else { return nil }
        return AppSnapshot.staleLabel(savedAt: savedAt, now: now)
    }

    func setPrefix(_ prefix: String?, host: UUID) {
        guard prefixes[host] != prefix else { return }
        prefixes[host] = prefix
        dirty.insert(host)
    }

    func applyModel(host: UUID, generation: UInt64, workspaces: [MuxWorkspace]) {
        // The model is newer in stream order than every title before it.
        hosts[host] = HostModel(
            generation: generation, rawWorkspaces: workspaces, titleOverlay: [:], workspaces: [], restoredFrom: nil
        )
        dirty.insert(host)
    }

    func applyTitle(host: UUID, pane: UInt64, title: String) {
        guard hosts[host] != nil else { return }
        hosts[host]?.titleOverlay[pane] = title
        dirty.insert(host)
    }

    func applyPalette(_ palette: PanePalette, pane: PaneRef) {
        palettes[pane] = palette
    }

    /// Drops the palettes of `host`'s panes that are not in `alive`.
    func removePalettes(host: UUID, notIn alive: Set<UInt64>) {
        palettes = palettes.filter { $0.key.host != host || alive.contains($0.key.pane) }
    }

    /// Drops a gone pane (and then empty tabs and workspaces) until the next model.
    func removePane(host: UUID, pane: UInt64) {
        palettes[PaneRef(host: host, pane: pane)] = nil
        guard var model = hosts[host] else { return }
        model.titleOverlay[pane] = nil
        model.rawWorkspaces = model.rawWorkspaces.removingPane(pane)
        hosts[host] = model
        dirty.insert(host)
    }

    func restore(
        host: UUID, workspaces: [MuxWorkspace], titles: [UInt64: String], savedAt: Date,
        palettes restored: [UInt64: PanePalette]
    ) {
        guard hosts[host] == nil else { return }
        hosts[host] = HostModel(
            generation: 0, rawWorkspaces: workspaces, titleOverlay: titles, workspaces: [], restoredFrom: savedAt
        )
        for (pane, palette) in restored { palettes[PaneRef(host: host, pane: pane)] = palette }
        dirty.insert(host)
    }

    func removeHosts(notIn keep: Set<UUID>) {
        for host in hosts.keys where !keep.contains(host) { hosts[host] = nil }
        palettes = palettes.filter { keep.contains($0.key.host) }
        prefixes = prefixes.filter { keep.contains($0.key) }
    }

    /// Recomputes the shown workspaces of hosts changed since the last call.
    func finishBatch() {
        for host in dirty {
            guard var model = hosts[host] else { continue }
            model.workspaces = Names.shownWorkspaces(
                host: host, workspaces: model.rawWorkspaces, prefix: prefixes[host], titles: model.titleOverlay
            )
            hosts[host] = model
        }
        dirty.removeAll()
    }
}

extension [MuxWorkspace] {
    /// These workspaces without `pane`, and without the tabs and workspaces that leaves empty.
    func removingPane(_ pane: UInt64) -> [MuxWorkspace] {
        compactMap { workspace in
            var workspace = workspace
            workspace.tabs = workspace.tabs.compactMap { tab in
                var tab = tab
                tab.panes.removeAll { $0.paneID == pane }
                return tab.panes.isEmpty ? nil : tab
            }
            return workspace.tabs.isEmpty ? nil : workspace
        }
    }
}
