import Foundation
import IWezInput
import IWezModel
import Observation

/// Input for one terminal screen (DESIGN §6.6, §4.6): what arms input, where keys, pastes and
/// key-row taps go, and the paste confirmation and composer they may open.
///
/// The screen reports every arming condition (soft keyboard, docked accessory bar, hardware
/// keyboard, terminal focus, the pane on screen, the scene's phase, the host being live) and every
/// hardware key press; `InputArming` decides, and the controller carries out its commands on the
/// pane's `HostCommands` at once, so an arm reaches the core before the key that caused it.
/// - The controller claims the pane's input lock with its own `InputHolder` (§7.7: one input lock
///   per pane, shared by every window). When another screen claims the pane, this one stops
///   typing into it (`armedPane` becomes nil and the chip says so) until this screen arms again,
///   the user types into it, or the other screen lets go of the pane: each claims the pane back.
/// - Keys from the key-input view and the accessory bar go out one message each, in order, under
///   the armed grant; with input not armed they are dropped (browsing sends only reads). A
///   hardware key press is reported before its key, so a press on the focused terminal arms
///   input first and is itself sent.
/// - A key-row tap sends under the armed grant when input is armed for the pane, and otherwise
///   takes a one-shot grant for that one key (§6.6).
/// - A one-shot send (key-row tap, paste, composer, saved command) never interleaves with another
///   screen's typing (§7.7): on this screen's armed pane that another screen claimed, it claims
///   the pane back first (the last claimant wins), as does a composer or saved-commands send on
///   the pane the sheet opened for while armed here; on any other pane another screen holds, it
///   sends nothing.
/// - A paste longer than `PasteGuard` allows waits in `pendingPaste` for the user's answer.
/// - Nothing is sent while the pane's host is not live (§4.6).
///
/// Key contents are never logged.
@MainActor
@Observable
final class TerminalInputController {
    /// A paste waiting for confirmation (§6.6). Only the controller creates these, so a paste is
    /// sent only for text the user was shown.
    struct PendingPaste: Identifiable, Hashable {
        let id: UUID
        let pane: PaneRef
        let text: String
        let title: String
        let message: String

        fileprivate init(pane: PaneRef, text: String, title: String, message: String) {
            id = UUID()
            self.pane = pane
            self.text = text
            self.title = title
            self.message = message
        }
    }

    private(set) var arming = InputArming(sceneForeground: false)
    /// The pane `arming` holds armed that another screen claimed since (§7.7).
    private(set) var claimedElsewhere: PaneRef?
    /// The height of the keyboard frame on screen, accessory bar included, whoever's first
    /// responder raised it; 0 while none shows.
    private(set) var keyboardFrameHeight: CGFloat = 0
    /// The system reports a hardware keyboard (`HardwareKeyboardMonitor`, or the launch option).
    private(set) var hardwareKeyboardReported = false
    /// The ⌨︎ button asked for the accessory bar without the keyboard.
    private(set) var accessoryBarRequested = false
    private(set) var pendingPaste: PendingPaste?
    /// The pane the composer sheet is open for.
    var composerPane: PaneRef?
    /// The saved-commands sheet while it is open, for the pane it opened for (§7.11).
    private(set) var savedCommandSheet: SavedCommandSheetModel?
    /// The pane the composer or saved-commands sheet opened for while input was armed for it here
    /// (another screen may have claimed it since). The sheet takes the terminal's focus, which
    /// disarms the pane, so the sheet's send claims the pane back for that send (§7.7).
    @ObservationIgnored private var sheetClaimablePane: PaneRef?
    private(set) var keyRowGate = KeyRowTapGate()
    /// Changes when the key row's time on screen has passed, so views read `isKeyRowShown` again.
    private var keyRowClock = 0

    /// The custom key mappings (§6.6) applied to key-row keys and the docked accessory bar.
    @ObservationIgnored var keyMappings: [KeyMapping] = []
    /// The app's stores (live state, names for the chip and the paste question).
    @ObservationIgnored let stores: IWezStores
    /// The `HostActor` of a host id.
    @ObservationIgnored let hostActor: @MainActor (UUID) -> HostActor?
    /// This screen's claim on the per-pane input locks.
    @ObservationIgnored let holder = InputHolder()
    @ObservationIgnored private var keyRowTimer: Task<Void, Never>?

