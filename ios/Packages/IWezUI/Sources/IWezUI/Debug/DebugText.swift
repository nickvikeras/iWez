import Foundation
import IWezModel

/// Formatting and file reading for the Debug screen (§4.5, §6.1, §7.2).
public enum DebugText {
    /// `512 B/s`, `12.3 KB/s`, `4.0 MB/s` (1024-based).
    public static func rate(bytesPerSecond value: Double) -> String {
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var amount = max(0, value)
        var unit = 0
        while amount >= 1024, unit < units.count - 1 {
            amount /= 1024
            unit += 1
        }
        return unit == 0 ? "\(Int(amount.rounded())) \(units[0])" : String(format: "%.1f %@", amount, units[unit])
    }

    /// `3.5 msg/s`.
    public static func messageRate(_ value: Double) -> String {
        String(format: "%.1f msg/s", max(0, value))
    }

    /// The last `maxLines` complete lines of the file within its last `maxBytes`, oldest first;
    /// nil when the file cannot be read. A line cut by the byte window is dropped.
    public static func tail(of url: URL, maxLines: Int = 200, maxBytes: Int = 64 * 1024) -> [String]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() ?? Data() else { return nil }
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines.suffix(maxLines).map(String.init)
    }

    /// `wezterm <version> · codec <n> · via <host> (<transport>) · <ms> ms` for a live host, else nil.
    public static func versions(of state: HostConnectionState?) -> String? {
        guard case let .live(version, codec, via, transport, connectMs)? = state else { return nil }
        return "wezterm \(version) · codec \(codec) · via \(via) (\(transport)) · \(Int(connectMs.rounded())) ms"
    }

    /// A test connection's result, one line (host setup, §7.2).
    public static func testResult(_ result: TestResult) -> String {
        switch result {
        case let .ok(version, codec, via, transport, hostKey, connectMs, panes):
            "wezterm \(version), codec \(codec), \(panes) \(panes == 1 ? "pane" : "panes"), via \(via) (\(transport)) in \(Int(connectMs.rounded())) ms; host key \(hostKey)"
        case let .hostKeyUnknown(host, port, offered):
            BoardText.trustQuestion(offered: offered, host: host, port: port)
        case let .hostKeyMismatch(host, port, expected, offered):
            "\(BoardText.mismatchMessage(host: host, port: port)) Expected \(expected), offered \(offered)."
        case let .codecMismatch(server, client):
            "The host speaks codec \(server); this build speaks codec \(client)."
        case let .failed(stage, reason):
            "\(stage): \(reason)"
        }
    }
}
