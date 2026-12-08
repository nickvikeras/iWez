import Foundation
import Observation

/// The panes this app resized to the phone (§10.6), one record per pane, in memory only: never
/// written to settings or the snapshot cache.
///
/// A record starts when a `resizeToPhone` is sent (one the user confirmed, or one the terminal
/// screen sent without asking, §10.6) and follows the pane:
/// - `resizing` until its reply. Success makes it `phoneSized`. A failure that left the pane
///   unzoomed (`saysPaneIsNotZoomed`: refused before the zoom went out, or the held resize dropped
///   because the zoom was undone first) drops it; any other failure (the resize failed, or the
///   session ended, after the zoom) makes it `zoomedOnly`, so the restore is still offered until a
///   model shows the pane unzoomed. `ActionsStore` reports failures itself.
/// - `phoneSized`, `desktopResized` and `zoomedOnly` follow the host's models (§12.3, handled
///   conservatively): a model that shows the pane not zoomed (the desktop unzoomed it) drops the
///   record and nothing more is shown; a model that shows it zoomed at another size than the phone
///   size makes it `desktopResized` (the desktop set its size again), and back at the phone size
///   `phoneSized`.
/// - `restoring` from `restore` until its reply. After a successful reply, the first model counted
///   since the restore was sent that shows the pane unzoomed settles it (a model that still shows
///   it zoomed, from another change or one that raced the reply, is not an answer): the pane back
///   at its size from before drops the record; another size, or no such model within
///   `restoreCheckTimeout`, is reported through `ActionsStore` and drops the record. A failed
///   restore goes back to the state it left.
/// - A restore asked for while the host is not live (`restoreWhenLive`) waits: the first model
///   counted since, applied while the host is live, that shows the pane zoomed sends it.
///
/// A pane missing from a model, or reported gone, drops its record. Only models counted after a
/// record's last change (for a restore, after its send) are compared with it, so a model the mux
/// sent before a reply never decides that reply's outcome. `IWezStores.apply` feeds the store in
/// stream order.
@MainActor
@Observable
public final class PhoneSizeStore {
    public struct Record: Sendable, Hashable {
        public enum State: Sendable, Hashable {
            /// `resizeToPhone` sent; its reply has not come.
            case resizing
            /// Zoomed at `phoneSize`.
            case phoneSized
            /// Zoomed at another size: the desktop set the size after the resize.
            case desktopResized(TerminalSize)
            /// Zoomed, but the resize after the zoom failed or its reply never came.
            case zoomedOnly
            /// `restorePaneSize` sent; its reply, or the model that confirms it, has not come.
            case restoring
        }

        /// The pane's tab, for the restore's `SetPaneZoomed`.
        public var tabID: UInt64
        /// The pane's size before the resize.
        public var sizeBefore: TerminalSize
        /// The size the resize sent.
        public var phoneSize: TerminalSize
        public var state: State

        /// The restore was asked for while the host was not live, and waits for it
        /// (`restoreWhenLive`).
        public var restoreWaitsForHost = false

        /// Whether "Restore desktop size" is offered: not while a reply is awaited, or while a
        /// restore waits for the host.
        public var offersRestore: Bool {
            guard !restoreWaitsForHost else { return false }
            switch state {
            case .resizing, .restoring: return false
            case .phoneSized, .desktopResized, .zoomedOnly: return true
            }
        }
    }

    /// The action a record waits for, and what to do next.
    private struct Tracking {
        var actionID: UInt64?
        var action: PaneAction?
        /// The host's `HostCommands`, for a restore sent when a resize's reply comes.
        var commands: HostCommands
        /// Models counted up to this one are older than the record's last change.
        var observedAfter: UInt64
        /// The user left the pane (or the app went to the background) while the resize was in
        /// flight: restore as soon as its reply comes.
        var restoreAfterResize = false
        /// For a restore that waits for the host (`Record.restoreWaitsForHost`): the host's
        /// current `HostCommands` when it is sent.
        var commandsWhenLive: (@MainActor (UUID) -> HostCommands?)?
        /// The state a failed restore goes back to.
        var stateBeforeRestore: Record.State?
        /// Set once the restore's reply succeeded: the next model is compared with `sizeBefore`.
        var awaitsRestoreModel = false
        /// Ends a wait (for a reply or the restore's model) that took too long.
        var timer: Task<Void, Never>?
    }

    /// How long after a restore's successful reply the next model may take before the restore is
    /// reported as not confirmed.
    @ObservationIgnored public var restoreCheckTimeout: Duration = .seconds(5)
    /// How long a reply may take before the record stops waiting for it.
    @ObservationIgnored public var replyTimeout: Duration = .seconds(30)