    /// - Parameters:
    ///   - stores: The app's stores (live state, names for the chip and the paste question).
    ///   - hostActor: The `HostActor` of a host id.
    init(stores: IWezStores, hostActor: @escaping @MainActor (UUID) -> HostActor?) {
        self.stores = stores
        self.hostActor = hostActor
    }

    // MARK: State for views

    var focusedPane: PaneRef? { arming.focusedPane }
    /// The pane this screen types into: the pane `arming` armed, unless another screen claimed it.
    var armedPane: PaneRef? {
        arming.armedPane == claimedElsewhere ? nil : arming.armedPane
    }
    var isLive: Bool { arming.sessionLive }
    var isTerminalFocused: Bool { arming.terminalFocused }
    /// A hardware keyboard is attached: the system reports one, or a hardware key was pressed
    /// since the terminal was focused on this pane (the press proves it while the report lags).
    var isHardwareKeyboardAttached: Bool { hardwareKeyboardReported || arming.hardwareKeyPressedSinceFocus }

    /// The soft keyboard is up for the terminal (not for a text field elsewhere). With a hardware
    /// keyboard attached, a keyboard frame shorter than `softKeyboardMinimumHeight` is its
    /// input-assistant strip or the accessory bar alone, not a soft keyboard, so the bottom bar
    /// stays (§7.3 collapses it only for the soft keyboard) and it does not arm input. A taller
    /// frame holds the soft keyboard's keys, which iPadOS and the simulator can show beside a
    /// hardware keyboard; it arms input like any soft keyboard (§6.6).
    var isSoftKeyboardUp: Bool {
        keyboardFrameHeight > 0 && arming.terminalFocused
            && (!isHardwareKeyboardAttached || keyboardFrameHeight >= Self.softKeyboardMinimumHeight)
    }

    /// The shortest keyboard frame counted as the soft keyboard while a hardware keyboard is
    /// attached: above the input-assistant strip with the 44 pt accessory bar (about 115 pt), below
    /// the smallest soft keyboard (an iPhone's in landscape, about 160 pt without the bar).
    static let softKeyboardMinimumHeight: CGFloat = 130

    /// The accessory bar shows docked at the bottom: asked for, with neither keyboard in use (§7.3,
    /// §7.5: hidden while a hardware keyboard is attached).
    var isAccessoryBarDocked: Bool {
        accessoryBarRequested && !isSoftKeyboardUp && !isHardwareKeyboardAttached
    }

    /// The user is set up to type (keyboard or bar up, or a hardware keyboard on the focused
    /// terminal), whether or not input could be armed.
    var wantsInput: Bool {
        isSoftKeyboardUp || isAccessoryBarDocked || (isHardwareKeyboardAttached && arming.terminalFocused)
    }

    /// The input chip's text (§6.6): "⌨︎ typing into mac › app › tests" while armed, that
    /// another window types into the pane once one claimed it, the reason input is off while the
    /// user wants to type into a host that is not live, nil otherwise.
    var chipText: String? {
        if let pane = armedPane {
            let location = stores.model.location(of: pane)
            return TerminalInputText.chip(
                host: stores.hosts.status(of: pane.host)?.alias ?? "", workspace: location?.workspace.name,
                tab: location?.tab.name)
        }
        if claimedElsewhere != nil { return TerminalInputText.claimedElsewhereChip }
        guard wantsInput, focusedPane != nil, !isLive else { return nil }
        return TerminalInputText.notLiveChip
    }

    /// Whether the key row shows (§6.6): per the configured visibility, in the foreground, with the
    /// device unlocked, once the pane has been on screen for 0.5 s.
    func isKeyRowShown(visibility: KeyRowVisibility, foreground: Bool, unlocked: Bool) -> Bool {
        _ = keyRowClock
        guard visibility == .everyPane || armedPane != nil else { return false }
        return keyRowGate.isVisible(at: .now, foreground: foreground, unlocked: unlocked)
    }

