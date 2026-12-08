import Foundation
import Observation

/// What the palette was last looking at (§7.12 "Order"): a visit stamp per pane, tab and
/// workspace, from one increasing counter, so a higher stamp is a more recent visit. Tabs are
/// keyed by their shown name (§7.1) and workspaces by their raw name, so a tab keeps its place in
/// the order after the mux restarts, and a place with no tab shares its tab's key. Only the newest
/// `limit` stamps are kept. With `defaults`, the stamps are saved there after every change and
/// survive a relaunch; without, they live in memory only (tests).
@MainActor
@Observable
public final class VisitHistory {
    public static let defaultLimit = 500
    static let defaultsKey = "iwez.visits"

    /// A visited thing: a pane, a tab or a workspace of a host.
    public enum Key: Hashable, Sendable, Codable {
        case pane(PaneRef)
        case tab(host: UUID, workspace: String, name: String)
        case workspace(host: UUID, name: String)

        var host: UUID {
            switch self {
            case let .pane(pane): pane.host
            case let .tab(host, _, _), let .workspace(host, _): host
            }
        }
    }

    private struct Saved: Codable {
        var sequence: UInt64
        var stamps: [Stamp]
    }

    private struct Stamp: Codable {
        var key: Key
        var stamp: UInt64
    }

    public let limit: Int
    private(set) var stamps: [Key: UInt64] = [:]
    @ObservationIgnored private var sequence: UInt64 = 0
    @ObservationIgnored private let defaults: UserDefaults?

    public init(defaults: UserDefaults? = nil, limit: Int = VisitHistory.defaultLimit) {
        self.defaults = defaults
        self.limit = limit
        if let data = defaults?.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            sequence = saved.sequence
            for entry in saved.stamps { stamps[entry.key] = entry.stamp }
        }
    }

    /// The stamp of `key`'s latest visit, or nil when it was never visited (or was forgotten).
    public func stamp(_ key: Key) -> UInt64? {
        stamps[key]
    }

    /// The visited panes, most recent first.
    public var panesByRecency: [PaneRef] {
        stamps.compactMap { key, stamp -> (PaneRef, UInt64)? in
            if case let .pane(pane) = key { (pane, stamp) } else { nil }
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    /// A visit to `pane`, in tab `tab` (its shown name) of workspace `workspace` (its raw name);
    /// tab and workspace are nil when the model does not show the pane.
    func visit(_ pane: PaneRef, tab: String?, workspace: String?) {
        if let workspace {
            sequence += 1
            stamps[.workspace(host: pane.host, name: workspace)] = sequence
            if let tab {
                sequence += 1
                stamps[.tab(host: pane.host, workspace: workspace, name: tab)] = sequence
            }
        }
        sequence += 1
        stamps[.pane(pane)] = sequence
        trim()
        save()
    }

    /// The pane closed: its stamp goes (a later pane may get its id).
    func forget(_ pane: PaneRef) {
        guard stamps.removeValue(forKey: .pane(pane)) != nil else { return }
        save()
    }

    /// Drops `host`'s pane stamps except those of the panes in `alive`. Pane ids are unique only
    /// within one mux (§7.1): after a restart new panes would inherit old stamps.
    func forgetPanes(host: UUID, keeping alive: Set<UInt64> = []) {
        let before = stamps.count
        stamps = stamps.filter { key, _ in
            guard case let .pane(pane) = key, pane.host == host else { return true }
            return alive.contains(pane.pane)
        }
        if stamps.count != before { save() }
    }

    /// Drops the stamps of hosts that no longer exist.
    func removeHosts(notIn keep: Set<UUID>) {
        let before = stamps.count
        stamps = stamps.filter { keep.contains($0.key.host) }
        if stamps.count != before { save() }
    }

    private func trim() {
        guard stamps.count > limit else { return }
        let kept = stamps.sorted { $0.value > $1.value }.prefix(limit)
        stamps = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    private func save() {
        guard let defaults else { return }
        let saved = Saved(sequence: sequence, stamps: stamps.map { Stamp(key: $0.key, stamp: $0.value) })
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
