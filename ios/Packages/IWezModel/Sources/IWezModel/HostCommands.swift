import Foundation
import Synchronization

/// One claimant of the per-pane input lock (§7.7: one input lock per pane): each terminal screen's
/// input controller makes one and uses it for every pane it arms.
public struct InputHolder: Hashable, Sendable {
    public let id: UUID

    public init(id: UUID = UUID()) {
        self.id = id
    }
}

/// A host's input (§6.6) and action (§7.10) entry point, callable synchronously from any thread.
///
/// The UI calls it straight from the main actor, so keystrokes reach the core in the order they
/// were typed, with no `Task` hop per key. Every call forwards to the `HostCore` the host owns,
/// under one lock, so calls from different threads are also forwarded one at a time.
///
/// Every scene shares the host's one `HostCommands` (§6.2), which keeps one input lock per pane
/// (§7.7): at most one `InputHolder` holds a pane at a time, and only the holder's sends reach the
/// core. The last claimant wins: arming a pane another holder holds disarms it for that holder
/// first and then calls the holder's `onRevoked`. Each time the pane's lock is released later,
/// every holder it was taken from that still waits for it is told through its `onReleased`, so
/// it can claim the pane again; a holder stops waiting when it claims the pane again or disarms
/// it. Several panes can be held at once, by the same or different holders. A pane that closed
/// holds no lock.
///
/// After `HostActor.shutdown()` the host owns no core: `armInput` does nothing, `send` and
/// `sendOnce` return false, `upload` fails, and `perform` returns 0. The core's action ids start
/// at 1, so 0 always means "nothing was sent"; `ActionsStore.perform(_:on:)` reports it as a
/// failed action.
public final class HostCommands: Sendable {
    /// The log token of the disarm that takes a pane from its holder for another claimant.
    public static let claimedReason = "claimed-by-another-screen"
    /// `upload`'s failure once the host owns no core.
    public static let notConnectedMessage = "not connected"

    private struct Lock: Sendable {
        var holder: InputHolder
        var onRevoked: @Sendable (UInt64) -> Void
        var onReleased: @Sendable (UInt64) -> Void
    }

    /// A holder a claim took a pane from, waiting for the pane's lock to be released.
    private struct Revoked: Sendable {
        var holder: InputHolder
        var onReleased: @Sendable (UInt64) -> Void
    }

    private struct State: Sendable {
        var core: (any HostCore)?
        var locks: [UInt64: Lock] = [:]
        /// Per pane, the holders claims took it from, oldest first.
        var revoked: [UInt64: [Revoked]] = [:]

        mutating func forgetRevoked(_ holder: InputHolder, pane: UInt64) {
            revoked[pane]?.removeAll { $0.holder == holder }
            if revoked[pane]?.isEmpty == true { revoked[pane] = nil }
        }
    }

    public let hostID: UUID
    private let state: Mutex<State>

    init(hostID: UUID, core: any HostCore) {
        self.hostID = hostID
        self.state = Mutex(State(core: core))
    }

    /// Each armed pane and the holder that holds it.
    public var armedPanes: [UInt64: InputHolder] {
        state.withLock { $0.locks.mapValues(\.holder) }
    }

    /// The holder of `pane`'s input lock, or nil when the pane is not armed.
    public func holder(of pane: UInt64) -> InputHolder? {
        state.withLock { $0.locks[pane]?.holder }
    }

    /// Arms input for `pane` for `holder` (§6.6), taking the pane's lock. When another holder held
    /// it, the core first disarms the pane for it (its unsent input is discarded) and that
    /// holder's `onRevoked(pane)` runs once, after the lock is released, on the calling thread;
    /// that holder's `onReleased(pane)` runs once the pane's lock is released later (see
    /// `disarmInput`). Arming a pane `holder` already holds arms it again and keeps the latest
    /// callbacks. `reason` is a log token.
    public func armInput(
        pane: UInt64, holder: InputHolder, reason: String, onRevoked: @escaping @Sendable (UInt64) -> Void,
        onReleased: @escaping @Sendable (UInt64) -> Void = { _ in }
    ) {
        let revoked: (@Sendable (UInt64) -> Void)? = state.withLock { state in
            guard let core = state.core else { return nil }
            let previous = state.locks[pane].flatMap { $0.holder == holder ? nil : $0 }
            if previous != nil { core.disarmInput(pane: pane, reason: Self.claimedReason) }
            core.armInput(pane: pane, reason: reason)
            state.locks[pane] = Lock(holder: holder, onRevoked: onRevoked, onReleased: onReleased)
            state.forgetRevoked(holder, pane: pane)
            if let previous {
                state.revoked[pane, default: []].append(Revoked(holder: previous.holder, onReleased: previous.onReleased))
            }
            return previous?.onRevoked
        }
        revoked?(pane)
    }

