import Foundation
import Network
import Synchronization

/// `NWPathMonitor` → `onChange` on real path changes only (DESIGN §4.6): the first report is the
/// starting path, and a report whose status and interfaces equal the previous one's is ignored.
@MainActor
final class NetworkPathWatcher {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "dev.nickv.iwez.network-path")
    private let log: AppLog
    private let onChange: @Sendable () -> Void

    init(log: AppLog, onChange: @escaping @Sendable () -> Void) {
        self.log = log
        self.onChange = onChange
    }

    func start() {
        monitor.pathUpdateHandler = Self.handler(log: log, onChange: onChange)
        monitor.start(queue: queue)
    }

    /// The last path signature seen.
    private final class PathMemory: Sendable {
        let signature = Mutex<String?>(nil)
    }

    /// Built outside the main actor: the monitor calls it on `queue`.
    private nonisolated static func handler(
        log: AppLog, onChange: @escaping @Sendable () -> Void
    ) -> @Sendable (NWPath) -> Void {
        let memory = PathMemory()
        return { path in
            let signature = Self.signature(of: path)
            let changed = memory.signature.withLock { previous -> Bool in
                defer { previous = signature }
                return previous != nil && previous != signature
            }
            guard changed else { return }
            log.event("network path=\(signature)")
            onChange()
        }
    }

    /// `<status> <type>:<name>,…`, e.g. `satisfied wifi:en0,other:utun4`.
    private nonisolated static func signature(of path: NWPath) -> String {
        let interfaces = path.availableInterfaces.map { "\($0.type):\($0.name)" }.joined(separator: ",")
        return "\(path.status) \(interfaces.isEmpty ? "-" : interfaces)"
    }
}
