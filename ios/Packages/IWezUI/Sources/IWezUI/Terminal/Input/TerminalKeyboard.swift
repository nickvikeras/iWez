#if canImport(UIKit)
import IWezInput
import IWezModel
import SwiftUI
import UIKit

/// The terminal screen's UIKit input pieces (DESIGN §6.6, §7.5): one `KeyInputView` with its
/// `ModifierLatch`, the accessory bar docked at the bottom while the keyboard is hidden, and the
/// hardware and soft keyboard monitors. Everything they produce goes to the screen's
/// `TerminalInputController`. The views and monitors are made on first use, so a screen value
/// SwiftUI builds and throws away costs nothing.
@MainActor
final class TerminalKeyboard {
    let input: TerminalInputController
    /// Cmd+C and the Edit menu's Copy while the terminal is focused (§7.6: the visible rows).
    var onCopy: @MainActor () -> Void = {}
    /// The system's Close (Cmd+W) while the terminal is focused: Close pane… (§7.6, §7.10 asks first).
    var onClose: @MainActor () -> Void = {}
    /// Cmd+V, the Edit menu's Paste and the accessory bar's paste key with an image and no text on
    /// the pasteboard (§10.5).
    var onPasteImage: @MainActor () -> Void = {}

    private(set) lazy var keyInput: KeyInputView = makeKeyInput()
    /// Shares the key-input view's latch, so a modifier tapped on either bar applies to the next key.
    private(set) lazy var dockedBar: AccessoryBarView = makeDockedBar()
    private(set) lazy var hardwareMonitor = HardwareKeyboardMonitor()
    private(set) lazy var softMonitor = SoftKeyboardMonitor()

    init(input: TerminalInputController) {
        self.input = input
    }

    /// The height of the keyboard frame inside the screen, 0 while none shows; observable through
    /// the monitor.
    var keyboardFrameHeight: CGFloat { softMonitor.visibleHeight }

    /// Makes the key-input view first responder: the soft keyboard rises, or, with a hardware
    /// keyboard, the next key press arms input (§6.6). Does nothing under the app lock's cover.
    func focusTerminal() {
        guard !isCoveredByAppLock else { return }
        keyInput.becomeFirstResponder()
    }

    /// Lowers the soft keyboard, or stops a hardware keyboard typing into the terminal.
    func unfocusTerminal() {
        keyInput.resignFirstResponder()
    }

    /// The app lock covers the screen (§6.3): the lock itself or a background trip's concealment.
    /// Its content stays mounted underneath, so the key-input view could still take a hardware
    /// keyboard's keys, Cmd+C and Cmd+V.
    private(set) var isCoveredByAppLock = false
    /// The lock itself covers the screen, not a background trip's concealment.
    private var isLockedByAppLock = false

