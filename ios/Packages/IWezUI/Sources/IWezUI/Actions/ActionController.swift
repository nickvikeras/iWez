import Foundation
import IWezInput
import IWezModel
import Observation

/// The §7.10 actions of one scene, and the sheets and confirmations they need.
///
/// Every action is built by `ActionPlanner` and sent as one message per `PaneAction` through
/// `ActionsStore.perform(_:on:)` on the host's `HostCommands`; the mux's refusals reach the user
/// through `latestFailure` (`.actionFailureAlert()`). Actions on a host that is not live do nothing,
/// and views disable them with `isEnabled(host:)`; the one exception is the restore of a pane
/// resized to the phone, which waits for the host (`restorePaneSize(_:)`).
///
/// Destructive actions ask first (§7.10): `closePane(_:)` and `closeTab(_:)` only set
/// `pendingClose`; the message is sent by `confirm(_:)` with the request the user answered.
/// Resize to phone asks too (§10.6, U11): `requestResizeToPhone` only sets `pendingResize`. The one
/// resize sent without asking is the terminal screen's while Settings' "Resize to phone
/// automatically" is on (`resizeToPhoneAutomatically`).
/// Questions name their target by server ids, which hold only within one mux session (§7.1), so a
/// close, rename or resize answered after the host left the live session it was asked in sends
/// nothing and reports that nothing changed.
///
/// After a new tab, new workspace or split, the controller opens the spawned pane locally once it
/// appears in the model (at most `spawnTimeout` after the action was sent). Opening is navigation
/// only: it never sends `SetFocusedPane`, so the desktop does not follow (§7.7, §7.10 rule).
///
/// Opening a place and running a create command (§7.12) are spawns too; once the mux has replied,
/// the controller titles the place's new tab, or types the create command into the new pane.
///
/// Views reach the controller through the environment; `.actionSheets()` installs it together with
/// its sheets, the close confirmation and the failure alert.
@MainActor
@Observable
final class ActionController {
    /// A sheet an action needs filled in before it is sent. A rename carries the
    /// `HostsStore.liveSession(of:)` it was asked in.
    enum Sheet: Identifiable, Hashable {
        case newWorkspace(host: UUID)
        case renameTab(ShownTab, session: UInt64)
        case renameWorkspace(ShownWorkspace, session: UInt64)

        var id: String {
            switch self {
            case let .newWorkspace(host): "new-workspace/\(host.uuidString)"
            case let .renameTab(tab, _): "rename/\(tab.id)"
            case let .renameWorkspace(workspace, _): "rename/\(workspace.id)"
            }
        }
    }

    /// A close the user has not answered yet. Only the controller creates these, so a close is
    /// sent only for a request the user was shown.
    struct CloseRequest: Identifiable, Hashable {
        enum Target: Hashable {
            case pane(PaneRef)
            /// The tab's panes are read again when the user confirms, so a pane added meanwhile is
            /// closed too.
            case tab(host: UUID, tabID: UInt64)
        }

        let id: UUID
        let target: Target
        /// The host's `HostsStore.liveSession(of:)` when the user was asked.
        let session: UInt64
        /// The `KillPane` the failure alert names when the close is dropped (the first one asked).
        fileprivate let firstClose: PaneAction
        let title: String
        let message: String
        let confirmLabel: String

        fileprivate init(
            target: Target, session: UInt64, firstClose: PaneAction, title: String, message: String, confirmLabel: String
        ) {
            id = UUID()
            self.target = target
            self.session = session
            self.firstClose = firstClose
            self.title = title
            self.message = message
            self.confirmLabel = confirmLabel
        }

        var host: UUID {
            switch target {
            case let .pane(pane): pane.host
            case let .tab(host, _): host
            }
        }
    }

    /// A resize to phone the user has not answered yet (§10.6). Only the controller creates these,
    /// so a resize is sent only for a request the user was shown.
    struct ResizeRequest: Identifiable, Hashable {
        let id: UUID
        let pane: PaneRef
        /// The `.resizeToPhone` the question names.
        let action: PaneAction
        /// The host's `HostsStore.liveSession(of:)` when the user was asked.
        let session: UInt64
        let title: String
        let message: String

