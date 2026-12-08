import Foundation
import Observation

/// §7.10 actions taken from this app and the mux's replies to them.
///
/// `perform(_:on:)` sends an action and records it in the same main-actor turn. The reply travels
/// the host's event stream and reaches `apply` in a later main-actor turn, so it always finds the
/// record.
@MainActor
@Observable
public final class ActionsStore {
    public struct Key: Sendable, Hashable {
        public var host: UUID
        /// The id `HostCommands.perform` returned.
        public var actionID: UInt64

        public init(host: UUID, actionID: UInt64) {
            self.host = host
            self.actionID = actionID
        }
    }

    public struct Record: Sendable, Hashable, Identifiable {
        public var id: Key
        public var action: PaneAction
        /// Nil while the action waits for its reply.
        public var result: ActionResult?

        public var host: UUID { id.host }
    }

    /// An action that failed, for an alert.
    public struct Failure: Sendable, Hashable, Identifiable {
        public var id: UUID
        public var host: UUID
        public var action: PaneAction
        /// The mux's reason, or why the app could not send the action.
        public var message: String
        public var date: Date
    }

    /// Records kept, oldest dropped first (an action whose reply never came drops out here too).
    public static let recordLimit = 64

    /// Oldest first.
    public private(set) var records: [Record] = []
    /// The most recent failure until `dismissFailure()`.
    public private(set) var latestFailure: Failure?

    @ObservationIgnored private var waiters: [Key: [UInt64: CheckedContinuation<ActionResult?, Never>]] = [:]
    @ObservationIgnored private var nextWaiterID: UInt64 = 0

    public init() {}

    /// Actions still waiting for their reply, oldest first.
    public var pending: [Record] {
        records.filter { $0.result == nil }
    }

    public func result(host: UUID, id: UInt64) -> ActionResult? {
        let key = Key(host: host, actionID: id)
        return records.first { $0.id == key }?.result
    }

    /// The pane a successful `spawnTab`, `spawnWorkspace` or `split` created.
    public func spawnedPane(host: UUID, id: UInt64) -> UInt64? {
        guard let result = result(host: host, id: id), result.ok else { return nil }
        return result.paneID
    }

    public func dismissFailure() {
        latestFailure = nil
    }

    /// Shows `message` as the failure of `action` on `host`, for an action the app decided not to
    /// send (for example a confirmation answered after the host reconnected).
    public func report(_ action: PaneAction, host: UUID, message: String, now: Date = Date()) {
        latestFailure = Failure(id: UUID(), host: host, action: action, message: message, date: now)
    }

    /// Sends `action` through `commands` and records it. Returns its id, or nil when the host owns
    /// no core (it was shut down); that is reported as `latestFailure`.
    @discardableResult
    public func perform(_ action: PaneAction, on commands: HostCommands, now: Date = Date()) -> UInt64? {
        let id = commands.perform(action)
        guard id != 0 else {
            latestFailure = Failure(
                id: UUID(), host: commands.hostID, action: action, message: "The host is not connected.", date: now
            )
            return nil
        }
        register(host: commands.hostID, action: action, id: id)
        return id
    }

    /// Records an action just sent.
    private func register(host: UUID, action: PaneAction, id: UInt64) {
        let key = Key(host: host, actionID: id)
        guard !records.contains(where: { $0.id == key }) else { return }
        records.append(Record(id: key, action: action, result: nil))
        if records.count > Self.recordLimit { records.removeFirst(records.count - Self.recordLimit) }
    }

    /// Waits for the reply to action `id` of `host`; nil after `timeout`, or when the host is
    /// removed or its core shut down (`forget(host:)`).
    public func awaitResult(host: UUID, id: UInt64, timeout: Duration) async -> ActionResult? {
        if let result = result(host: host, id: id) { return result }
        let key = Key(host: host, actionID: id)
        nextWaiterID += 1
        let waiter = nextWaiterID
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resume(key: key, waiter: waiter, with: nil)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            waiters[key, default: [:]][waiter] = continuation
        }
    }

    func apply(_ result: ActionResult, host: UUID, date: Date) {
        let key = Key(host: host, actionID: result.id)
        if let index = records.firstIndex(where: { $0.id == key }) {
            guard records[index].result == nil else { return }
            records[index].result = result
            noteFinished(records[index], result: result, date: date)
        }
        if let resolved = waiters.removeValue(forKey: key) {
            for continuation in resolved.values { continuation.resume(returning: result) }
        }
    }

    func removeHosts(notIn keep: Set<UUID>) {
        drop { !keep.contains($0) }
        if let failure = latestFailure, !keep.contains(failure.host) { latestFailure = nil }
    }

    /// `host`'s core was shut down: its records and waiters (resumed with nil) go, because the
    /// next core of the host numbers its actions from 1 again. A failure on screen stays.
    func forget(host: UUID) {
        drop { $0 == host }
    }

    private func drop(hosts dropped: (UUID) -> Bool) {
        records.removeAll { dropped($0.host) }
        for key in waiters.keys where dropped(key.host) {
            guard let resolved = waiters.removeValue(forKey: key) else { continue }
            for continuation in resolved.values { continuation.resume(returning: nil) }
        }
    }

    private func noteFinished(_ record: Record, result: ActionResult, date: Date) {
        guard !result.ok else { return }
        latestFailure = Failure(
            id: UUID(), host: record.host, action: record.action,
            message: result.message ?? "The mux refused the action.", date: date
        )
    }

    private func resume(key: Key, waiter: UInt64, with result: ActionResult?) {
        guard let continuation = waiters[key]?.removeValue(forKey: waiter) else { return }
        if waiters[key]?.isEmpty == true { waiters[key] = nil }
        continuation.resume(returning: result)
    }
}