    /// The app lock's cover over the screen changed. While `covered` the terminal sends, pastes and
    /// copies nothing and never takes first responder. When the lock itself comes (`locked`) the
    /// terminal gives up first responder; a background trip's concealment leaves it, so the soft
    /// keyboard comes back with the app as the system brings it. When the cover lifts, only a
    /// hardware keyboard takes the terminal back (`HardwareKeyboardAutoFocus`): raising the soft
    /// keyboard arms input (§6.6), which needs the user's tap. Called from a view update, so the
    /// responder changes wait for the update to end.
    func setAppLock(covered: Bool, locked: Bool) {
        let resigns = locked && !isLockedByAppLock
        let lifted = !covered && isCoveredByAppLock
        isCoveredByAppLock = covered
        isLockedByAppLock = locked
        guard resigns || lifted else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if resigns, self.isLockedByAppLock { self.unfocusTerminal() }
            if lifted, !self.isCoveredByAppLock { self.focusIfHardwareKeyboard(on: .appLockLifted) }
        }
    }

    /// With a hardware keyboard attached the terminal takes first responder when it is on screen
    /// and the user is not typing elsewhere (`HardwareKeyboardAutoFocus`), so the first key press
    /// arms input and is sent (§6.6).
    func focusIfHardwareKeyboard(on occasion: HardwareKeyboardAutoFocus.Occasion) {
        let window = keyInput.window
        let presented = window?.rootViewController?.presentedViewController
        let rule = HardwareKeyboardAutoFocus(
            hardwareKeyboardAttached: keyInput.hardwareKeyboardAttached, terminalInWindow: window != nil,
            terminalFocused: keyInput.isFirstResponder,
            presentationShown: presented.map { !$0.isBeingDismissed } ?? false,
            otherTextInputFocused: otherTextInputFocused,
            coveredByAppLock: isCoveredByAppLock)
        guard rule.takesFocus(on: occasion) else { return }
        focusTerminal()
    }

    /// Whether a text input other than the key-input view is first responder in the key-input
    /// view's window: a sidebar field, or a field in a sheet presented in the same window.
    var otherTextInputFocused: Bool {
        keyInput.window.map(otherTextInputIsFirstResponder(in:)) ?? false
    }

    private func otherTextInputIsFirstResponder(in view: UIView) -> Bool {
        if view !== keyInput, view is UIKeyInput, view.isFirstResponder { return true }
        return view.subviews.contains { otherTextInputIsFirstResponder(in: $0) }
    }

    /// Feeds the key-input view (no accessory bar over a hardware keyboard, §7.5) and the arming.
    func setHardwareKeyboardAttached(_ attached: Bool) {
        keyInput.hardwareKeyboardAttached = attached
        input.setHardwareKeyboardAttached(attached)
        if attached { focusIfHardwareKeyboard(on: .keyboardAttached) }
    }

    /// While the app lock covers the screen the key-input view sends, pastes and opens nothing,
    /// should it still be first responder (§6.3).
    private func makeKeyInput() -> KeyInputView {
        let view = KeyInputView()
        view.onInput = { [weak self, weak input] items in
            guard self?.isCoveredByAppLock == false else { return }
            input?.input(items)
        }
        view.onHardwareKeyPress = { [weak self, weak input] in
            guard let self, !self.isCoveredByAppLock else { return }
            self.hardwareMonitor.keyPressed()
            input?.hardwareKeyPressed()
        }
        view.onPaste = { [weak self, weak input] text in
            guard self?.isCoveredByAppLock == false else { return }
            input?.paste(text)
        }
        view.onPasteImage = { [weak self] in
            guard let self, !self.isCoveredByAppLock else { return }
            self.onPasteImage()
        }
        view.onComposer = { [weak self, weak input] in
            guard self?.isCoveredByAppLock == false else { return }
            input?.openComposer()
        }
        view.onFirstResponderChange = { [weak input] focused in input?.setTerminalFocused(focused) }
        return view
    }

    /// The docked bar applies the custom key mappings itself; the key-input view does so for the
    /// bar over the keyboard. Its paste key's Paste goes through the key-input view's, as the
    /// bar's over the keyboard does.
    private func makeDockedBar() -> AccessoryBarView {
        AccessoryBarView(
            latch: keyInput.latch,
            onInput: { [weak input] items in
                guard let input else { return }
                input.input(KeyMapping.resolve(items, with: input.keyMappings))
            },
            onComposer: { [weak input] in input?.openComposer() },
            onPaste: { [weak self] in self?.keyInput.paste(nil) }
        )
    }
}

/// Puts the key-input view in the window (it must be there to become first responder) outside
/// the paged pane view, so paging keeps the keyboard up. Takes no touches. Tells the keyboard
/// whether the app lock covers the screen, before the view first reaches a window.
struct TerminalKeyInputHost: UIViewRepresentable {
    let keyboard: TerminalKeyboard
    /// Properties, so covering or uncovering the screen updates it.
    @Environment(\.isCoveredByAppLock) private var isCoveredByAppLock
    @Environment(\.isLockedByAppLock) private var isLockedByAppLock