        fileprivate init(pane: PaneRef, action: PaneAction, session: UInt64, title: String, message: String) {
            id = UUID()
            self.pane = pane
            self.action = action
            self.session = session
            self.title = title
            self.message = message
        }
    }

    /// The pane menu's resize-to-phone item (§10.6).
    enum PhoneSizeItem: Hashable {
        /// "Resize to phone"; disabled, with its reason, when the pane is refused.
        case resize(refusal: ActionPlanner.PhoneSizeRefusal?)
        /// "Restore desktop size", for a pane this app resized; disabled while a reply is awaited.
        case restore(enabled: Bool)
    }

    /// How long a spawn's pane may take to reply and appear in the model before the controller
    /// stops waiting to open it.
    static let defaultSpawnTimeout: Duration = .seconds(5)
    /// How long a place's title or a create command's text waits for the spawn's reply (§7.12),
    /// past the open's deadline: a slow reply still gets its tab titled or its command typed.
    static let defaultFollowUpTimeout: Duration = .seconds(60)

    /// The sheet on display, if any.
    var sheet: Sheet?
    /// The close waiting for the user's answer, if any.
    private(set) var pendingClose: CloseRequest?
    /// The resize to phone waiting for the user's answer, if any.
    private(set) var pendingResize: ResizeRequest?

    let stores: IWezStores
    @ObservationIgnored private let hostActor: @MainActor (UUID) -> HostActor?
    @ObservationIgnored private let prefix: @MainActor (UUID) -> String?
    @ObservationIgnored private let open: @MainActor (PaneRef) -> Void
    @ObservationIgnored private let autoPhoneResizeSwitch: @MainActor () -> Bool
    @ObservationIgnored private let spawnTimeout: Duration
    @ObservationIgnored private let followUpTimeout: Duration
    @ObservationIgnored private var spawnFollowUp: Task<Void, Never>?
    /// The input holder a create command's text is typed under (§6.6 one-shot send).
    @ObservationIgnored private let inputHolder = InputHolder()

    /// - Parameters:
    ///   - hostActor: the host's current actor (`HostDirectory.actor(for:)`).
    ///   - prefix: the host record's workspace prefix (§6.3).
    ///   - open: shows a pane locally (`AppRouter.open(pane:)`).
    ///   - isAutoPhoneResizeOn: whether the terminal screen resizes its pane to the phone without
    ///     asking (`isAutoPhoneResizeOn`).
    init(
        stores: IWezStores,
        hostActor: @escaping @MainActor (UUID) -> HostActor?,
        prefix: @escaping @MainActor (UUID) -> String?,
        open: @escaping @MainActor (PaneRef) -> Void,
        isAutoPhoneResizeOn: @escaping @MainActor () -> Bool = { false },
        spawnTimeout: Duration = ActionController.defaultSpawnTimeout,
        followUpTimeout: Duration = ActionController.defaultFollowUpTimeout
    ) {
        self.stores = stores
        self.hostActor = hostActor
        self.prefix = prefix
        self.open = open
        autoPhoneResizeSwitch = isAutoPhoneResizeOn
        self.spawnTimeout = spawnTimeout
        self.followUpTimeout = followUpTimeout
    }

    /// Settings' "Resize to phone automatically" turns the automatic resize on, except in an
    /// agent-run exercise, whose steps ask for every resize themselves (§10.6).
    convenience init(directory: HostDirectory, router: AppRouter) {
        self.init(
            stores: directory.stores,
            hostActor: { [directory] in directory.actor(for: $0) },
            prefix: { [directory] in directory.records.record(id: $0)?.workspacePrefix },
            open: { [router] in router.open(pane: $0) },
            isAutoPhoneResizeOn: { [directory] in
                directory.settings.autoResizeToPhone && directory.launchOptions.exercise == nil
            }
        )
    }

    /// Actions reach the host only while it is live.
    func isEnabled(host: UUID) -> Bool {
        stores.hosts.isLive(host) && hostActor(host) != nil
    }

    /// The host record's workspace prefix, added to new workspace names (§7.10).
    func workspacePrefix(host: UUID) -> String? {
        prefix(host)
    }

    // MARK: New tab, new workspace, split, show on desktop