    public private(set) var records: [PaneRef: Record] = [:]
    /// How many times `restoreAll` ran: once each time the app went to the background.
    public private(set) var restoreAllCount: UInt64 = 0
    @ObservationIgnored private var tracking: [PaneRef: Tracking] = [:]
    /// Models applied per host, counted by `noteModel(host:)`.
    @ObservationIgnored private var modelCounts: [UUID: UInt64] = [:]

    public init() {}

    public func record(for pane: PaneRef) -> Record? {
        records[pane]
    }

    /// Sends `action` (a `.resizeToPhone` for `pane`, built by `ActionPlanner.resizeToPhone`) and
    /// starts the pane's record, with `tab`'s geometry of the pane as the size before. Returns the
    /// action id; nil, sending nothing, when the pane already has a record, is not in `tab`, or
    /// `action` is not its resize.
    @discardableResult
    public func resize(
        _ pane: PaneRef, in tab: ShownTab, action: PaneAction, on commands: HostCommands, actions: ActionsStore
    ) -> UInt64? {
        guard records[pane] == nil, case let .resizeToPhone(tabID, actionPane, cols, rows) = action,
              actionPane == pane.pane, tabID == tab.tabID,
              let shown = tab.panes.first(where: { $0.ref == pane })
        else { return nil }
        guard let id = actions.perform(action, on: commands) else { return nil }
        records[pane] = Record(
            tabID: tabID, sizeBefore: TerminalSize(cols: shown.cols, rows: shown.rows),
            phoneSize: TerminalSize(cols: cols, rows: rows), state: .resizing)
        tracking[pane] = Tracking(actionID: id, action: action, commands: commands, observedAfter: modelCount(pane.host))
        startReplyTimer(pane, id: id, actions: actions)
        return id
    }

    /// Restores `pane`'s desktop size if this app resized it: sends one `restorePaneSize`. While
    /// the resize's reply is awaited, the restore is sent when it comes. Does nothing for a pane
    /// with no record or one already restoring. Returns whether a restore was sent or scheduled.
    @discardableResult
    public func restore(_ pane: PaneRef, on commands: HostCommands, actions: ActionsStore) -> Bool {
        guard var record = records[pane], var track = tracking[pane] else { return false }
        switch record.state {
        case .restoring:
            return false
        case .resizing:
            track.restoreAfterResize = true
            tracking[pane] = track
            records[pane]?.restoreWaitsForHost = false
            return true
        case .phoneSized, .desktopResized, .zoomedOnly:
            break
        }
        let action = ActionPlanner.restorePaneSize(pane, tabID: record.tabID)
        guard let id = actions.perform(action, on: commands) else { return false }
        track.timer?.cancel()
        track.stateBeforeRestore = record.state
        track.actionID = id
        track.action = action
        track.commands = commands
        track.awaitsRestoreModel = false
        track.observedAfter = modelCount(pane.host)
        record.state = .restoring
        record.restoreWaitsForHost = false
        records[pane] = record
        tracking[pane] = track
        startReplyTimer(pane, id: id, actions: actions)
        return true
    }

    /// `restore` for a host that is not live: the restore waits for it, and the chip says so
    /// (`Record.restoreWaitsForHost`). The first model counted after this call and applied while
    /// the host is live sends it through `commands(host)` if it shows the pane zoomed; a model
    /// that shows the pane unzoomed, or without it, drops the record as usual. Returns whether
    /// the restore waits: false for a pane with no record or one already restoring.
    @discardableResult
    public func restoreWhenLive(_ pane: PaneRef, commands: @escaping @MainActor (UUID) -> HostCommands?) -> Bool {
        guard let record = records[pane], record.state != .restoring else { return false }
        wait(pane, commands: commands)
        return true
    }

    /// `restore` for every pane with a record, for the app going to the background: at once on a
    /// host `isLive` says is live, through `commands(host)`; otherwise `restoreWhenLive`. Counts
    /// itself in `restoreAllCount`.
    public func restoreAll(
        isLive: (UUID) -> Bool, commands: @escaping @MainActor (UUID) -> HostCommands?, actions: ActionsStore
    ) {
        restoreAllCount += 1
        for pane in records.keys.sorted(by: { ($0.host.uuidString, $0.pane) < ($1.host.uuidString, $1.pane) }) {
            if isLive(pane.host), let hostCommands = commands(pane.host) {
                restore(pane, on: hostCommands, actions: actions)
            } else {
                restoreWhenLive(pane, commands: commands)
            }
        }
    }

    // MARK: Store feed (IWezStores.apply, in stream order)

    /// A model of `host` was applied.
    func noteModel(host: UUID) {
        modelCounts[host, default: 0] += 1
    }

    /// A pane left the host (`paneGone`): its record goes, and nothing is sent for it.
    func paneGone(_ pane: PaneRef) {
        drop(pane)
    }

