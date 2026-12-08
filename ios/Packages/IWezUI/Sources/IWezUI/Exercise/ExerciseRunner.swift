import Foundation
import IWezInput
import IWezModel
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The scripted exercises of the agent runs (`-iwez.exercise m1|m2|m3`, DESIGN §10.4, §10.5,
/// §10.6): once the launch pane (`-iwez.openPane`) is on screen and its host live, it drives the app
/// through the same calls the views make for the user (§6.6 arming included). `m1` types, pastes,
/// uses the key row, the composer, hardware keys and the copy sheet, then takes every §7.10 action;
/// `m2` checks the Metal renderer, native selection and its edit menu, the Reader, a saved command,
/// the accessory bar's swipe-up and D-pad, dictation's marked text, Cmd+Opt+←/→ paging, wheel
/// notches, image paste, the workspace overview, iPad splits, the per-pane input lock across two
/// windows and the two Settings-gated content gestures (`M2ExerciseStep`); `m3` resizes the launch
/// pane to the phone and restores it by leaving the pane and through the header chip
/// (`M3ExerciseStep`). Each step logs `exercise step=<step> ok=yes|no …`
/// with ids, never the text it sends. The UI states the session scripts screenshot are held by a
/// handshake: the runner logs `exercise pause state=<state> ms=<timeout>`, waits until the script
/// acknowledges its screenshot by creating `Documents/exercise-ack-<state>` or the timeout passes,
/// and logs `exercise pause-ack state=<state> waited_ms=<n> acked=yes|no`. It writes the run's
/// expected non-read PDUs (`scripts/pdu-trace-check.sh --expect`) to `Documents/traces/`: m1 and m3
/// before their first step, m2 after its last (its D-pad drag's arrow count is measured, and what
/// its two windows pasted).
///
/// It sends nothing unless agent-run options are allowed and the host's socket is a throwaway
/// mux's (`LaunchOptions.throwawayDirectory(_:)`: typing and actions go only to throwaway muxes,
/// never to a user's real mux, §4.3), checked before every step and again right before every
/// send. A host that drops or reconnects during the run ends it (`exercise reconnected`): a new
/// session would send a second `SetClientId`. The run holds a background task until `exercise
/// done`, so an app sent to the background mid-run (a window change the system made) is not
/// suspended in one of the run's bounded waits: the background close (§4.6) then ends the run at
/// the next step's gate.
@MainActor
final class ExerciseRunner {
    struct Timing: Sendable {
        /// The longest wait of each `exercise pause` for the session script's acknowledgement of
        /// its screenshot; the context's `pauseTimeout` (`-iwez.exercisePauseMs`) replaces it.
        var pause: Duration = .seconds(3)
        /// Lets sent input reach the wire before a disarm (a disarm drops unsent input) and a sheet
        /// finish closing before the next one opens.
        var settle: Duration = .seconds(1)
        /// How long a UI state (armed, docked, key row shown, a sheet) may take to appear.
        var stateTimeout: Duration = .seconds(5)
        /// How long an action's reply may take.
        var actionTimeout: Duration = .seconds(10)
        /// How long the launch pane may take to be on screen with its host live.
        var launchTimeout: Duration = .seconds(120)

        static let standard = Timing()
    }

    /// Why a run ends before its last step.
    enum Stop: Error {
        case refused(reason: String)
        case reconnected
        case failed(reason: String)
    }

    struct StepResult {
        var ok: Bool
        var details: String
    }

    /// The exercises by their launch-option names.
    private enum Exercise {
        case m1, m2, m3

        init?(name: String) {
            switch name {
            case M1ExercisePlan.name: self = .m1
            case M2ExercisePlan.name: self = .m2
            case M3ExercisePlan.name: self = .m3
            default: return nil
            }
        }
    }

    /// The terminal screens on display; the root puts this in the environment for them.
    let screens = ExerciseScreens()
    /// The scene's action controller, attached by the root below its `.actionSheets()`.
    weak var actions: ActionController?

    private let name: String
    private let launchPane: UInt64?
    /// The fixture panes of `-iwez.exercisePanes`, by role.
    let exercisePanes: [String: UInt64]
    let context: ExerciseContext
    let stores: IWezStores
    let record: @MainActor (UUID) -> HostRecord?
    let hostActor: @MainActor (UUID) -> HostActor?
    let inputSettings: InputSettings
    /// The app's settings (the prototype gestures' switches, §7.3); nil where the caller has none.
    let settings: AppSettings?
    private let drafts: ComposerDrafts
    let router: AppRouter
    let timing: Timing

    /// The launch pane, once found.
    private(set) var pane: PaneRef?
    /// Steps logged so far in this run, and how many of them failed.
    private var executed = 0
    private var failed = 0
    /// The host's connection state and actor when the run started; any change is a new session.
    private var session: (state: HostConnectionState?, actor: ObjectIdentifier?)?
    private var newTab: (pane: UInt64, tab: UInt64)?
    private var splitDownPane: UInt64?
    private var workspacePane: UInt64?

    /// Several scenes may each build a runner; only the first to start runs.
    private static var hasRun = false
    /// The screens of the runner that is running: a workspace window opened during the run (§7.7)
    /// reports its terminal screens here too (`IWezRootView`).
    private(set) static var runningScreens: ExerciseScreens?

    /// - Parameters:
    ///   - name: The `exercise` launch option: `m1`, `m2` or `m3`.
    ///   - launchPane: The `openPane` launch option.
    ///   - exercisePanes: The `exercisePanes` launch option.
    ///   - record: The host record of a host id (its socket path decides the gate).
    ///   - hostActor: The `HostActor` of a host id.
    ///   - settings: The app's settings, whose gesture switches the m2 exercise sets.
    init(
        name: String, launchPane: UInt64?, exercisePanes: [String: UInt64] = [:], context: ExerciseContext,
        stores: IWezStores, record: @escaping @MainActor (UUID) -> HostRecord?,
        hostActor: @escaping @MainActor (UUID) -> HostActor?, inputSettings: InputSettings, drafts: ComposerDrafts,
        router: AppRouter, settings: AppSettings? = nil, timing: Timing = .standard
    ) {
        self.name = name
        self.launchPane = launchPane
        self.exercisePanes = exercisePanes
        self.context = context
        self.stores = stores
        self.record = record
        self.hostActor = hostActor
        self.inputSettings = inputSettings
        self.settings = settings
        self.drafts = drafts
        self.router = router
        var timing = timing
        if let pause = context.pauseTimeout { timing.pause = pause }
        self.timing = timing
    }

    convenience init(
        name: String, context: ExerciseContext, directory: HostDirectory, inputSettings: InputSettings,
        drafts: ComposerDrafts, router: AppRouter
    ) {
        self.init(
            name: name, launchPane: directory.launchOptions.openPane, exercisePanes: directory.launchOptions.exercisePanes,
            context: context, stores: directory.stores,
            record: { [directory] in directory.records.record(id: $0) },
            hostActor: { [directory] in directory.actor(for: $0) },
            inputSettings: inputSettings, drafts: drafts, router: router, settings: directory.settings
        )
    }

    /// Runs the exercise unless another runner of this process already started.
    func runOnce() async {
        guard !Self.hasRun else { return }
        Self.hasRun = true
        Self.runningScreens = screens
        await run()
    }

    func run() async {
        #if canImport(UIKit)
        let background = ExerciseBackgroundTask()
        defer { background.end() }
        #endif
        executed = 0
        failed = 0
        var finished = false
        do {
            guard let exercise = Exercise(name: name) else { throw Stop.refused(reason: "unknown-name") }
            guard context.agentRunOptionsAllowed else { throw Stop.refused(reason: "agent-run-options-off") }
            guard let launchPane else { throw Stop.refused(reason: "no-open-pane") }
            if exercise == .m2, exercisePanes[M2ExercisePlan.textRole] == nil {
                throw Stop.refused(reason: "no-text-pane")
            }
            if exercise == .m3, exercisePanes[M3ExercisePlan.otherRole] == nil {
                throw Stop.refused(reason: "no-other-pane")
            }
            let screen = try await waitForLaunchScreen(paneID: launchPane)
            let pane = screen.pane
            self.pane = pane
            try ensureAllowed()
            session = (stores.hosts.status(of: pane.host)?.state, hostActor(pane.host).map(ObjectIdentifier.init))
            let alias = Self.token(stores.hosts.status(of: pane.host)?.alias)
            switch exercise {
            case .m1:
                log("exercise start name=\(name) host=\(alias) pane=\(pane.pane)")
                try writeExpected(M1ExercisePlan.expectedPDUs(keyMappings: inputSettings.keyMappings), host: alias, pane: pane)
                for step in M1ExerciseStep.allCases {
                    try await runStep(step.rawValue) { try await perform(step, pane: pane) }
                    try await afterStep(step)
                }
            case .m2:
                let roles = M2ExercisePlan.loggedRoles.compactMap { role in exercisePanes[role].map { " \(role)=\($0)" } }
                log("exercise start name=\(name) host=\(alias) pane=\(pane.pane)" + roles.joined())
                #if canImport(UIKit)
                // The held D-pad drag's arrow count and the second window's paste are known only
                // once they ran, so m2 writes its expected list after the steps, before `exercise done`.
                // Its swipe-up ran on the bar customized for the run (the user's is back now).
                let measured = try await runM2(on: screen, pane: pane)
                try writeExpected(
                    M2ExercisePlan.expectedPDUs(
                        keyMappings: inputSettings.keyMappings,
                        accessoryBar: M2ExercisePlan.customizedAccessoryBar(inputSettings.accessoryBar),
                        dPadDragArrows: measured.dragArrows, windowPastes: measured.windowPastes),
                    host: alias, pane: pane)
                #else
                throw Stop.refused(reason: "m2-needs-uikit")
                #endif
            case .m3:
                try await runM3(on: screen, pane: pane, alias: alias)
            }
            finished = true
        } catch let stop as Stop {
            switch stop {
            case let .refused(reason): log("exercise refused reason=\(reason)")
            case .reconnected: log("exercise reconnected")
            case let .failed(reason): log("exercise failed reason=\(reason)")
            }
        } catch {
            log("exercise failed reason=cancelled")
        }
        let ok = finished && failed == 0
        log("exercise done ok=\(ok ? "yes" : "no") steps=\(executed) failed=\(failed)")
    }

    /// Runs one step after the gate and logs its `exercise step=` line.
    func runStep(_ step: String, _ body: () async throws -> StepResult) async throws {
        try ensureAllowed()
        let result = try await body()
        executed += 1
        if !result.ok { failed += 1 }
        log("exercise step=\(step) ok=\(result.ok ? "yes" : "no") \(result.details)")
    }

    // MARK: Gate

    /// Throws unless the run may send to the launch pane's host: agent-run options allowed, a
    /// throwaway socket, and the session the run started on.
    func ensureAllowed() throws {
        guard context.agentRunOptionsAllowed else { throw Stop.refused(reason: "agent-run-options-off") }
        guard let pane else { return }
        guard let record = record(pane.host), LaunchOptions.throwawayDirectory(record.socketPath) != nil else {
            throw Stop.refused(reason: "not-throwaway")
        }
        if let session {
            let state = stores.hosts.status(of: pane.host)?.state
            let actor = hostActor(pane.host).map(ObjectIdentifier.init)
            guard state == session.state, actor == session.actor else { throw Stop.reconnected }
        }
    }

    private func waitForLaunchScreen(paneID: UInt64) async throws -> any ExerciseScreen {
        var found: (any ExerciseScreen)?
        let shown = try await waitUntil(timing.launchTimeout) {
            found = stores.hosts.order.lazy.compactMap { host -> (any ExerciseScreen)? in
                guard self.stores.hosts.isLive(host),
                      let screen = self.screens.screen(showing: PaneRef(host: host, pane: paneID)),
                      screen.hasFrame, screen.input.isLive
                else { return nil }
                return screen
            }.first
            return found != nil
        }
        guard shown, let found else { throw Stop.failed(reason: "launch-pane-not-live") }
        return found
    }

    func writeExpected(_ expected: ExerciseExpectedPDUs, host: String, pane: PaneRef) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let relative = "traces/exercise-expected-\(formatter.string(from: Date())).txt"
        let url = context.documentsDirectory.appending(path: relative)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let text = expected.fileText(comment: "iWez exercise \(name) host=\(host) pane=\(pane.pane)")
            try Data(text.utf8).write(to: url, options: .atomic)
        } catch {
            throw Stop.failed(reason: "expected-file-not-written")
        }
        log("exercise expected path=\(relative) pdus=\(expected.pdus.count)")
    }

    // MARK: Steps

    private func perform(_ step: M1ExerciseStep, pane: PaneRef) async throws -> StepResult {
        switch step {
        case .newTab, .splitRight, .splitDown, .renameTab, .newWorkspace, .renameWorkspace, .showOnDesktop,
             .closePane, .closeTab:
            guard let actions else { return StepResult(ok: false, details: "reason=no-action-controller") }
            return try await perform(step, pane: pane, actions: actions)
        default:
            guard let screen = screens.screen(showing: pane) else {
                return StepResult(ok: false, details: "pane=\(pane.pane) reason=screen-gone")
            }
            return try await perform(step, pane: pane, screen: screen)
        }
    }

    private func perform(_ step: M1ExerciseStep, pane: PaneRef, screen: any ExerciseScreen) async throws -> StepResult {
        let input = screen.input
        let id = "pane=\(pane.pane)"
        let armed = { input.armedPane == pane }
        switch step {
        case .arm:
            screen.focusTerminal()
            var via = "soft-keyboard"
            if input.isHardwareKeyboardAttached {
                // A hardware keyboard arms input with its first key press, which is itself sent.
                via = "hardware-keyboard"
                _ = try await waitUntil(timing.stateTimeout) { input.isTerminalFocused }
                try ensureAllowed()
                screen.hardwareKeyWillSend()
            }
            let ok = try await waitUntil(timing.stateTimeout, armed)
            return StepResult(ok: ok, details: "\(id) via=\(via)")

        case .typeText:
            // Every §6.6 soft-keyboard row through the key-input view: one-scalar characters and
            // "\n" (keys), a prediction (a paste) and deleteBackward (Backspace).
            guard armed() else { return StepResult(ok: false, details: "\(id) reason=not-armed") }
            var keys = 0, pastes = 0, deletes = 0
            for call in M1ExercisePlan.typeTextCalls {
                switch call {
                case let .insertText(text):
                    screen.insertText(text)
                    if case .paste = call.items.first { pastes += 1 } else { keys += 1 }
                case .deleteBackward:
                    screen.deleteBackward()
                    deletes += 1
                }
            }
            return StepResult(ok: armed(), details: "\(id) keys=\(keys) pastes=\(pastes) deletes=\(deletes)")

        case .hardwareKeys:
            // A hardware keyboard's first press on the focused terminal arms input and is itself
            // sent (§6.6); the soft keyboard the focus raises may arm it first.
            screen.focusTerminal()
            let focused = try await waitUntil(timing.stateTimeout) { input.isTerminalFocused }
            guard focused else { return StepResult(ok: false, details: "\(id) reason=not-focused") }
            try ensureAllowed()
            let sent = M1ExercisePlan.hardwareKeys.filter { screen.press($0) }.count
            return StepResult(ok: sent == M1ExercisePlan.hardwareKeys.count && armed(), details: "\(id) keys=\(sent)")

        case .pasteShort:
            guard armed() else { return StepResult(ok: false, details: "\(id) reason=not-armed") }
            screen.paste(M1ExercisePlan.shortPaste)
            let asked = input.pendingPaste != nil
            let lines = PasteGuard.lineCount(M1ExercisePlan.shortPaste)
            return StepResult(ok: armed() && !asked, details: "\(id) lines=\(lines) asked=\(Self.yesNo(asked))")

        case .pasteLongConfirm:
            guard armed() else { return StepResult(ok: false, details: "\(id) reason=not-armed") }
            screen.paste(M1ExercisePlan.longPaste)
            guard let pending = input.pendingPaste else {
                return StepResult(ok: false, details: "\(id) asked=no reason=no-confirmation")
            }
            try await pause("paste-confirm")
            try ensureAllowed()
            // The confirmation's Paste button. The alert takes the keyboard down, which may disarm
            // input (§6.6); the confirmed paste then goes out under a one-shot grant. `confirmed`
            // is whether the paste went out.
            let confirmed = input.confirmPaste(pending)
            try await settle()
            let lines = PasteGuard.lineCount(pending.text)
            return StepResult(ok: confirmed, details: "\(id) lines=\(lines) asked=yes confirmed=\(Self.yesNo(confirmed))")

        case .keyRowOnce:
            return try await keyRowOnce(pane: pane, screen: screen)

        case .composerInsert, .composerSend:
            let mode: ComposerSend = step == .composerInsert ? .insert : .send
            let text = mode == .insert ? M1ExercisePlan.composerInsert : M1ExercisePlan.composerSend
            drafts.setDraft(text, for: pane)
            input.openComposer()
            guard input.composerPane == pane else { return StepResult(ok: false, details: "\(id) reason=no-composer") }
            if mode == .insert {
                try await pause("composer")
            } else {
                try await settle()
            }
            try ensureAllowed()
            // The sheet's Insert or Send button, with the send closure the screen gives the sheet.
            let reason = mode.deliver(
                text, isLive: stores.hosts.isLive(pane.host), paneExists: stores.model.location(of: pane) != nil,
                pane: pane, drafts: drafts,
                send: { [input] items in input.sendOnce(items, to: pane) })
            input.composerPane = nil
            try await settle()
            return StepResult(ok: reason == nil, details: "\(id) enter=\(mode == .send ? "yes" : "no")")

        case .copySheet:
            // The sheet's buttons: "Copy visible", then "Copy last N lines" with the preset N,
            // which fetches the missing scrollback before it copies.
            screen.setCopySheetShown(true)
            try await pause("copy-sheet")
            let sheet = screen.copySheet
            sheet.copyVisible()
            let visible = Self.copied(sheet.phase)
            sheet.lineCount = M1ExercisePlan.copyLastLines
            await sheet.copyLastLines().value
            let last = Self.copied(sheet.phase)
            let requests = sheet.scrollbackRequests
            screen.setCopySheetShown(false)
            try await settle()
            let wanted = M1ExercisePlan.copyLastLines
            return StepResult(
                ok: visible.lines > 0 && last.lines == wanted && last.complete,
                details: "\(id) visible=\(visible.lines) last=\(last.lines) wanted=\(wanted) requests=\(requests)"
                    + " complete=\(Self.yesNo(last.complete))")

        case .disarm:
            screen.unfocusTerminal()
            input.setAccessoryBarRequested(false)
            let ok = try await waitUntil(timing.stateTimeout) { input.armedPane == nil }
            return StepResult(ok: ok, details: "\(id) armed=no")

        default:
            return StepResult(ok: false, details: "\(id) reason=not-an-input-step")
        }
    }

    /// The docked accessory bar (armed without the keyboard), then a key-row tap while input is
    /// off: a one-shot grant for that one key (§6.6). The step fails unless the bar docked; a
    /// hardware keyboard the app takes as attached hides it (§7.5).
    private func keyRowOnce(pane: PaneRef, screen: any ExerciseScreen) async throws -> StepResult {
        let input = screen.input
        let id = "pane=\(pane.pane)"
        screen.unfocusTerminal()
        input.setAccessoryBarRequested(true)
        let docked = try await waitUntil(timing.stateTimeout) {
            input.isAccessoryBarDocked && input.armedPane == pane
        }
        let dockedDetail = "docked=\(Self.yesNo(docked))" + (input.isHardwareKeyboardAttached ? " hardware-keyboard=yes" : "")
        try await pause("accessory-docked")
        input.setAccessoryBarRequested(false)
        let disarmed = try await waitUntil(timing.stateTimeout) { input.armedPane == nil }
        let row = inputSettings.keyRow
        let key = M1ExercisePlan.keyRowKey
        guard row.keys.contains(key) else {
            return StepResult(ok: false, details: "\(id) key=\(key.rawValue) reason=key-not-in-row")
        }
        let shown = try await waitUntil(timing.stateTimeout) {
            input.isKeyRowShown(visibility: row.visibility, foreground: true, unlocked: true)
        }
        try await pause("key-row")
        try ensureAllowed()
        guard shown, disarmed, input.keyRowGate.accepts(tapAt: .now) else {
            return StepResult(
                ok: false, details: "\(id) key=\(key.rawValue) \(dockedDetail) reason=key-row-not-ready")
        }
        input.keyRowTapped(key)
        return StepResult(ok: docked, details: "\(id) key=\(key.rawValue) armed=no \(dockedDetail)")
    }

    private func perform(_ step: M1ExerciseStep, pane: PaneRef, actions: ActionController) async throws -> StepResult {
        let host = pane.host
        switch step {
        case .newTab:
            let results = try await send { actions.newTab(from: pane) }
            guard let result = Self.single(results), result.ok, let paneID = result.paneID, let tabID = result.tabID else {
                return Self.failure(results)
            }
            newTab = (paneID, tabID)
            return StepResult(ok: true, details: Self.ids(result))

        case .splitRight, .splitDown:
            let direction: SplitDirection = step == .splitRight ? .right : .down
            let results = try await send { actions.split(pane, direction) }
            guard let result = Self.single(results), result.ok, let paneID = result.paneID else {
                return Self.failure(results)
            }
            if direction == .down { splitDownPane = paneID }
            return StepResult(ok: true, details: "from=\(pane.pane) " + Self.ids(result))

        case .renameTab:
            guard let newTab, let tab = try await tab(host: host, id: newTab.tab) else {
                return StepResult(ok: false, details: "reason=new-tab-not-in-model")
            }
            let results = try await send { actions.renameTab(tab, to: M1ExercisePlan.tabTitle) }
            guard let result = Self.single(results), result.ok else { return Self.failure(results) }
            return StepResult(ok: true, details: "tab=\(tab.tabID) window=\(tab.windowID)")

        case .newWorkspace:
            // The sheet the Board's and the header's New workspace opens, shown for the screenshot;
            // its Create button calls `newWorkspace` below.
            actions.requestNewWorkspace(host: host)
            let sheetShown = actions.sheet == .newWorkspace(host: host)
            try await pause("actions-menu")
            actions.sheet = nil
            try await settle()
            let directory = ActionPlanner.directories(hostWorkspaces: stores.model.workspaces(host: host)).first
            let results = try await send {
                actions.newWorkspace(host: host, name: M1ExercisePlan.workspaceName, directory: directory)
            }
            guard let result = Self.single(results), result.ok, let paneID = result.paneID else {
                return Self.failure(results)
            }
            workspacePane = paneID
            return StepResult(
                ok: sheetShown,
                details: Self.ids(result) + " directory=\(directory == nil ? "none" : "listed") sheet=\(sheetShown ? "yes" : "no")")

        case .renameWorkspace:
            guard let workspacePane,
                  let workspace = try await location(of: PaneRef(host: host, pane: workspacePane))?.workspace
            else {
                return StepResult(ok: false, details: "reason=workspace-not-in-model")
            }
            let results = try await send { actions.renameWorkspace(workspace, to: M1ExercisePlan.renamedWorkspace) }
            guard let result = Self.single(results), result.ok else { return Self.failure(results) }
            let window = workspace.tabs.first.map { String($0.windowID) } ?? "-"
            return StepResult(ok: true, details: "pane=\(workspacePane) window=\(window)")

        case .showOnDesktop:
            let results = try await send { actions.showOnDesktop(pane) }
            guard let result = Self.single(results), result.ok else { return Self.failure(results) }
            // Holds the focused state longer than the session script's sampler period: close-pane
            // comes next and makes the keys pane active anyway (§7.10: the desktop sees the effect).
            try await settle()
            return StepResult(ok: true, details: "pane=\(pane.pane)")

        case .closePane:
            guard let splitDownPane else { return StepResult(ok: false, details: "reason=no-split-pane") }
            let target = PaneRef(host: host, pane: splitDownPane)
            let results = try await send {
                actions.closePane(target)
                // The confirmation's Close button.
                if let request = actions.pendingClose { actions.confirm(request) }
            }
            guard let result = Self.single(results), result.ok else { return Self.failure(results) }
            return StepResult(ok: true, details: "pane=\(splitDownPane)")

        case .closeTab:
            guard let newTab, let tab = try await tab(host: host, id: newTab.tab) else {
                return StepResult(ok: false, details: "reason=new-tab-not-in-model")
            }
            let results = try await send {
                actions.closeTab(tab)
                if let request = actions.pendingClose { actions.confirm(request) }
            }
            let ok = !results.isEmpty && results.count == tab.panes.count && results.allSatisfy { $0?.ok == true }
            return StepResult(ok: ok, details: "tab=\(tab.tabID) panes=\(results.count)")

        default:
            return StepResult(ok: false, details: "reason=not-an-action-step")
        }
    }

    private func afterStep(_ step: M1ExerciseStep) async throws {
        switch step {
        case .arm:
            try await pause("keyboard-up")
        case .disarm where router.layout == .split:
            // iPad (§7.7): the Board beside the pane.
            let visibility = router.columnVisibility
            router.columnVisibility = .all
            try await pause("split-view")
            router.columnVisibility = visibility
        default:
            break
        }
    }

    // MARK: Actions

    /// Checks the gate, runs `body` (which sends through the action controller), then waits for
    /// the reply to each action it sent; nil for an action whose reply did not come in time.
    func send(_ body: () -> Void) async throws -> [ActionResult?] {
        guard let pane else { return [] }
        try ensureAllowed()
        let before = Set(stores.actions.records.map(\.id))
        body()
        let sent = stores.actions.records.filter { $0.host == pane.host && !before.contains($0.id) }
        var results: [ActionResult?] = []
        for record in sent {
            results.append(await stores.actions.awaitResult(
                host: pane.host, id: record.id.actionID, timeout: timing.actionTimeout))
        }
        return results
    }

    private static func single(_ results: [ActionResult?]) -> ActionResult? {
        results.count == 1 ? results[0] : nil
    }

    private static func failure(_ results: [ActionResult?]) -> StepResult {
        let reason: String
        if results.isEmpty {
            reason = "not-sent"
        } else if results.count > 1 {
            reason = "sent-\(results.count)"
        } else if let result = results[0] {
            reason = result.ok ? "no-pane-in-reply" : "mux-refused"
        } else {
            reason = "no-reply"
        }
        return StepResult(ok: false, details: "reason=\(reason)")
    }

    /// `pane=… tab=… window=…` of a spawn's reply (`-` where the mux gave none).
    private static func ids(_ result: ActionResult) -> String {
        func id(_ value: UInt64?) -> String { value.map(String.init) ?? "-" }
        return "pane=\(id(result.paneID)) tab=\(id(result.tabID)) window=\(id(result.windowID))"
    }

    private func tab(host: UUID, id: UInt64) async throws -> ShownTab? {
        var found: ShownTab?
        _ = try await waitUntil(timing.stateTimeout) {
            found = stores.model.workspaces(host: host).lazy.flatMap(\.tabs).first { $0.tabID == id }
            return found != nil
        }
        return found
    }

    func location(of pane: PaneRef) async throws -> (workspace: ShownWorkspace, tab: ShownTab, pane: ShownPane)? {
        _ = try await waitUntil(timing.stateTimeout) { stores.model.location(of: pane) != nil }
        return stores.model.location(of: pane)
    }

    // MARK: Helpers

    /// Holds a UI state for the session script's screenshot until the script acknowledges it
    /// (`Documents/exercise-ack-<state>`) or `timing.pause` passes. An acknowledgement left from an
    /// earlier run is removed before the pause is logged, and the one consumed after it.
    func pause(_ state: String) async throws {
        let ack = context.documentsDirectory.appending(path: "exercise-ack-\(state)")
        let files = FileManager.default
        try? files.removeItem(at: ack)
        log("exercise pause state=\(state) ms=\(Self.milliseconds(timing.pause))")
        let started = ContinuousClock.now
        let acked = try await waitUntil(timing.pause) { files.fileExists(atPath: ack.path(percentEncoded: false)) }
        let waited = ContinuousClock.now - started
        try? files.removeItem(at: ack)
        log("exercise pause-ack state=\(state) waited_ms=\(Self.milliseconds(waited)) acked=\(acked ? "yes" : "no")")
    }

    static func milliseconds(_ duration: Duration) -> Int {
        Int((duration / .milliseconds(1)).rounded())
    }

    func settle() async throws {
        try await Task.sleep(for: timing.settle)
    }

    /// Polls `condition` every 50 ms; false when `timeout` passes first.
    func waitUntil(_ timeout: Duration, _ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    func log(_ line: String) {
        context.log(line)
    }

    /// One log token: whitespace replaced by `_`, `-` when empty.
    static func token(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return "-" }
        return String(text.map { $0.isWhitespace ? "_" : $0 })
    }

    static func yesNo(_ value: Bool) -> String {
        value ? "yes" : "no"
    }

    /// The lines the copy sheet's last copy put on the pasteboard, and whether it had every line it
    /// wanted; no lines when it has not copied.
    private static func copied(_ phase: CopySheetModel.Phase) -> (lines: Int, complete: Bool) {
        guard case let .copied(lines, _, complete) = phase else { return (0, false) }
        return (lines, complete)
    }
}

#if canImport(UIKit)
/// The exercise run's background task (`ExerciseRunner.run()`); iOS's expiry ends it.
@MainActor
private final class ExerciseBackgroundTask {
    private var task = UIBackgroundTaskIdentifier.invalid

    init() {
        task = UIApplication.shared.beginBackgroundTask(withName: "iwez-exercise") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
#endif