    /// The pane a new tab from the Board starts from: the workspace's most recently viewed pane.
    func recentPane(in workspace: ShownWorkspace) -> PaneRef? {
        Self.recentPane(in: workspace, recent: stores.recentPanes.panes)
    }

    /// The first of `recent` (newest first) that is one of the workspace's panes.
    static func recentPane(in workspace: ShownWorkspace, recent: [PaneRef]) -> PaneRef? {
        let panes = Set(workspace.panes.map(\.ref))
        return recent.first { panes.contains($0) }
    }

    /// New tab (§7.10) in the window of `pane`'s tab, in `pane`'s directory; without a pane of
    /// this workspace, in the workspace's first window.
    func newTab(in workspace: ShownWorkspace, from pane: PaneRef?) {
        guard let action = ActionPlanner.newTab(workspace: workspace, currentPane: pane) else { return }
        openWhenSpawned(send(action, host: workspace.host), host: workspace.host)
    }

    /// New tab next to `pane`, in its workspace (Cmd+T, a tab's menu).
    func newTab(from pane: PaneRef) {
        guard let location = stores.model.location(of: pane) else { return }
        newTab(in: location.workspace, from: pane)
    }

    func requestNewWorkspace(host: UUID) {
        guard isEnabled(host: host) else { return }
        sheet = .newWorkspace(host: host)
    }

    /// New workspace (§7.10) named with the host's prefix, in `directory` (an absolute path on the
    /// host; nil or empty leaves it to the mux). Returns whether the action was sent.
    @discardableResult
    func newWorkspace(host: UUID, name: String, directory: String?) -> Bool {
        guard let action = ActionPlanner.newWorkspace(
            name: name, prefix: prefix(host), cwd: directory, hostWorkspaces: stores.model.workspaces(host: host)
        ), let id = send(action, host: host) else { return false }
        openWhenSpawned(id, host: host)
        return true
    }

    func split(_ pane: PaneRef, _ direction: SplitDirection) {
        openWhenSpawned(send(ActionPlanner.split(pane: pane, direction: direction), host: pane.host), host: pane.host)
    }

    /// `SetFocusedPane` on its own short-lived session (§4.3): the desktop jumps to the pane.
    func showOnDesktop(_ pane: PaneRef) {
        send(ActionPlanner.showOnDesktop(pane), host: pane.host)
    }

    // MARK: Places (§7.12)

    /// Opens a place that has no tab: a new tab at its directory in its workspace (or a new
    /// window named after it, when the workspace has none). Once the mux replies, the new tab gets
    /// the place's tab as its title, so the desktop's tab bar names it; the pane opens once the
    /// model shows it.
    func openPlace(_ place: Place, host: UUID) {
        let action = spawnAction(workspace: place.workspace, cwd: place.cwd, host: host)
        let id = send(action, host: host)
        openWhenSpawned(id, host: host)
        afterSpawn(id, action: action, host: host, noReply: ActionText.placeNoReply) { [weak self] reply in
            guard let tabID = reply.tabID else { return }
            self?.send(.renameTab(tabID: tabID, title: place.tab), host: host)
        }
    }

    /// Runs a create command with `values` for its placeholders (§7.11 template rules; a missing
    /// value is empty): a new tab at its directory as `openPlace` makes one, but untitled; once
    /// the mux replies, the rendered text is typed into the new pane as a paste followed by Enter;
    /// the pane opens once the model shows it.
    func create(_ creator: PlaceCreator, values: [String: String], host: UUID) {
        let text = SavedCommandTemplate(creator.command).render(values: values)
        let action = spawnAction(workspace: creator.workspace, cwd: creator.cwd, host: host)
        let id = send(action, host: host)
        openWhenSpawned(id, host: host)
        afterSpawn(id, action: action, host: host, noReply: ActionText.createNoReply) { [weak self] reply in
            guard let self, let pane = reply.paneID else { return }
            let items: [InputItem] = text.isEmpty ? [.key(.enter, [])] : [.paste(text), .key(.enter, [])]
            guard let actor = hostActor(host), actor.commands.sendOnce(items, pane: pane, holder: inputHolder) else {
                stores.actions.report(action, host: host, message: ActionText.createNotTyped)
                return
            }
        }
    }