    /// The reply to an action of `host`; only the one a record waits for counts. `model` is the
    /// shown model with the batch's earlier models applied.
    func apply(_ result: ActionResult, host: UUID, hostIsLive: Bool, model: ModelStore, actions: ActionsStore) {
        guard let pane = tracking.first(where: { $0.key.host == host && $0.value.actionID == result.id })?.key,
              var track = tracking[pane], var record = records[pane],
              let expected = track.action,
              actions.records.first(where: { $0.id == ActionsStore.Key(host: host, actionID: result.id) })?.action == expected
        else { return }
        track.timer?.cancel()
        track.timer = nil
        track.actionID = nil
        track.action = nil
        switch record.state {
        case .resizing:
            if result.ok {
                record.state = .phoneSized
            } else if !Self.saysPaneIsNotZoomed(result.message) {
                record.state = .zoomedOnly
            } else {
                drop(pane)
                return
            }
            track.observedAfter = modelCount(host)
            records[pane] = record
            tracking[pane] = track
            if track.restoreAfterResize, !record.restoreWaitsForHost {
                if hostIsLive {
                    restore(pane, on: track.commands, actions: actions)
                } else {
                    wait(pane, commands: { [commands = track.commands] _ in commands })
                }
            }
        case .restoring:
            if result.ok {
                // `observedAfter` stays at the send: the unzoom's resync may already be applied.
                track.awaitsRestoreModel = true
                tracking[pane] = track
                if !settleRestore(pane, model: model, actions: actions) { startRestoreCheckTimer(pane, actions: actions) }
            } else {
                record.state = track.stateBeforeRestore ?? .zoomedOnly
                track.stateBeforeRestore = nil
                track.observedAfter = modelCount(host)
                records[pane] = record
                tracking[pane] = track
                if Self.failedForTheConnection(result.message) {
                    wait(pane, commands: track.commandsWhenLive ?? { [commands = track.commands] _ in commands })
                }
            }
        case .phoneSized, .desktopResized, .zoomedOnly:
            tracking[pane] = track
        }
    }

    /// The shown model of `host` changed (after `noteModel`, once the batch is applied).
    func modelChanged(host: UUID, model: ModelStore, actions: ActionsStore) {
        let count = modelCount(host)
        for (pane, record) in records where pane.host == host {
            guard let track = tracking[pane], count > track.observedAfter else { continue }
            guard let shown = model.location(of: pane)?.pane else {
                drop(pane)
                continue
            }
            let size = TerminalSize(cols: shown.cols, rows: shown.rows)
            switch record.state {
            case .resizing:
                break
            case .restoring:
                guard track.awaitsRestoreModel else { break }
                settleRestore(pane, model: model, actions: actions)
            case .phoneSized, .desktopResized:
                if !shown.isZoomed {
                    drop(pane)
                } else {
                    records[pane]?.state = size == record.phoneSize ? .phoneSized : .desktopResized(size)
                }
            case .zoomedOnly:
                if !shown.isZoomed { drop(pane) }
            }
        }
    }

    /// Sends the restores of `host` that wait for it (`restoreWhenLive`), after the batch is
    /// applied (and after `modelChanged`, which drops the records of panes a model shows
    /// unzoomed): once the host is live and a model counted since the wait began shows the pane
    /// zoomed. A pane still resizing waits for its reply first.
    func sendWaitingRestores(host: UUID, isLive: Bool, model: ModelStore, actions: ActionsStore) {
        guard isLive else { return }
        let count = modelCount(host)
        for (pane, record) in records where pane.host == host && record.restoreWaitsForHost {
            guard record.state != .resizing, let track = tracking[pane], count > track.observedAfter,
                  model.location(of: pane)?.pane.isZoomed == true,
                  let commands = track.commandsWhenLive?(host)
            else { continue }
            restore(pane, on: commands, actions: actions)
        }
    }

    /// Drops the records of hosts that no longer exist.
    func removeHosts(notIn keep: Set<UUID>) {
        for pane in records.keys where !keep.contains(pane.host) { drop(pane) }
        modelCounts = modelCounts.filter { keep.contains($0.key) }
    }

    // MARK: Texts

    /// Whether a failed resize to phone left the pane unzoomed: the core refused it before its zoom
    /// went out (its checks of the pane against its latest `ListPanes`, or an action it could not
    /// queue), or dropped the held `Resize` because the zoom was undone first (a restore, or the
    /// desktop unzoomed the tab). Any other failure (the zoom or the resize failed at the mux, or
    /// the session ended) may leave the pane zoomed.
    static func saysPaneIsNotZoomed(_ message: String?) -> Bool {
        guard let message else { return false }
        return notZoomedFailures.contains { message.wholeMatch(of: $0) != nil }
    }

