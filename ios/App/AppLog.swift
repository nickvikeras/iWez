import Foundation
import Synchronization

/// Files the app writes into its data container's `Documents/`, where the session scripts fetch
/// them (`simctl get_app_container`, `devicectl device copy from`).
enum AppFiles {
    /// `yyyyMMdd-HHmmss` (UTC) of this launch; names the launch's log file.
    static let launchStamp: String = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }()

    static var documents: URL { URL.documentsDirectory }
    /// This launch's log: `Documents/logs/app-<stamp>.log`.
    static var launchLog: URL { documents.appending(path: "logs/app-\(launchStamp).log") }
    /// Where `HostDirectory` puts this run's PDU trace file.
    static var traceDirectory: URL { documents.appending(path: "traces", directoryHint: .isDirectory) }
    /// The device key's `authorized_keys` line.
    static var publicKey: URL { documents.appending(path: "iwez-pubkey.txt") }
}

/// Machine-readable event log: one `t_ms=<ms> IWEZ <event> key=value…` line per state change,
/// model, mark, frame summary and lifecycle step, written to stderr (captured by `simctl launch
/// --stderr=`) and to this launch's log file. `t_ms` is milliseconds since the log was opened
/// (at launch) on the continuous monotonic clock, which keeps counting while the app is suspended;
/// it is taken under the write lock, so it never decreases down the file. Each line is written
/// before `event(_:)` returns, so the file is complete after a crash or a kill. Free text (reasons,
/// titles, notification bodies) goes last on a line, or has its line breaks replaced, so the other
/// fields stay one token each.
final class AppLog: Sendable {
    static let shared = AppLog(fileURL: AppFiles.launchLog)

    let fileURL: URL
    private let opened = ContinuousClock.now
    private let file: Mutex<FileHandle?>

    init(fileURL: URL) {
        self.fileURL = fileURL
        let manager = FileManager.default
        try? manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: fileURL.path(percentEncoded: false)) {
            manager.createFile(atPath: fileURL.path(percentEncoded: false), contents: nil)
        }
        let handle = try? FileHandle(forWritingTo: fileURL)
        _ = try? handle?.seekToEnd()
        file = Mutex(handle)
    }

    func event(_ text: String) {
        file.withLock { handle in
            let data = Data(("t_ms=\(Self.milliseconds(ContinuousClock.now - opened)) IWEZ " + text + "\n").utf8)
            FileHandle.standardError.write(data)
            try? handle?.write(contentsOf: data)
        }
    }

    /// `text` with line breaks and tabs replaced by spaces.
    static func oneLine(_ text: String) -> String {
        String(text.map { $0.isNewline || $0 == "\t" ? " " : $0 })
    }

    /// `text` as one token: whitespace replaced by `_`, `-` when empty.
    static func token(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return "-" }
        return String(text.map { $0.isWhitespace ? "_" : $0 })
    }

    static func flag(_ value: Bool) -> String { value ? "1" : "0" }

    static func milliseconds(_ duration: Duration) -> String {
        let components = duration.components
        let ms = Double(components.seconds) * 1e3 + Double(components.attoseconds) / 1e15
        return String(format: "%.1f", ms)
    }
}