    /// Runs `then` with the mux's successful reply to spawn `id`, however long after the open's
    /// deadline it comes (at most `followUpTimeout`). No reply by then is reported as
    /// `noReply`; a refusal is reported by `ActionsStore` already.
    private func afterSpawn(
        _ id: UInt64?, action: PaneAction, host: UUID, noReply: String, then: @escaping @MainActor (ActionResult) -> Void
    ) {
        guard let id else { return }
        Task { [weak self, followUpTimeout] in
            let reply = await self?.stores.actions.awaitResult(host: host, id: id, timeout: followUpTimeout)
            guard let self else { return }
            guard let reply else {
                stores.actions.report(action, host: host, message: noReply)
                return
            }
            if reply.ok { then(reply) }
        }
    }

    /// `ActionPlanner.spawn` into the place workspace `workspace` (without the host's prefix),
    /// from that workspace's most recently visited pane (§7.12).
    private func spawnAction(workspace: String, cwd: String, host: UUID) -> PaneAction {
        let raw = (prefix(host) ?? "") + workspace
        let workspaces = stores.model.workspaces(host: host)
        let current = workspaces.first { $0.rawName == raw }
            .flatMap { Self.recentPane(in: $0, recent: stores.visits.panesByRecency) }
        return ActionPlanner.spawn(inWorkspace: raw, cwd: cwd, currentPane: current, hostWorkspaces: workspaces)
    }

    // MARK: Resize to phone (asks first, or automatic, §10.6)

    /// Restore for a pane this app resized, else Resize (refused unless the pane is its tab's
    /// active pane and no pane of the tab is zoomed). Nil when the pane is not in the model.
    func phoneSizeItem(for pane: PaneRef) -> PhoneSizeItem? {
        if let record = stores.phoneSizes.record(for: pane) { return .restore(enabled: record.offersRestore) }
        guard let location = stores.model.location(of: pane) else { return nil }
        return .resize(refusal: ActionPlanner.phoneSizeRefusal(pane: pane, in: location.tab))
    }

    /// Asks before resizing `pane` to `fit` (the cells the terminal view shows at 1:1, clamped by
    /// `ActionPlanner.phoneSize`); nothing is sent until `confirm(_:)`.
    func requestResizeToPhone(_ pane: PaneRef, fitting fit: TerminalSize) {
        guard isEnabled(host: pane.host), let session = stores.hosts.liveSession(of: pane.host),
              stores.phoneSizes.record(for: pane) == nil, let location = stores.model.location(of: pane),
              let action = ActionPlanner.resizeToPhone(pane, in: location.tab, fitting: fit),
              case let .resizeToPhone(_, _, cols, rows) = action
        else { return }
        pendingResize = ResizeRequest(
            pane: pane, action: action, session: session, title: ActionText.resizeToPhoneTitle,
            message: ActionText.resizeToPhoneMessage(
                phone: TerminalSize(cols: cols, rows: rows),
                desktop: TerminalSize(cols: location.pane.cols, rows: location.pane.rows)))
    }

    /// The user confirmed `request`: sends its `.resizeToPhone` and starts the pane's
    /// `PhoneSizeStore` record. When the host is no longer in the live session the request was
    /// asked in, nothing is sent and the failure alert says so.
    func confirm(_ request: ResizeRequest) {
        if pendingResize?.id == request.id { pendingResize = nil }
        guard answerIsCurrent(
            session: request.session, host: request.pane.host, action: request.action, outcome: "Nothing was resized."
        ), let tab = stores.model.location(of: request.pane)?.tab, let actor = hostActor(request.pane.host)
        else { return }
        stores.phoneSizes.resize(request.pane, in: tab, action: request.action, on: actor.commands, actions: stores.actions)
    }

    func cancelResize() {
        pendingResize = nil
    }

    /// Whether the terminal screen resizes its pane to the phone without asking (§10.6, U11):
    /// Settings' "Resize to phone automatically" (`AutoPhoneResize` decides when).
    var isAutoPhoneResizeOn: Bool {
        autoPhoneResizeSwitch()
    }