    // MARK: Arming conditions

    /// The pane on screen changed (a page, a workspace switch, the tab strip, a jump), or the
    /// screen went away (nil). The old pane is disarmed first; the new one is armed only if a
    /// condition still holds and its host is live.
    func show(pane: PaneRef?) {
        guard pane != arming.focusedPane else { return }
        apply(arming.handle(.focusedPane(nil)))
        if let pane {
            apply(arming.handle(.sessionLive(stores.hosts.isLive(pane.host))))
            keyRowGate.paneAppeared(at: .now)
        } else {
            keyRowGate.paneDisappeared()
            accessoryBarRequested = false
        }
        apply(arming.handle(.focusedPane(pane)))
        syncBars()
        scheduleKeyRowReveal()
    }

    /// Reads the focused pane's host state again (§4.6: input only while live).
    func refreshLive() {
        guard let pane = focusedPane else { return }
        apply(arming.handle(.sessionLive(stores.hosts.isLive(pane.host))))
    }

    /// The app replaced the focused host's `HostActor`: its fresh core holds no grant, so an armed
    /// pane is armed again there.
    func hostActorChanged() {
        guard let pane = armedPane else { return }
        claim(pane, reason: "host-replaced")
    }

    /// The scene's phase (§6.6: active is the foreground). Back in the foreground, the key row
    /// waits its 0.5 s again: the pane was not on screen in the meantime.
    func setSceneForeground(_ foreground: Bool) {
        let returned = foreground && !arming.sceneForeground
        apply(arming.handle(.sceneForeground(foreground)))
        if returned { restartKeyRowWait() }
    }

    /// The device unlocked with the screen up: the pane was not on screen while it was locked, so
    /// the key row waits its 0.5 s again (§6.6).
    func deviceUnlocked() {
        restartKeyRowWait()
    }

    /// The keyboard frame changed; `height` is 0 while no keyboard frame is on screen.
    func setKeyboardFrameHeight(_ height: CGFloat) {
        keyboardFrameHeight = height
        syncBars()
    }

    /// The key-input view became or stopped being first responder.
    func setTerminalFocused(_ focused: Bool) {
        apply(arming.handle(.terminalFocus(focused)))
        syncBars()
    }

    /// What the system reports (`HardwareKeyboardMonitor`, or the launch option). The report is
    /// not an arming condition (§6.6: a hardware keyboard arms with its first key press); it hides
    /// the docked accessory bar (§7.5), which disarms input the bar had armed, and tells a soft
    /// keyboard from the input-assistant strip.
    func setHardwareKeyboardAttached(_ attached: Bool) {
        hardwareKeyboardReported = attached
        syncBars()
    }

    /// The ⌨︎ button with the keyboard hidden: shows or hides the docked accessory bar.
    func setAccessoryBarRequested(_ requested: Bool) {
        accessoryBarRequested = requested
        syncBars()
    }

    /// A hardware key press the key-input view is about to send. With the terminal focused it arms
    /// input, so the press itself is sent, and input stays armed until the terminal loses focus,
    /// the pane changes, the scene leaves the foreground or the host stops being live (§6.6). A
    /// press on a pane another screen claimed claims it back.
    func hardwareKeyPressed() {
        apply(arming.handle(.hardwareKeyPressed))
        reclaimIfClaimedElsewhere()
        syncBars()
    }

    private func syncBars() {
        apply(arming.handle(.softKeyboard(up: isSoftKeyboardUp)))
        apply(arming.handle(.accessoryBar(up: isAccessoryBarDocked)))
    }

    /// Carries out the arming's commands; the log line of each names its cause (`reason=`).
    private func apply(_ commands: [InputArming.Command]) {
        for command in commands {
            switch command {
            case let .arm(pane, condition):
                claim(pane, reason: condition.rawValue)
            case let .disarm(pane, event):
                if claimedElsewhere == pane { claimedElsewhere = nil }
                // Does nothing when another screen claimed the pane since.
                hostActor(pane.host)?.commands.disarmInput(pane: pane.pane, holder: holder, reason: event.logName)
            }
        }
    }

