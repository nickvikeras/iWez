import Foundation

/// What a cold start renders before the hosts are live (§4.6, §6.4). Activity marks are never
/// saved (§4.7).
public struct AppSnapshot: Sendable, Hashable, Codable {
    /// Rows are kept for at most this many recently viewed panes.
    public static let paneLimit = 8

    public struct Host: Sendable, Hashable, Codable {
        public var hostID: UUID
        /// The chip label when this host's data was last live.
        public var status: String
        /// When this host's workspaces and titles were last live: the save time, when it stopped
        /// being live in this run, or, for a host still showing data restored from an older
        /// snapshot, that snapshot's time.
        public var liveAt: Date
        public var workspaces: [MuxWorkspace]
        /// Live titles newer than `workspaces` (pane id → title).
        public var titles: [UInt64: String]

        public init(hostID: UUID, status: String, liveAt: Date, workspaces: [MuxWorkspace], titles: [UInt64: String]) {
            self.hostID = hostID
            self.status = status
            self.liveAt = liveAt
            self.workspaces = workspaces
            self.titles = titles
        }
    }

    public struct Pane: Sendable, Hashable, Codable {
        public var pane: PaneRef
        public var palette: PanePalette?
        /// Opaque rows blob from the renderer (`PaneRowStore.snapshot()`).
        public var rows: Data

        public init(pane: PaneRef, palette: PanePalette?, rows: Data) {
            self.pane = pane
            self.palette = palette
            self.rows = rows
        }
    }

    public var savedAt: Date
    public var hosts: [Host]
    /// Most recently viewed first.
    public var panes: [Pane]

    public init(savedAt: Date, hosts: [Host], panes: [Pane]) {
        self.savedAt = savedAt
        self.hosts = hosts
        self.panes = panes
    }

    /// `stale · N m`, whole minutes since `savedAt`.
    public static func staleLabel(savedAt: Date, now: Date) -> String {
        "stale · \(max(0, Int(now.timeIntervalSince(savedAt) / 60))) m"
    }
}

/// Reads and writes the snapshot file (atomic writes).
public struct SnapshotCache: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// `Caches/iWez/snapshot.json`.
    public static func defaultFileURL() throws -> URL {
        let base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return base.appending(path: "iWez", directoryHint: .isDirectory).appending(path: "snapshot.json")
    }

    public func save(_ snapshot: AppSnapshot) throws {
        let data = try JSONEncoder().encode(snapshot)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: [.atomic])
    }

    /// nil when no snapshot was saved.
    public func load() throws -> AppSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return try JSONDecoder().decode(AppSnapshot.self, from: Data(contentsOf: fileURL))
    }
}

extension IWezStores {
    /// Captures the stores for the snapshot cache. `rows` supplies the renderer's blob for a pane
    /// (nil when it has none); a pane restored from the previous snapshot and not rendered since
    /// keeps its restored rows.
    public func makeSnapshot(now: Date = Date(), rows: (PaneRef) -> Data?) -> AppSnapshot {
        let savedHosts = hosts.order.compactMap { id -> AppSnapshot.Host? in
            guard let hostModel = model.hosts[id] else { return nil }
            let status: String
            let liveAt: Date
            if let restoredAt = hostModel.restoredFrom {
                // A host that never went live this run keeps the time and status it was restored with.
                status = hosts.status(of: id)?.restoredSummary ?? hosts.chip(for: id, now: now).label
                liveAt = restoredAt
            } else if !hosts.isLive(id), let lastLiveAt = hosts.status(of: id)?.lastLiveAt {
                // Live earlier in this run: its data is from when it stopped being live.
                status = HostChip.live.label
                liveAt = lastLiveAt
            } else {
                status = hosts.chip(for: id, now: now).label
                liveAt = now
            }
            return AppSnapshot.Host(
                hostID: id, status: status, liveAt: liveAt, workspaces: hostModel.rawWorkspaces, titles: hostModel.titleOverlay
            )
        }
        let savedPanes = recentPanes.panes.compactMap { ref -> AppSnapshot.Pane? in
            guard let blob = rows(ref) ?? restoredPanes[ref]?.rows else { return nil }
            return AppSnapshot.Pane(pane: ref, palette: model.palettes[ref] ?? restoredPanes[ref]?.palette, rows: blob)
        }
        return AppSnapshot(savedAt: now, hosts: savedHosts, panes: savedPanes)
    }

    /// Cold start: shows the snapshot for every host that is still configured and has no live
    /// model yet. Call after `sync(records:)`.
    public func restore(_ snapshot: AppSnapshot) {
        let known = Set(hosts.order)
        for saved in snapshot.hosts where known.contains(saved.hostID) {
            let palettes = Dictionary(
                snapshot.panes.filter { $0.pane.host == saved.hostID }.compactMap { pane in pane.palette.map { (pane.pane.pane, $0) } },
                uniquingKeysWith: { first, _ in first }
            )
            model.restore(
                host: saved.hostID, workspaces: saved.workspaces, titles: saved.titles,
                savedAt: saved.liveAt, palettes: palettes
            )
            hosts.restore(summary: saved.status, host: saved.hostID)
        }
        for pane in snapshot.panes.reversed() where known.contains(pane.pane.host) {
            restoredPanes[pane.pane] = pane
            recentPanes.note(pane.pane)
        }
        model.finishBatch()
    }
}