    /// The terminal screen's resize to phone without asking, while `isAutoPhoneResizeOn`:
    /// sends `pane`'s `.resizeToPhone` to `fit` (the cells it gets alone at 1:1) and starts its
    /// `PhoneSizeStore` record, as a confirmed resize does. Only for a pane on a live host that has
    /// no record, is offered the resize (`ActionPlanner.phoneSizeRefusal`) and has more columns than
    /// `fit`: a pane that already fits the device's width keeps its size. A pane left as it is gets
    /// no alert; a resize the mux refuses is reported as a confirmed one is. Returns whether the
    /// resize was sent.
    @discardableResult
    func resizeToPhoneAutomatically(_ pane: PaneRef, fitting fit: TerminalSize) -> Bool {
        guard isAutoPhoneResizeOn, isEnabled(host: pane.host), stores.phoneSizes.record(for: pane) == nil,
              let location = stores.model.location(of: pane), location.pane.cols > fit.cols,
              let action = ActionPlanner.resizeToPhone(pane, in: location.tab, fitting: fit),
              let actor = hostActor(pane.host)
        else { return false }
        return stores.phoneSizes.resize(pane, in: location.tab, action: action, on: actor.commands, actions: stores.actions) != nil
    }

    /// Restores the desktop size of `pane` if this app resized it (the chip, the pane menu, and
    /// leaving the pane): one `.restorePaneSize`. Nothing is sent for another pane. While the host
    /// is not live the restore waits for it (`PhoneSizeStore.restoreWhenLive`), and the chip says so.
    func restorePaneSize(_ pane: PaneRef) {
        if isEnabled(host: pane.host), let actor = hostActor(pane.host) {
            stores.phoneSizes.restore(pane, on: actor.commands, actions: stores.actions)
        } else {
            stores.phoneSizes.restoreWhenLive(pane, commands: { [hostActor] in hostActor($0)?.commands })
        }
    }

    /// The Terminal screen stopped showing `previous`: it paged or jumped to `now`, or went away
    /// (nil, back to the Board). A pane this app resized to the phone gets its desktop size back
    /// (§10.6); nothing is sent while `previous` is still the pane shown, or for a pane with no
    /// record.
    func leftPane(_ previous: PaneRef, now: PaneRef?) {
        guard previous != now else { return }
        restorePaneSize(previous)
    }

    // MARK: Close (asks first)

    /// Asks before closing the pane; nothing is sent until `confirm(_:)`.
    func closePane(_ pane: PaneRef) {
        guard isEnabled(host: pane.host), let session = stores.hosts.liveSession(of: pane.host) else { return }
        let title = stores.model.location(of: pane)?.pane.title ?? ""
        pendingClose = CloseRequest(
            target: .pane(pane), session: session, firstClose: ActionPlanner.closePane(pane),
            title: ActionText.closePaneTitle(paneTitle: title), message: ActionText.closePaneMessage,
            confirmLabel: "Close pane"
        )
    }

    /// Asks before closing every pane of the tab; nothing is sent until `confirm(_:)`.
    func closeTab(_ tab: ShownTab) {
        guard isEnabled(host: tab.host), let session = stores.hosts.liveSession(of: tab.host),
              let firstClose = ActionPlanner.closeTab(tab).first
        else { return }
        pendingClose = CloseRequest(
            target: .tab(host: tab.host, tabID: tab.tabID), session: session, firstClose: firstClose,
            title: ActionText.closeTabTitle(tabName: tab.name),
            message: ActionText.closeTabMessage(paneCount: tab.panes.count), confirmLabel: "Close tab"
        )
    }

    /// The user confirmed `request`: sends one `KillPane` for the pane, or one per pane the tab
    /// has now (none when the tab is gone). When the host is no longer in the live session the
    /// request was asked in, nothing is sent and the failure alert says so.
    func confirm(_ request: CloseRequest) {
        if pendingClose?.id == request.id { pendingClose = nil }
        guard answerIsCurrent(
            session: request.session, host: request.host, action: request.firstClose, outcome: "Nothing was closed."
        ) else { return }
        switch request.target {
        case let .pane(pane):
            send(ActionPlanner.closePane(pane), host: pane.host)
        case let .tab(host, tabID):
            guard let tab = stores.model.workspaces(host: host).lazy.flatMap(\.tabs).first(where: { $0.tabID == tabID })
            else { return }
            for action in ActionPlanner.closeTab(tab) { send(action, host: host) }
        }
    }