    private static let notZoomedFailures = [
        /resize to phone needs a non-zero size, not \d+x\d+/,
        /pane \d+ is not listed by the mux/,
        /pane \d+ is in tab \d+, not tab \d+/,
        /pane \d+ is not the active pane of tab \d+/,
        /tab \d+ already has a zoomed pane/,
        /not connected/,
        /too many actions waiting for the mux/,
        /restored before the resize went out; pane \d+ was not resized/,
        /pane \d+ is no longer the zoomed pane of tab \d+; it was not resized/,
    ]

    /// Whether a failed restore never got the mux's answer: the host was not connected, or the
    /// session ended first. Such a restore waits for the host.
    static func failedForTheConnection(_ message: String?) -> Bool {
        message == "not connected" || message?.hasPrefix("session ended") == true
    }

    static func notRestoredMessage(now: TerminalSize, before: TerminalSize) -> String {
        "The desktop size was not restored exactly: now \(now.cols)×\(now.rows), was \(before.cols)×\(before.rows)."
    }

    static func notConfirmedMessage(before: TerminalSize) -> String {
        "The desktop size could not be confirmed: no update came from the host. It was \(before.cols)×\(before.rows)."
    }

    // MARK: Private

    private func modelCount(_ host: UUID) -> UInt64 {
        modelCounts[host] ?? 0
    }

    private func drop(_ pane: PaneRef) {
        tracking.removeValue(forKey: pane)?.timer?.cancel()
        records[pane] = nil
    }

    /// Marks `pane`'s restore as waiting for its host (`sendWaitingRestores` sends it).
    private func wait(_ pane: PaneRef, commands: @escaping @MainActor (UUID) -> HostCommands?) {
        guard records[pane] != nil, var track = tracking[pane] else { return }
        track.commandsWhenLive = commands
        track.observedAfter = max(track.observedAfter, modelCount(pane.host))
        tracking[pane] = track
        records[pane]?.restoreWaitsForHost = true
    }

    /// Settles a restore whose reply succeeded, once a model counted since the restore was sent
    /// shows the pane unzoomed: the size before drops the record quietly, another size is reported.
    /// A pane missing from such a model drops the record. Returns whether it settled; while the
    /// pane still shows zoomed (an unrelated model, or one that raced the reply), it waits.
    @discardableResult
    private func settleRestore(_ pane: PaneRef, model: ModelStore, actions: ActionsStore) -> Bool {
        guard let record = records[pane], let track = tracking[pane], modelCount(pane.host) > track.observedAfter
        else { return false }
        guard let shown = model.location(of: pane)?.pane else {
            drop(pane)
            return true
        }
        guard !shown.isZoomed else { return false }
        let size = TerminalSize(cols: shown.cols, rows: shown.rows)
        if size != record.sizeBefore {
            actions.report(
                ActionPlanner.restorePaneSize(pane, tabID: record.tabID), host: pane.host,
                message: Self.notRestoredMessage(now: size, before: record.sizeBefore))
        }
        drop(pane)
        return true
    }

    /// A reply that never comes: a resize is taken as zoomed only (the restore is offered, does
    /// nothing if the pane is not zoomed, and goes out at once when one was asked for meanwhile); a
    /// restore is reported as not confirmed.
    private func startReplyTimer(_ pane: PaneRef, id: UInt64, actions: ActionsStore) {
        let timeout = replyTimeout
        tracking[pane]?.timer = Task { [weak self, weak actions] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let actions else { return }
            self?.replyTimedOut(pane, id: id, actions: actions)
        }
    }

    private func replyTimedOut(_ pane: PaneRef, id: UInt64, actions: ActionsStore) {
        guard var track = tracking[pane], track.actionID == id, let record = records[pane] else { return }
        track.actionID = nil
        track.action = nil
        track.timer = nil
        switch record.state {
        case .resizing:
            records[pane]?.state = .zoomedOnly
            tracking[pane] = track
            if track.restoreAfterResize, !record.restoreWaitsForHost {
                restore(pane, on: track.commands, actions: actions)
            }
        case .restoring:
            actions.report(
                ActionPlanner.restorePaneSize(pane, tabID: record.tabID), host: pane.host,
                message: Self.notConfirmedMessage(before: record.sizeBefore))
            drop(pane)
        case .phoneSized, .desktopResized, .zoomedOnly:
            tracking[pane] = track
        }
    }

    private func startRestoreCheckTimer(_ pane: PaneRef, actions: ActionsStore) {
        let timeout = restoreCheckTimeout
        tracking[pane]?.timer = Task { [weak self, weak actions] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, let actions else { return }
            guard let record = self.records[pane], self.tracking[pane]?.awaitsRestoreModel == true else { return }
            actions.report(
                ActionPlanner.restorePaneSize(pane, tabID: record.tabID), host: pane.host,
                message: Self.notConfirmedMessage(before: record.sizeBefore))
            self.drop(pane)
        }
    }
}