    /// Takes `pane`'s input lock for this screen (§7.7); the screen that held it stops typing.
    private func claim(_ pane: PaneRef, reason: String) {
        claimedElsewhere = nil
        hostActor(pane.host)?.commands.armInput(
            pane: pane.pane, holder: holder, reason: reason,
            onRevoked: { [weak self] revoked in
                let ref = PaneRef(host: pane.host, pane: revoked)
                Task { @MainActor in self?.claimed(ref) }
            },
            onReleased: { [weak self] released in
                let ref = PaneRef(host: pane.host, pane: released)
                Task { @MainActor in self?.released(ref) }
            })
    }

    /// Another screen claimed `pane`. Ignored when this screen armed another pane or claimed it
    /// back since, and when the other screen already let go of it (`released(_:)` follows).
    private func claimed(_ pane: PaneRef) {
        guard arming.armedPane == pane, let current = hostActor(pane.host)?.commands.holder(of: pane.pane),
              current != holder
        else { return }
        claimedElsewhere = pane
    }

    /// The screen that claimed `pane` from this one let go of it: this screen takes it back while
    /// input is still armed for it here (§7.7), so its chip, key row and wheel follow at once.
    private func released(_ pane: PaneRef) {
        guard arming.armedPane == pane, let condition = arming.condition,
              let commands = hostActor(pane.host)?.commands
        else { return }
        switch commands.holder(of: pane.pane) {
        case nil: claim(pane, reason: condition.rawValue)
        case holder?: claimedElsewhere = nil
        case _?: claimedElsewhere = pane
        }
    }

    /// The user typed into this screen while another screen held its pane: this screen claims the
    /// pane back (the last claimant wins, §7.7).
    private func reclaimIfClaimedElsewhere() {
        guard let pane = claimedElsewhere, pane == arming.armedPane, let condition = arming.condition else { return }
        claim(pane, reason: condition.rawValue)
    }

    // MARK: Sending

    /// Keys from the key-input view or the accessory bar, sent in order under the armed grant.
    /// Returns whether every item went out.
    @discardableResult
    func input(_ items: [InputItem]) -> Bool {
        reclaimIfClaimedElsewhere()
        guard let pane = armedPane, let commands = hostActor(pane.host)?.commands else {
            diagnose("key-input dropped items=\(items.count) reason=\(armedPane == nil ? "not-armed" : "no-host")")
            return false
        }
        for item in items {
            guard commands.send(item, pane: pane.pane, holder: holder) else {
                diagnose("key-input dropped items=\(items.count) reason=core-refused")
                return false
            }
        }
        return true
    }

    /// The agent-run key diagnostics (`KeyInputView.diagnostics`), nothing elsewhere.
    private func diagnose(_ line: String) {
        #if canImport(UIKit)
        KeyInputView.diagnostics?(line)
        #endif
    }

    /// A key-row tap the row's gate accepted: the composer key opens the composer; any other key
    /// goes under the armed grant when input is armed for the pane, else under a one-shot grant.
    func keyRowTapped(_ key: KeyRowKey) {
        guard let pane = focusedPane else { return }
        guard let item = key.item else {
            openComposer()
            return
        }
        let items = KeyMapping.resolve([item], with: keyMappings)
        if armedPane == pane {
            input(items)
        } else {
            _ = sendOnce(items, to: pane, fromSheet: false)
        }
    }

    /// Sends `items` in order under a one-shot grant (§6.6 key row, composer); false when nothing
    /// was sent, including while the host is not live. On this screen's armed pane that another
    /// screen claimed since, it claims the pane back first (§7.7: the last claimant wins), and so
    /// does the composer's send on the pane it opened for while input was armed here; any other
    /// pane another screen holds gets nothing.
    func sendOnce(_ items: [InputItem], to pane: PaneRef) -> Bool {
        sendOnce(items, to: pane, fromSheet: composerPane == pane)
    }

