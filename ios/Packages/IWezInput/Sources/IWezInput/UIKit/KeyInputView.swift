#if canImport(UIKit)
import IWezModel
import UIKit

/// The key-input view (§6.6): the first responder that takes the soft keyboard, the hardware
/// keyboard and paste for the pane on screen, and turns them into `InputItem`s.
/// - The soft keyboard goes through `SoftKeyboardMapper` with the latch's modifiers, and the
///   view's text traits turn off every correction (§6.6).
/// - It is a `UITextInput` with no document apart from marked text (§10.5 "dictation at the
///   cursor"): dictation's interim results and CJK composition stay local in a
///   `MarkedTextComposition` and are committed through the same `SoftKeyboardMapper` mapping,
///   once. The caret, and so the system's dictation and candidate UI, sits at the terminal
///   cursor that `caretRectProvider` reports.
/// - Hardware presses go through `handleHardwarePress` (`HardwareKeyMapper`). Cmd chords and
///   presses that send nothing go on to `super`, so the app's `UIKeyCommand`s (SwiftUI
///   `.commands`, §7.6) still fire; every other press is consumed and repeats while held, because
///   UIKit does not repeat presses.
/// - Return, Delete, Tab, Escape and the arrows are consumed the same way. UIKit hands a hardware
///   press to the first responder's `pressesBegan` before anything else: key commands (priority
///   ones included), text input and focus navigation see only the presses the responder chain
///   passes on to `super`. So the view declares no key commands of its own; a consumed press
///   already keeps the key from the system.
/// - Every key passes through the custom key mappings (§6.6) before it is sent.
/// - Paste (Cmd+V, an edit menu's Paste, and the accessory bar's paste key, whose edit menu's
///   Paste ends here) hands the pasteboard's text to `onPaste`; the UI confirms it per
///   `PasteGuard`. With no text but an image on the pasteboard it calls `onPasteImage` instead
///   (§10.5 image paste): text wins when the pasteboard holds both.
///
/// The accessory bar is the `inputAccessoryView` unless a hardware keyboard is attached (§7.5).
@MainActor
public final class KeyInputView: UIView, UITextInput {
    /// Delay before a held hardware key repeats, and the interval between repeats.
    public static let keyRepeatDelay: Duration = .milliseconds(400)
    public static let keyRepeatInterval: Duration = .milliseconds(50)

    public var onInput: ([InputItem]) -> Void = { _ in }
    /// Runs before the `onInput` of every hardware key press the view sends, so the UI can arm
    /// input first (§6.6: the first press arms input and is itself sent).
    public var onHardwareKeyPress: () -> Void = {}
    public var onPaste: (String) -> Void = { _ in }
    /// Paste with an image and no text on the pasteboard (§10.5); nil leaves images unpasteable.
    /// The receiver reads the pasteboard itself, during the paste action.
    public var onPasteImage: (() -> Void)?
    public var onComposer: () -> Void = {}
    public var onFirstResponderChange: (Bool) -> Void = { _ in }

    public var keyMappings: [KeyMapping] = []
    public let latch: ModifierLatch
    public private(set) lazy var accessoryBar = AccessoryBarView(
        latch: latch,
        onInput: { [weak self] items in self?.send(items) },
        onComposer: { [weak self] in self?.onComposer() },
        onPaste: { [weak self] in self?.paste(nil) }
    )

    /// The accessory bar's keys (§7.5); feed it from `InputSettings.accessoryBar`.
    public var accessoryBarConfiguration: AccessoryBarConfiguration {
        get { accessoryBar.configuration }
        set { accessoryBar.configuration = newValue }
    }

    /// The terminal cursor's rect in this view's coordinate space, or nil while it is off screen;
    /// the caret the system's dictation and candidate UI sit at (§10.5).
    public var caretRectProvider: (@MainActor () -> CGRect?)?

