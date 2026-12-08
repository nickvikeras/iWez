import Foundation
import IWezModel

/// Text the Board shows or speaks (§7.2, §7.8, §7.9). Titles and names are never rewritten here.
public enum BoardText {
    /// `⊞N` for a split tab with N panes; nil for a single pane.
    public static func splitBadge(paneCount: Int) -> String? {
        paneCount > 1 ? "⊞\(paneCount)" : nil
    }

    /// `host:port`, with an IPv6 literal in brackets.
    public static func endpoint(host: String, port: UInt16) -> String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// The trust-on-first-use question (§6.3).
    public static func trustQuestion(offered: String, host: String, port: UInt16) -> String {
        "Trust \(offered) offered by \(endpoint(host: host, port: port))?"
    }

    /// The hard stop for a changed host key (§6.3).
    public static func mismatchMessage(host: String, port: UInt16) -> String {
        "The host key of \(endpoint(host: host, port: port)) changed. iWez will not connect to it."
    }

    /// Short progress text next to the indicator: `42%`, `error 42%`, `error`; nil when there is
    /// no number to show.
    public static func progressText(_ progress: PaneProgress) -> String? {
        switch progress {
        case .none, .indeterminate: nil
        case let .percent(value): "\(value)%"
        case let .error(value): value > 0 ? "error \(value)%" : "error"
        }
    }

    /// What VoiceOver reads for a set of marks; nil when there are none.
    public static func marksAccessibilityLabel(_ marks: ActivityMarks) -> String? {
        var parts: [String] = []
        if marks.bell { parts.append("bell") }
        if let notification = marks.notification { parts.append("notification: \(notification)") }
        switch marks.progress {
        case .none: break
        case .indeterminate: parts.append("in progress")
        case let .percent(value): parts.append("progress \(value) percent")
        case let .error(value): parts.append(value > 0 ? "progress error at \(value) percent" : "progress error")
        }
        if marks.newOutput { parts.append("new output") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// What VoiceOver reads for a host chip (the visible label starts with a symbol).
    public static func chipAccessibilityLabel(_ chip: HostChip) -> String {
        switch chip {
        case .notSetUp: "not set up"
        case .disconnected: "disconnected"
        case .connecting: "connecting"
        case .live: "live"
        case let .offline(minutes, reason):
            "offline for \(minutes) \(minutes == 1 ? "minute" : "minutes"), \(reason)"
        case let .codecMismatch(server, client): "codec mismatch: host speaks \(server), iWez speaks \(client)"
        case .hostKeyUnknown: "unknown host key"
        case .hostKeyMismatch: "host key changed"
        case let .authFailed(reason): "authentication failed, \(reason)"
        }
    }

    /// Where a notification banner comes from: `host › workspace › tab`, as far as it is known.
    public static func bannerSource(hostAlias: String?, workspace: String?, tab: String?) -> String {
        [hostAlias, workspace, tab].compactMap(\.self).joined(separator: " › ")
    }

    /// A "Reconnect now" row for a connection that failed or stopped (§4.6): offline (retrying on
    /// its own, this skips the backoff; or stopped because the host did not answer), auth failed
    /// or codec mismatch (terminal until retried).
    public static func offersReconnect(_ chip: HostChip) -> Bool {
        switch chip {
        case .offline, .authFailed, .codecMismatch: true
        default: false
        }
    }

    /// `stale · 3 m (was ● live)`: the stale label (§4.6) with the chip saved in the snapshot.
    public static func staleText(_ stale: String, restoredSummary: String?) -> String {
        guard let summary = restoredSummary, !summary.isEmpty else { return stale }
        return "\(stale) (was \(summary))"
    }
}
