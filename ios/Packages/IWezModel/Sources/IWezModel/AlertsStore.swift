import Foundation
import Observation

/// In-app banners (§7.8): notifications from panes the user is not viewing. Tapping one jumps to
/// `pane`.
@MainActor
@Observable
public final class AlertsStore {
    public struct Banner: Sendable, Hashable, Identifiable {
        public var id: UUID
        public var pane: PaneRef
        public var title: String?
        public var body: String
        public var date: Date
    }

    nonisolated public static let queueLimit = 16

    /// Oldest first; beyond `queueLimit` the oldest banners are dropped.
    public private(set) var queue: [Banner] = []

    public init() {}

    /// The banner to show now.
    public var current: Banner? { queue.first }

    public func dismiss(_ id: UUID) {
        queue.removeAll { $0.id == id }
    }

    /// Drops every banner of `pane` (it was opened or viewed).
    public func dismissAll(for pane: PaneRef) {
        queue.removeAll { $0.pane == pane }
    }

    func enqueue(pane: PaneRef, title: String?, body: String, date: Date) {
        queue.append(Banner(id: UUID(), pane: pane, title: title, body: body, date: date))
        if queue.count > Self.queueLimit { queue.removeFirst(queue.count - Self.queueLimit) }
    }

    func removeHosts(notIn keep: Set<UUID>) {
        queue.removeAll { !keep.contains($0.pane.host) }
    }
}

/// The Debug screen's data (§4.5, §7.2): the latest ingest sample per host and a bounded log of
/// SSH events, warnings, state changes and resume outcomes.
@MainActor
@Observable
public final class IngestStore {
    public struct LogEntry: Sendable, Hashable, Identifiable {
        public enum Kind: Sendable, Hashable {
            case state
            case resume
            case ssh
            case warning
        }

        public var id: UInt64
        public var host: UUID
        public var date: Date
        public var kind: Kind
        public var message: String
    }

    public static let logLimit = 500

    public private(set) var latest: [UUID: IngestSample] = [:]
    /// Oldest first.
    public private(set) var log: [LogEntry] = []
    @ObservationIgnored private var nextID: UInt64 = 0

    public init() {}

    public func log(for host: UUID) -> [LogEntry] {
        log.filter { $0.host == host }
    }

    func apply(_ sample: IngestSample, host: UUID) {
        latest[host] = sample
    }

    func append(host: UUID, kind: LogEntry.Kind, message: String, date: Date) {
        log.append(LogEntry(id: nextID, host: host, date: date, kind: kind, message: message))
        nextID += 1
        if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
    }

    func removeHosts(notIn keep: Set<UUID>) {
        latest = latest.filter { keep.contains($0.key) }
        log.removeAll { !keep.contains($0.host) }
    }
}