    /// Hides the accessory bar while a hardware keyboard is attached (§7.5); feed it from
    /// `HardwareKeyboardMonitor.isAttached`.
    public var hardwareKeyboardAttached = false {
        didSet {
            guard hardwareKeyboardAttached != oldValue, isFirstResponder else { return }
            reloadInputViews()
        }
    }

    // UITextInputTraits (§6.6).
    public var autocorrectionType: UITextAutocorrectionType = .no
    public var autocapitalizationType: UITextAutocapitalizationType = .none
    public var smartQuotesType: UITextSmartQuotesType = .no
    public var smartDashesType: UITextSmartDashesType = .no
    public var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    public var spellCheckingType: UITextSpellCheckingType = .no
    // Off too, so the system never inserts completions or rewrites text through
    // `replace(_:withText:)` in a `UITextInput`: a keystroke stays exactly one `insertText`.
    public var inlinePredictionType: UITextInlinePredictionType = .no
    public var writingToolsBehavior: UIWritingToolsBehavior = .none

    private var consumedPresses: Set<ObjectIdentifier> = []
    private var repeatingPress: ObjectIdentifier?
    private let repeater = KeyRepeater()
    private var composition = MarkedTextComposition()

    public init(latch: ModifierLatch = ModifierLatch()) {
        self.latch = latch
        super.init(frame: .zero)
        // No shortcuts bar over the soft keyboard or in the hardware keyboard's assistant strip.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("KeyInputView is built in code")
    }

    // MARK: Responder

    public override var canBecomeFirstResponder: Bool { true }

    /// §7.3: no text-editing gestures (three-finger undo, copy and paste) over the terminal.
    public override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    public override var inputAccessoryView: UIView? {
        hardwareKeyboardAttached ? nil : accessoryBar
    }