    func cancelClose() {
        pendingClose = nil
    }

    // MARK: Rename

    func requestRename(_ tab: ShownTab) {
        guard isEnabled(host: tab.host), let session = stores.hosts.liveSession(of: tab.host) else { return }
        sheet = .renameTab(tab, session: session)
    }

    func requestRename(_ workspace: ShownWorkspace) {
        guard isEnabled(host: workspace.host), let session = stores.hosts.liveSession(of: workspace.host) else { return }
        sheet = .renameWorkspace(workspace, session: session)
    }

    /// Sets the tab's title; an empty title clears it (§7.1 then names the tab after its
    /// directory). Nothing is sent when the title does not change. `session` is the live session
    /// the rename sheet was opened in (nil: the current one); a rename answered in another sends
    /// nothing and the failure alert says so.
    func renameTab(_ tab: ShownTab, to title: String, askedIn session: UInt64? = nil) {
        guard let action = ActionPlanner.renameTab(tab, title: title) else { return }
        if let session, !answerIsCurrent(session: session, host: tab.host, action: action, outcome: "Nothing was renamed.") {
            return
        }
        send(action, host: tab.host)
    }

    /// Renames the workspace to the shown name `name`; a prefixed workspace keeps the host's
    /// prefix. Nothing is sent for an empty or unchanged name. `session` is as for `renameTab`.
    func renameWorkspace(_ workspace: ShownWorkspace, to name: String, askedIn session: UInt64? = nil) {
        guard let action = ActionPlanner.renameWorkspace(workspace, to: name, prefix: prefix(workspace.host)) else { return }
        if let session,
           !answerIsCurrent(session: session, host: workspace.host, action: action, outcome: "Nothing was renamed.") {
            return
        }
        send(action, host: workspace.host)
    }

    /// Waits until the follow-up of the latest spawn has opened its pane or given up (tests).
    func waitForSpawnFollowUp() async {
        await spawnFollowUp?.value
    }

    // MARK: Private

    /// Whether the user's answer to a question asked in live session `session` of `host` may be
    /// sent. When the host is not live, or is live in a later session (the mux may have restarted
    /// and given the ids to other panes and tabs), reports `action` as not sent and returns false.
    private func answerIsCurrent(session: UInt64, host: UUID, action: PaneAction, outcome: String) -> Bool {
        let current = stores.hosts.liveSession(of: host)
        guard current != session else { return true }
        stores.actions.report(
            action, host: host, message: ActionText.answerNotSent(hostIsLive: current != nil, outcome: outcome)
        )
        return false
    }

    @discardableResult
    private func send(_ action: PaneAction, host: UUID) -> UInt64? {
        guard stores.hosts.isLive(host), let actor = hostActor(host) else { return nil }
        return stores.actions.perform(action, on: actor.commands)
    }

    /// Opens the pane action `id` spawned once it is in the model. A later spawn replaces the
    /// wait: only the newest spawn is opened.
    private func openWhenSpawned(_ id: UInt64?, host: UUID) {
        guard let id else { return }
        spawnFollowUp?.cancel()
        let deadline = ContinuousClock.now + spawnTimeout
        spawnFollowUp = Task { [weak self] in
            guard let pane = await self?.paneSpawned(by: id, host: host, deadline: deadline), !Task.isCancelled
            else { return }
            self?.open(pane)
        }
    }

    /// The pane action `id` spawned, once the model shows it; nil when the action failed, or when
    /// the reply or the pane did not come before `deadline`.
    private func paneSpawned(by id: UInt64, host: UUID, deadline: ContinuousClock.Instant) async -> PaneRef? {
        let reply = await stores.actions.awaitResult(
            host: host, id: id, timeout: ContinuousClock.now.duration(to: deadline)
        )
        guard reply != nil, let pane = stores.actions.spawnedPane(host: host, id: id) else { return nil }
        let ref = PaneRef(host: host, pane: pane)
        while stores.model.location(of: ref) == nil {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return ref
    }
}
