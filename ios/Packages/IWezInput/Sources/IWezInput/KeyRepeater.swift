/// Repeats a held hardware key (§6.6), because UIKit does not repeat presses: after `delay`, and
/// then every `interval`, it runs `send` until `stop()`.
@MainActor
final class KeyRepeater {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    private let sleep: Sleep
    private(set) var task: Task<Void, Never>?

    init(sleep: @escaping Sleep = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    isolated deinit {
        task?.cancel()
    }

    func start(delay: Duration, interval: Duration, _ send: @escaping @MainActor () -> Void) {
        stop()
        task = Task { [sleep] in
            var delay = delay
            while true {
                do { try await sleep(delay) } catch { return }
                // A stop that lands after the sleep's timer fired, before this task resumes on
                // the main actor, leaves the sleep returning normally: that repeat is not sent,
                // so no key arrives after its release or after the next key.
                guard !Task.isCancelled else { return }
                send()
                delay = interval
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}
