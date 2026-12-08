import Dispatch
import Foundation
import Synchronization

/// Closes one host's connection from any thread and learns from the core's own callback when the
/// connection is closed (DESIGN §4.5, §6.4).
///
/// The background close has to work while Swift tasks and the main actor run late (stretched
/// timers, delayed hops): `close()` calls the core's synchronous `disconnect()` on the calling
/// thread, and the core's `.closed` state is observed inside `HostEventSink.yield`, on the core's
/// delivery thread, so neither closing nor waiting goes through `HostActor` or the main actor.
///
/// Phases: `open` → `close()` → `closing` → the core reports `.closed` → `closed`; `reopen()`
/// (the host connects again) → `open`.
public final class HostConnectionCloser: Sendable {
    public enum Phase: Sendable, Equatable {
        case open
        case closing(requestedAt: ContinuousClock.Instant)
        case closed(requestedAt: ContinuousClock.Instant, closedAt: ContinuousClock.Instant)
    }

    private struct State {
        var core: (any HostCore)?
        var phase: Phase = .open
        var waiters: [UInt64: @Sendable () -> Void] = [:]
        var nextWaiter: UInt64 = 0
        var stoppedInTerminalState = false
    }

    private let state = Mutex(State())

    public init() {}

    /// The core to close; `HostActor` hands it over once the factory made it.
    func attach(_ core: any HostCore) {
        state.withLock { $0.core = core }
    }

    public var phase: Phase { state.withLock { $0.phase } }

    /// `close()` was called since the host last connected (closing or closed).
    public var closeRequested: Bool { phase != .open }

    /// The core reported `.closed` after the latest `close()`.
    public var isClosed: Bool {
        if case .closed = phase { true } else { false }
    }

    /// When the core reported `.closed` after the latest `close()`.
    public var closedAt: ContinuousClock.Instant? {
        if case let .closed(_, closedAt) = phase { closedAt } else { nil }
    }

    /// The core's supervisor stopped in a terminal state (host key unknown or changed, auth
    /// failed, codec mismatch, offline with no retry; §6.3) and no later attempt started. Such a
    /// host stays stopped through a background close; only an explicit Reconnect or a record
    /// change, which build a new host, start it again.
    public var stoppedInTerminalState: Bool { state.withLock { $0.stoppedInTerminalState } }

    /// Sends the core's graceful disconnect now, on the calling thread; `.closed` follows on the
    /// host's sink. Does nothing once the core reported `.closed`. Calling it again while closing
    /// sends the disconnect again (the core ignores a repeat). Returns whether it sent one.
    @discardableResult
    public func close() -> Bool {
        let core: (any HostCore)? = state.withLock { state in
            switch state.phase {
            case .closed:
                return nil
            case .open:
                state.phase = .closing(requestedAt: .now)
            case .closing:
                break
            }
            return state.core
        }
        // Outside the lock: the core may report `.closed` from inside `disconnect()`.
        core?.disconnect()
        return core != nil
    }

    /// Forwards a network path change to the core unless `close()` was called since the host last
    /// connected. Checked and forwarded under the lock `close()` takes, so a change racing the
    /// background close cannot restart the connection after the disconnect. The core returns at
    /// once and reports states from its own delivery thread, so `observe(_:)` never runs inside.
    func networkChanged() {
        state.withLock { state in
            guard case .open = state.phase else { return }
            state.core?.networkChanged()
        }
    }

    /// The host connects again: back to `open`. Waiters still pending are woken.
    func reopen() {
        let waiters = state.withLock { state in
            state.phase = .open
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter() }
    }

    /// Called by the host's sink for every connection state the core reports, on the thread the
    /// core reports it on.
    func observe(_ reported: HostConnectionState) {
        // A `.closed` keeps what the supervisor stopped in.
        if case .closed = reported {} else {
            state.withLock { $0.stoppedInTerminalState = reported.isTerminal }
        }
        guard case .closed = reported else { return }
        let waiters: [@Sendable () -> Void] = state.withLock { state in
            guard case let .closing(requestedAt) = state.phase else { return [] }
            state.phase = .closed(requestedAt: requestedAt, closedAt: .now)
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter() }
    }

    /// Blocks the calling thread until the core reports `.closed` after `close()`, or until
    /// `deadline`. Returns whether it is closed; false at once when no close was requested. Needs
    /// neither an actor nor the main actor, so it may run on any thread, the main thread included.
    public func waitUntilClosed(deadline: ContinuousClock.Instant) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        guard let id = register({ semaphore.signal() }) else { return isClosed }
        if semaphore.wait(timeout: Self.dispatchTime(deadline)) == .timedOut {
            unregister(id)
        }
        return isClosed
    }

    /// Registers `waiter` for the next `.closed`; nil when it need not wait (closed already, or
    /// no close requested).
    private func register(_ waiter: @escaping @Sendable () -> Void) -> UInt64? {
        state.withLock { state in
            guard case .closing = state.phase else { return nil }
            state.nextWaiter += 1
            state.waiters[state.nextWaiter] = waiter
            return state.nextWaiter
        }
    }

    private func unregister(_ id: UInt64) {
        _ = state.withLock { $0.waiters.removeValue(forKey: id) }
    }

    private static func dispatchTime(_ deadline: ContinuousClock.Instant) -> DispatchTime {
        let left = (deadline - .now).components
        let nanoseconds = max(0, left.seconds * 1_000_000_000 + left.attoseconds / 1_000_000_000)
        return .now() + .nanoseconds(Int(clamping: nanoseconds))
    }
}