    func makeUIView(context: Context) -> TerminalKeyInputHostView {
        let view = TerminalKeyInputHostView(keyboard: keyboard)
        view.reportAppLock(covered: isCoveredByAppLock, locked: isLockedByAppLock)
        return view
    }

    func updateUIView(_ view: TerminalKeyInputHostView, context: Context) {
        view.reportAppLock(covered: isCoveredByAppLock, locked: isLockedByAppLock)
    }
}

/// The key-input view's superview, so it is next in the responder chain: it takes Copy (Cmd+C)
/// for the terminal, which copies the pane view's selection, or the visible rows without one
/// (§7.6, §10.5), except under the app lock's cover (§6.3); and the system's Close (Cmd+W on
/// iPadOS 26 and later), which asks to close the pane (§7.6 Cmd+W, §7.10) and never closes the
/// window, and under the cover does nothing.
final class TerminalKeyInputHostView: UIView {
    private let keyboard: TerminalKeyboard
    /// The app lock's cover as SwiftUI last reported it; the keyboard hears its changes only.
    private var reportedAppLock: (covered: Bool, locked: Bool)?

    init(keyboard: TerminalKeyboard) {
        self.keyboard = keyboard
        super.init(frame: .zero)
        accessibilityElementsHidden = true
        keyboard.keyInput.removeFromSuperview()
        keyboard.keyInput.frame = .zero
        addSubview(keyboard.keyInput)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// SwiftUI's `isCoveredByAppLock` and `isLockedByAppLock` for the screen; a change reaches the
    /// keyboard.
    func reportAppLock(covered: Bool, locked: Bool) {
        if let reportedAppLock, reportedAppLock == (covered, locked) { return }
        reportedAppLock = (covered, locked)
        keyboard.setAppLock(covered: covered, locked: locked)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    // Hidden from VoiceOver always (`accessibilityElementsHidden`); under the app lock's cover
    // (§6.3) the key-input view is no child for automation either.
    override var accessibilityElements: [Any]? {
        get { keyboard.isCoveredByAppLock ? [] : super.accessibilityElements }
        set { super.accessibilityElements = newValue }
    }

    override var automationElements: [Any]? {
        get { keyboard.isCoveredByAppLock ? [] : super.automationElements }
        set { super.automationElements = newValue }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        // After this layout pass, once the whole screen is in the window.
        Task { @MainActor [keyboard] in keyboard.focusIfHardwareKeyboard(on: .terminalAppeared) }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(copy(_:)) { return !keyboard.isCoveredByAppLock }
        // Claimed under the cover too: a refusal would pass the Close on to the window scene.
        if action == #selector(performClose(_:)) { return window != nil }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
        guard !keyboard.isCoveredByAppLock else { return }
        keyboard.onCopy()
    }

    /// The responder chain offers the system's Close to the focused terminal before the window
    /// scene: it does what the Pane menu's Close pane… does, and the window stays.
    override func performClose(_ sender: Any?) {
        let covered = keyboard.isCoveredByAppLock
        KeyInputView.diagnostics?("command close via=performClose covered=\(covered ? "yes" : "no")")
        guard !covered else { return }
        keyboard.onClose()
    }
}

/// The accessory bar docked at the bottom of the terminal while input is wanted without the
/// soft keyboard (§6.6 the ⌨︎ button, §7.3).
struct DockedAccessoryBar: UIViewRepresentable {
    let keyboard: TerminalKeyboard

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        let bar = keyboard.dockedBar
        bar.removeFromSuperview()
        bar.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.topAnchor.constraint(equalTo: container.topAnchor),
            bar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        container.accessibilityIdentifier = "terminal.accessoryBar"
        return container
    }

    func updateUIView(_ view: UIView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? UIView.layoutFittingExpandedSize.width, height: AccessoryBarView.height)
    }
}
#endif