    @discardableResult
    public override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFirstResponderChange(true) }
        return became
    }

    @discardableResult
    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            stopRepeating()
            discardMarkedText()
            onFirstResponderChange(false)
        }
        return resigned
    }

    // MARK: UIKeyInput

    /// Always true, so `deleteBackward` keeps arriving (and repeating) with nothing typed locally.
    public var hasText: Bool { true }

    /// Receives one line per key event (agent runs only: the app sets it in Debug and Profile
    /// builds, never in Release, because the lines name the keys).
    public static var diagnostics: (@MainActor (String) -> Void)?

    /// Replaces any marked text and sends the text through the §6.6 mapping.
    public func insertText(_ text: String) {
        Self.diagnostics?("key-input insert-text scalars=\(text.unicodeScalars.count) newline=\(text == "\n" || text == "\r" ? "yes" : "no")")
        commit(composition.insertText(text))
    }

    /// Deletes within marked text locally; otherwise sends Backspace.
    public func deleteBackward() {
        if composition.deleteBackward() {
            Self.diagnostics?("key-input delete-backward marked")
            return
        }
        Self.diagnostics?("key-input delete-backward")
        send(SoftKeyboardMapper.itemsForDeleteBackward(modifiers: latch.consume()))
    }

    /// Committed text goes through the §6.6 soft-keyboard mapping with the latch's modifiers.
    private func commit(_ text: String) {
        send(SoftKeyboardMapper.items(forInsertText: text, modifiers: latch.consume()))
    }

    // MARK: Hardware keyboard

    /// Sends one hardware key press (§6.6, §7.6): `HardwareKeyMapper` maps it with the custom key
    /// mappings, and a press that sends runs `onHardwareKeyPress` (the UI arms input) and then
    /// `onInput` with its items. `pressesBegan` and the exercise send every press through here;
    /// the result says whether the press was consumed (`.send`) or goes on up the responder chain.
    @discardableResult
    public func handleHardwarePress(_ press: HardwareKeyPress) -> HardwareKeyResult {
        let result = HardwareKeyMapper.map(press, mappings: keyMappings)
        if let diagnostics = Self.diagnostics {
            let scalars = press.charactersIgnoringModifiers.unicodeScalars.map { String($0.value, radix: 16) }
            diagnostics(
                "key-input press hid=0x\(String(press.keyCode, radix: 16)) chars=\(scalars.joined(separator: ","))"
                    + " modifiers=\(press.modifiers.rawValue) result=\(result.diagnosticName)")
        }
        if case let .send(items) = result {
            onHardwareKeyPress()
            onInput(items)
        }
        return result
    }

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled: Set<UIPress> = []
        for press in presses {
            guard let key = press.key else {
                Self.diagnostics?("key-input press no-key")
                unhandled.insert(press)
                continue
            }
            switch handleHardwarePress(HardwareKeyPress(key)) {
            case .appCommand, .ignore:
                unhandled.insert(press)
            case let .send(items):
                let id = ObjectIdentifier(press)
                consumedPresses.insert(id)
                startRepeating(items, for: id)
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = finish(presses)
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = finish(presses)
        if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
    }

    /// Ends consumed presses; returns the ones `super` saw begin.
    private func finish(_ presses: Set<UIPress>) -> Set<UIPress> {
        presses.filter { press in
            let id = ObjectIdentifier(press)
            if id == repeatingPress { stopRepeating() }
            return consumedPresses.remove(id) == nil
        }
    }

    private func startRepeating(_ items: [InputItem], for press: ObjectIdentifier) {
        stopRepeating()
        repeatingPress = press
        repeater.start(delay: Self.keyRepeatDelay, interval: Self.keyRepeatInterval) { [weak self] in
            self?.onInput(items)
        }
    }

    private func stopRepeating() {
        repeater.stop()
        repeatingPress = nil
    }

    // MARK: Paste

    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            let pasteboard = UIPasteboard.general
            return pasteboard.hasStrings || (onPasteImage != nil && pasteboard.hasImages)
        }
        return super.canPerformAction(action, withSender: sender)
    }

    public override func paste(_ sender: Any?) {
        let pasteboard = UIPasteboard.general
        if pasteboard.hasStrings, let text = pasteboard.string, !text.isEmpty {
            onPaste(text)
        } else if pasteboard.hasImages, let onPasteImage {
            onPasteImage()
        }
    }

    // MARK: UITextInput (§10.5 "dictation at the cursor")

    // The document is the marked text alone, so positions are offsets into it (UTF-16) and every
    // rect the system asks for is the terminal cursor's.

    public weak var inputDelegate: (any UITextInputDelegate)?
    public var markedTextStyle: [NSAttributedString.Key: Any]?
    public private(set) lazy var tokenizer: any UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)

    public var markedTextRange: UITextRange? {
        guard composition.markedText != nil else { return nil }
        return KeyInputTextRange(NSRange(location: 0, length: composition.length))
    }

    public var selectedTextRange: UITextRange? {
        get { KeyInputTextRange(composition.selectedRange) }
        set { composition.select(newValue.map(Self.textRange) ?? NSRange(location: composition.length, length: 0)) }
    }

    /// Keeps the text local; nothing is sent until it is committed.
    public func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        Self.diagnostics?("key-input set-marked-text scalars=\(markedText?.unicodeScalars.count ?? 0)")
        composition.setMarkedText(markedText, selectedRange: selectedRange)
    }

    /// Commits the marked text through the §6.6 mapping.
    public func unmarkText() {
        guard let text = composition.unmarkText() else { return }
        Self.diagnostics?("key-input unmark-text scalars=\(text.unicodeScalars.count)")
        commit(text)
    }

    public func text(in range: UITextRange) -> String? {
        guard let markedText = composition.markedText else { return "" }
        let target = MarkedTextComposition.clamp(Self.textRange(range), to: composition.length)
        return (markedText as NSString).substring(with: target)
    }

    /// Edits marked text locally; with nothing marked, commits the text as `insertText` would.
    public func replace(_ range: UITextRange, withText text: String) {
        Self.diagnostics?("key-input replace scalars=\(text.unicodeScalars.count)")
        if let committed = composition.replace(Self.textRange(range), with: text) {
            commit(committed)
        }
    }

    public var beginningOfDocument: UITextPosition { KeyInputTextPosition(0) }
    public var endOfDocument: UITextPosition { KeyInputTextPosition(composition.length) }

    public func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        let from = Self.offset(of: fromPosition)
        let to = Self.offset(of: toPosition)
        return KeyInputTextRange(NSRange(location: min(from, to), length: abs(to - from)))
    }

    public func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        let target = Self.offset(of: position) + offset
        guard (0...composition.length).contains(target) else { return nil }
        return KeyInputTextPosition(target)
    }

    public func position(
        from position: UITextPosition,
        in direction: UITextLayoutDirection,
        offset: Int
    ) -> UITextPosition? {
        switch direction {
        case .left, .up: self.position(from: position, offset: -offset)
        default: self.position(from: position, offset: offset)
        }
    }

    public func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        let lhs = Self.offset(of: position)
        let rhs = Self.offset(of: other)
        return lhs < rhs ? .orderedAscending : lhs > rhs ? .orderedDescending : .orderedSame
    }

    public func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        Self.offset(of: toPosition) - Self.offset(of: from)
    }

    public func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        switch direction {
        case .left, .up: range.start
        default: range.end
        }
    }

    public func characterRange(
        byExtending position: UITextPosition,
        in direction: UITextLayoutDirection
    ) -> UITextRange? {
        let offset = Self.offset(of: position)
        return switch direction {
        case .left, .up: KeyInputTextRange(NSRange(location: 0, length: offset))
        default: KeyInputTextRange(NSRange(location: offset, length: max(composition.length - offset, 0)))
        }
    }

    public func baseWritingDirection(
        for position: UITextPosition,
        in direction: UITextStorageDirection
    ) -> NSWritingDirection {
        .natural
    }

    public func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    public func firstRect(for range: UITextRange) -> CGRect { terminalCaretRect }

    public func caretRect(for position: UITextPosition) -> CGRect { terminalCaretRect }

    public func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }

    public func closestPosition(to point: CGPoint) -> UITextPosition? {
        KeyInputTextPosition(NSMaxRange(composition.selectedRange))
    }

    public func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        range.end
    }

    public func characterRange(at point: CGPoint) -> UITextRange? { nil }

    private var terminalCaretRect: CGRect { caretRectProvider?() ?? .zero }

    /// Drops marked text left over when the view stops being first responder; it is never sent.
    private func discardMarkedText() {
        guard composition.markedText != nil else { return }
        inputDelegate?.textWillChange(self)
        composition.discard()
        inputDelegate?.textDidChange(self)
    }

    private static func offset(of position: UITextPosition) -> Int {
        (position as? KeyInputTextPosition)?.offset ?? 0
    }

    private static func textRange(_ range: UITextRange) -> NSRange {
        let start = offset(of: range.start)
        let end = offset(of: range.end)
        return NSRange(location: min(start, end), length: abs(end - start))
    }

    // MARK: Sending

    private func send(_ items: [InputItem]) {
        guard !items.isEmpty else { return }
        onInput(KeyMapping.resolve(items, with: keyMappings))
    }
}

/// A position in the key-input view's document (its marked text), in UTF-16 code units.
private final class KeyInputTextPosition: UITextPosition {
    let offset: Int

    init(_ offset: Int) {
        self.offset = offset
        super.init()
    }
}

/// A range in the key-input view's document (its marked text), in UTF-16 code units.
private final class KeyInputTextRange: UITextRange {
    let range: NSRange

    init(_ range: NSRange) {
        self.range = range
        super.init()
    }

    override var start: UITextPosition { KeyInputTextPosition(range.location) }
    override var end: UITextPosition { KeyInputTextPosition(NSMaxRange(range)) }
    override var isEmpty: Bool { range.length == 0 }
}

extension HardwareKeyResult {
    /// `app-command`, `ignore` or `send:<n>`, for the agent-run diagnostics.
    var diagnosticName: String {
        switch self {
        case .appCommand: "app-command"
        case .ignore: "ignore"
        case let .send(items): "send:\(items.count)"
        }
    }
}
#endif