    /// `sendOnce(_:to:)`; `fromSheet` when the composer or saved-commands sheet open for `pane`
    /// sends.
    private func sendOnce(_ items: [InputItem], to pane: PaneRef, fromSheet: Bool) -> Bool {
        guard stores.hosts.isLive(pane.host), let commands = hostActor(pane.host)?.commands else { return false }
        let lockHolder = commands.holder(of: pane.pane)
        if arming.armedPane == pane, lockHolder != holder, let condition = arming.condition {
            claim(pane, reason: condition.rawValue)
        } else if fromSheet, sheetClaimablePane == pane, arming.armedPane != pane, let lockHolder, lockHolder != holder {
            // The sheet took the terminal's focus, so input is not armed for the pane here: hold
            // the pane's lock for this send only.
            commands.armInput(pane: pane.pane, holder: holder, reason: Self.sheetSendReason) { _ in }
            defer { commands.disarmInput(pane: pane.pane, holder: holder, reason: Self.sheetSendReason) }
            return sendOnce(items, to: pane, on: commands)
        }
        return sendOnce(items, to: pane, on: commands)
    }

    /// The log token of the lock a sheet's send holds for that send.
    static let sheetSendReason = "sheet-send"

    private func sendOnce(_ items: [InputItem], to pane: PaneRef, on commands: HostCommands) -> Bool {
        guard commands.sendOnce(items, pane: pane.pane, holder: holder) else {
            let heldElsewhere = commands.holder(of: pane.pane).map { $0 != holder } ?? false
            diagnose("one-shot dropped items=\(items.count) reason=\(heldElsewhere ? "held-elsewhere" : "core-refused")")
            return false
        }
        return true
    }

    /// Wheel notches from a drag on `pane`'s content (§7.3, §4.3): sent under the armed grant
    /// only while input is armed for `pane` on this screen, never under a one-shot grant, and
    /// without claiming the pane back from another screen. The first one the core refuses (the
    /// pane stopped grabbing the mouse) drops the rest.
    func sendWheel(_ items: [InputItem], to pane: PaneRef) {
        guard armedPane == pane, let commands = hostActor(pane.host)?.commands else { return }
        for item in items {
            guard commands.send(item, pane: pane.pane, holder: holder) else { return }
        }
    }

    // MARK: Paste (§6.6)

    /// Pastes `text` into the focused pane, asking first when it is longer than `PasteGuard`
    /// allows.
    func paste(_ text: String) {
        guard !text.isEmpty, let pane = focusedPane, stores.hosts.isLive(pane.host) else { return }
        guard PasteGuard.needsConfirmation(text) else {
            sendPaste(text, to: pane)
            return
        }
        let tab = stores.model.location(of: pane)?.tab.name ?? ""
        pendingPaste = PendingPaste(
            pane: pane, text: text, title: TerminalInputText.pasteTitle(text, tab: tab),
            message: TerminalInputText.pastePreview(text))
    }

    /// The user confirmed `paste`: sends it to the pane it was asked for. Returns whether it went
    /// out (false while the host is not live, or when the core refused it).
    @discardableResult
    func confirmPaste(_ paste: PendingPaste) -> Bool {
        if pendingPaste?.id == paste.id { pendingPaste = nil }
        guard stores.hosts.isLive(paste.pane.host) else { return false }
        return sendPaste(paste.text, to: paste.pane)
    }

    func cancelPaste() {
        pendingPaste = nil
    }

    /// Pastes `text` into `pane` without asking: under the armed grant when input is armed for
    /// `pane`, else under a one-shot grant, as the key row does (§6.6). Returns whether it went out.
    @discardableResult
    func sendPaste(_ text: String, to pane: PaneRef) -> Bool {
        armedPane == pane ? input([.paste(text)]) : sendOnce([.paste(text)], to: pane, fromSheet: false)
    }

    // MARK: Composer

    /// Opens the composer for the focused pane (✎, Cmd+Shift+Return).
    func openComposer() {
        guard let pane = focusedPane else { return }
        sheetClaimablePane = arming.armedPane == pane ? pane : nil
        composerPane = pane
    }

    // MARK: Saved commands (§7.11)

