import Foundation
import Observation

/// A host's connection chip on the Board (§7.2).
public enum HostChip: Sendable, Hashable {
    case notSetUp
    /// No connection running (before the first connect, or after `disconnect()`).
    case disconnected
    case connecting
    case live
    /// `minutes` since the first failure of this outage.
    case offline(minutes: Int, reason: String)
    case codecMismatch(server: UInt32, client: UInt32)
    case hostKeyUnknown(host: String, port: UInt16, offered: String)
    case hostKeyMismatch(host: String, port: UInt16, expected: String, offered: String)
    case authFailed(reason: String)

    public var label: String {
        switch self {
        case .notSetUp: "○ not set up"
        case .disconnected: "○ disconnected"
        case .connecting: "◌ connecting"
        case .live: "● live"
        case let .offline(minutes, reason): "⚠ offline · \(minutes) m (\(reason))"
        case let .codecMismatch(server, client): "⚠ codec \(server) ≠ \(client)"
        case .hostKeyUnknown: "⚠ unknown host key"
        case .hostKeyMismatch: "⚠ host key changed"
        case let .authFailed(reason): "⚠ auth failed (\(reason))"
        }
    }
}

/// Per-host connection state for the Board chips and the host-key prompts.
@MainActor
@Observable
public final class HostsStore {
    public struct HostStatus: Sendable, Hashable {
        public var alias: String
        public var isSetUp: Bool
        public var state: HostConnectionState?
        /// First failure of the current outage; cleared once the host is live again.
        public var offlineSince: Date?
        /// Reason of the latest failure of the current outage (§4.6: "Tailscale not connected" when
        /// the MagicDNS name did not resolve).
        public var offlineReason: String?
        public var lastResume: ResumeOutcome?
        /// The chip label saved with the snapshot this host was restored from, e.g. `● live`. Set
        /// only while the host shows restored data (`ModelStore.staleLabel(host:now:)` is non-nil);
        /// cleared when its first live model arrives.
        public var restoredSummary: String?
        /// When the host last stopped being live in this run; nil until it has.
        public var lastLiveAt: Date?
    }

    /// Board order: the host records' order.
    public private(set) var order: [UUID] = []
    public private(set) var hosts: [UUID: HostStatus] = [:]
    /// The number of each host's latest live session (see `liveSession(of:)`).
    private var liveSessions: [UUID: UInt64] = [:]
    private var lastLiveSession: UInt64 = 0

    public init() {}

    public func status(of host: UUID) -> HostStatus? { hosts[host] }

    public func isLive(_ host: UUID) -> Bool {
        if case .live = hosts[host]?.state { return true }
        return false
    }

    /// The number of the host's current live session, or nil while it is not live. Every time a
    /// host becomes live it gets a number no earlier session had. WezTerm's pane and tab ids are
    /// valid only within one mux lifetime (§7.1) and restart when the mux restarts, so a question
    /// about server ids (§7.10 close, rename) is answered only in the session it was asked in.
    public func liveSession(of host: UUID) -> UInt64? {
        isLive(host) ? liveSessions[host] : nil
    }

    public func chip(for host: UUID, now: Date = Date()) -> HostChip {
        guard let status = hosts[host], status.isSetUp else { return .notSetUp }
        switch status.state {
        case nil, .closed?:
            return .disconnected
        case .connecting?:
            // A reconnect attempt inside an outage keeps showing the outage.
            if let since = status.offlineSince, let reason = status.offlineReason {
                return .offline(minutes: Self.minutes(from: since, to: now), reason: reason)
            }
            return .connecting
        case .live?:
            return .live
        case let .offline(reason, _, _, tailscaleDown)?:
            let since = status.offlineSince ?? now
            return .offline(minutes: Self.minutes(from: since, to: now), reason: status.offlineReason ?? Self.offlineReason(reason, tailscaleDown))
        case let .codecMismatch(server, client)?:
            return .codecMismatch(server: server, client: client)
        case let .hostKeyUnknown(host, port, offered)?:
            return .hostKeyUnknown(host: host, port: port, offered: offered)
        case let .hostKeyMismatch(host, port, expected, offered)?:
            return .hostKeyMismatch(host: host, port: port, expected: expected, offered: offered)
        case let .authFailed(reason)?:
            return .authFailed(reason: reason)
        }
    }

    func configure(records: [HostRecord]) {
        order = records.map(\.id)
        var updated: [UUID: HostStatus] = [:]
        for record in records {
            var status = hosts[record.id]
                ?? HostStatus(
                    alias: record.alias, isSetUp: record.isSetUp, state: nil, offlineSince: nil, offlineReason: nil,
                    lastResume: nil, restoredSummary: nil, lastLiveAt: nil
                )
            status.alias = record.alias
            status.isSetUp = record.isSetUp
            updated[record.id] = status
        }
        hosts = updated
        liveSessions = liveSessions.filter { updated[$0.key] != nil }
    }

    /// `date`: when the host changed to `state`. A `.closed` after a terminal state (§6.3 hard
    /// stop: host key unknown or changed, auth failed, codec mismatch, offline with no retry)
    /// keeps that state, so a background close does not hide why the host stopped; the next
    /// attempt (Reconnect, a record change) replaces it.
    func apply(state: HostConnectionState, host: UUID, date: Date) {
        guard var status = hosts[host] else { return }
        if case .closed = state, let current = status.state, current.isTerminal { return }
        if case .live? = status.state {
            if case .live = state {} else { status.lastLiveAt = date }
        }
        switch state {
        case let .offline(reason, sinceUnixMs, _, tailscaleDown):
            let since = Date(timeIntervalSince1970: TimeInterval(sinceUnixMs) / 1000)
            status.offlineSince = min(status.offlineSince ?? since, since)
            status.offlineReason = Self.offlineReason(reason, tailscaleDown)
        case .connecting:
            break
        default:
            status.offlineSince = nil
            status.offlineReason = nil
        }
        if case .live = state, !isLive(host) {
            lastLiveSession += 1
            liveSessions[host] = lastLiveSession
        }
        status.state = state
        hosts[host] = status
    }

    func apply(resume: ResumeOutcome, host: UUID) {
        hosts[host]?.lastResume = resume
    }

    func restore(summary: String, host: UUID) {
        hosts[host]?.restoredSummary = summary
    }

    func clearRestoredSummary(host: UUID) {
        guard hosts[host]?.restoredSummary != nil else { return }
        hosts[host]?.restoredSummary = nil
    }

    static func minutes(from since: Date, to now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(since) / 60))
    }

    static func offlineReason(_ reason: String, _ tailscaleDown: Bool) -> String {
        tailscaleDown ? "Tailscale not connected" : reason
    }
}

extension HostConnectionState {
    /// The core's supervisor stopped here and does not retry by itself (§6.3).
    var isTerminal: Bool {
        switch self {
        case .hostKeyUnknown, .hostKeyMismatch, .authFailed, .codecMismatch, .offline(_, _, false, _): true
        case .connecting, .live, .offline, .closed: false
        }
    }
}