    /// Disarms `pane` if `holder` holds it, and then tells the holders waiting for the pane that
    /// its lock is free (`onReleased(pane)`, oldest first, on the calling thread, after the lock
    /// is released). They keep waiting until they claim the pane or disarm it, so those that do
    /// not win it back are told again at its next release. When `holder` does not hold the pane,
    /// it only stops waiting for it: a screen leaving a pane never drops another screen's grant.
    /// `reason` is a log token.
    public func disarmInput(pane: UInt64, holder: InputHolder, reason: String) {
        let released: [Revoked] = state.withLock { state in
            guard state.locks[pane]?.holder == holder else {
                state.forgetRevoked(holder, pane: pane)
                return []
            }
            state.locks[pane] = nil
            state.core?.disarmInput(pane: pane, reason: reason)
            return state.revoked[pane] ?? []
        }
        for waiting in released { waiting.onReleased(pane) }
    }

    /// `pane` closed (§7.7): its lock and the holders waiting for it are dropped, and the core
    /// drops its grant. Nobody is told: no screen can type into a closed pane.
    func paneGone(_ pane: UInt64) {
        state.withLock { state in
            state.revoked[pane] = nil
            guard state.locks.removeValue(forKey: pane) != nil else { return }
            state.core?.disarmInput(pane: pane, reason: Self.paneGoneReason)
        }
    }

    /// The log token of the disarm of a pane that closed.
    static let paneGoneReason = "pane-gone"

    /// Sends one input message under the armed grant; false unless `holder` holds `pane` and a
    /// session is live.
    public func send(_ item: InputItem, pane: UInt64, holder: InputHolder) -> Bool {
        state.withLock { state in
            guard state.locks[pane]?.holder == holder, let core = state.core else { return false }
            return core.send(item, pane: pane)
        }
    }

    /// Sends `items` in order under a one-shot grant (§6.6 key row, composer) for `holder`, armed
    /// or not; false when another holder holds `pane` (§7.7: its input never interleaves with the
    /// holder's) or no session is live.
    public func sendOnce(_ items: [InputItem], pane: UInt64, holder: InputHolder) -> Bool {
        state.withLock { state in
            guard state.locks[pane].map({ $0.holder == holder }) ?? true, let core = state.core else { return false }
            return core.sendOnce(items, pane: pane)
        }
    }

    /// Uploads `data` as `fileName` into `directory` on the host over its SSH connection (§10.5
    /// image paste). Fails with `notConnectedMessage` once the host owns no core.
    public func upload(_ data: Data, fileName: String, directory: String) async -> UploadOutcome {
        guard let core = state.withLock({ $0.core }) else { return .failed(message: Self.notConnectedMessage) }
        return await core.upload(data, fileName: fileName, directory: directory)
    }

    /// §4.9 browser login: starts the host's loopback forward of `ports`; nil once the host owns
    /// no core.
    public func forwardLoopback(
        ports: [UInt16], events: @escaping @Sendable (LoopbackForwardEvent) -> Void
    ) -> (any LoopbackForwardHandle)? {
        guard let core = state.withLock({ $0.core }) else { return nil }
        return core.forwardLoopback(ports: ports, events: events)
    }

    /// Runs the host's places program (§7.12) over its SSH connection. Fails with
    /// `notConnectedMessage` once the host owns no core.
    public func listPlaces(program: String) async -> PlacesOutcome {
        guard let core = state.withLock({ $0.core }) else { return .failed(message: Self.notConnectedMessage) }
        return await core.listPlaces(program: program)
    }

    /// Sends one §7.10 action and returns its id, or 0 when the host owns no core. The reply
    /// reaches `IWezStores.actions`.
    public func perform(_ action: PaneAction) -> UInt64 {
        state.withLock { $0.core?.perform(action) ?? 0 }
    }

    /// Disarms every pane (the scene went to the background, §6.6). Holders are not told, and none
    /// waits for a pane any more: each screen disarms its own panes when its scene leaves the
    /// foreground, and arms again when it returns.
    func disarmAll() {
        state.withLock { state in
            Self.disarmAll(&state, reason: "background")
        }
    }

    /// Disarms every pane and lets go of the core for good (`HostActor.shutdown()`).
    func detach() {
        state.withLock { state in
            Self.disarmAll(&state, reason: "shutdown")
            state.core = nil
        }
    }

    private static func disarmAll(_ state: inout State, reason: String) {
        state.revoked = [:]
        guard !state.locks.isEmpty else { return }
        state.core?.disarmAllInput(reason: reason)
        state.locks = [:]
    }
}