    /// Opens the saved-commands sheet for the focused pane (the pane menu, Cmd+Shift+S). The
    /// sheet closes once a command went out; a Send that sends nothing keeps it open and says why.
    func openSavedCommands() {
        guard let pane = focusedPane else { return }
        sheetClaimablePane = arming.armedPane == pane ? pane : nil
        savedCommandSheet = SavedCommandSheetModel(
            pane: pane, isLive: { [stores] in stores.hosts.isLive(pane.host) },
            deliver: { [weak self] text in
                guard let self else { return SavedCommandText.notSent }
                return self.deliverSavedCommand(text, to: pane)
            })
    }

    /// The saved-commands sheet closed without sending (Cancel, a swipe down).
    func closeSavedCommands() {
        savedCommandSheet = nil
    }

    /// Sends a saved command's text to `pane` as a paste followed by Enter under a one-shot grant,
    /// armed or not: like a composer Send, an explicit action on the text the sheet showed, so the
    /// paste confirmation does not apply. False when nothing was sent.
    @discardableResult
    func sendSavedCommand(_ text: String, to pane: PaneRef) -> Bool {
        let enter = InputItem.key(.enter, [])
        return sendOnce(text.isEmpty ? [enter] : [.paste(text), enter], to: pane, fromSheet: savedCommandSheet?.pane == pane)
    }

    /// The sheet's Send: closes the sheet once the command went out; otherwise returns why not
    /// (the host is not live, or another window holds the pane, §7.7).
    private func deliverSavedCommand(_ text: String, to pane: PaneRef) -> String? {
        if sendSavedCommand(text, to: pane) {
            savedCommandSheet = nil
            return nil
        }
        if !stores.hosts.isLive(pane.host) { return SavedCommandText.notLive }
        let lockHolder = hostActor(pane.host)?.commands.holder(of: pane.pane)
        return lockHolder.map { $0 != holder } == true ? SavedCommandText.heldElsewhere : SavedCommandText.notSent
    }

    // MARK: Key row gate (§6.6)

    /// A scroll or page gesture on the content, the header or the bottom bar began or ended (the
    /// 0.3 s rule).
    func scrollOrPageGesture(active: Bool) {
        keyRowGate.scrollOrPageGestureChanged(active: active, at: .now)
    }

    private func restartKeyRowWait() {
        guard focusedPane != nil else { return }
        keyRowGate.paneAppeared(at: .now)
        scheduleKeyRowReveal()
    }

    private func scheduleKeyRowReveal() {
        keyRowTimer?.cancel()
        keyRowTimer = nil
        guard let visibleFrom = keyRowGate.visibleFrom else { return }
        keyRowTimer = Task { [weak self] in
            try? await Task.sleep(until: visibleFrom, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.keyRowClock &+= 1
        }
    }
}

/// The input chip's and the paste question's text (§6.6).
enum TerminalInputText {
    static let notLiveChip = "⌨︎ input off · host not live"
    static let claimedElsewhereChip = "⌨︎ typing in another window"

    /// "⌨︎ typing into mac › app › tests".
    static func chip(host: String, workspace: String?, tab: String?) -> String {
        "⌨︎ typing into " + ([host] + [workspace, tab].compactMap(\.self)).joined(separator: " › ")
    }

    /// "Paste 42 lines into tests?", or the size when the text is long but has few lines.
    static func pasteTitle(_ text: String, tab: String) -> String {
        let lines = PasteGuard.lineCount(text)
        let amount = lines > PasteGuard.maximumLines
            ? "\(lines) lines"
            : String(format: "%.1f KB", Double(text.utf8.count) / 1024)
        return tab.isEmpty ? "Paste \(amount)?" : "Paste \(amount) into \(tab)?"
    }

    /// The first lines of the paste, each cut to a readable length.
    static func pastePreview(_ text: String, lines maximumLines: Int = 3, width: Int = 80) -> String {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var shown = lines.prefix(maximumLines).map { line in
            line.count > width ? String(line.prefix(width)) + "…" : String(line)
        }
        if PasteGuard.lineCount(text) > maximumLines { shown.append("…") }
        return shown.joined(separator: "\n")
    }
}
