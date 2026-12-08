import Foundation
import IWezInput
import IWezModel

/// What the app gives an agent-run exercise (`-iwez.exercise`, DESIGN §10.4 M1 checks): whether
/// agent-run options are allowed in this build, where `Documents/` is (the exercise writes its
/// expected PDU list under `Documents/traces/` and reads the session script's screenshot
/// acknowledgements there), the longest wait of each pause (`-iwez.exercisePauseMs`; nil keeps
/// the runner's default), and the app's event log.
public struct ExerciseContext: Sendable {
    public var agentRunOptionsAllowed: Bool
    public var documentsDirectory: URL
    /// The longest wait of each `exercise pause` for its acknowledgement; nil keeps the default.
    public var pauseTimeout: Duration?
    /// Writes one event line (`exercise …`) to the app's log.
    public var log: @MainActor @Sendable (String) -> Void

    public init(
        agentRunOptionsAllowed: Bool, documentsDirectory: URL, pauseTimeout: Duration? = nil,
        log: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.agentRunOptionsAllowed = agentRunOptionsAllowed
        self.documentsDirectory = documentsDirectory
        self.pauseTimeout = pauseTimeout
        self.log = log
    }
}

/// One non-read PDU an exercise expects the core to send, in `scripts/pdu-trace-check.sh
/// --expect` terms (§4.3 input and action classes). A `SetPaneZoomed` carries its direction, as
/// the trace does (`zoomed=true|false`, §10.6).
enum ExercisePDU: Sendable, Hashable {
    case setClientID
    case sendKeyDown
    case sendPaste
    case writeToPane
    case sendMouseEvent
    case spawnV2
    case splitPane
    case killPane
    case tabTitleChanged
    case renameWorkspace
    case setFocusedPane
    /// `SetPaneZoomed` with `zoomed: true`: resize to phone's zoom.
    case setPaneZoomedOn
    /// `SetPaneZoomed` with `zoomed: false`: the restore of a resize to phone.
    case setPaneZoomedOff
    case resize

    /// Resize to phone: the zoom, then the `Resize` its reply lets follow (§10.6).
    static let resizeToPhonePDUs: [ExercisePDU] = [.setPaneZoomedOn, .resize]
    /// The restore of a resize to phone: the unzoom, which gives the tab's panes their sizes back.
    static let restorePaneSizePDUs: [ExercisePDU] = [.setPaneZoomedOff]

    /// The message one input item goes out as.
    init(_ item: InputItem) {
        switch item {
        case .key: self = .sendKeyDown
        case .paste: self = .sendPaste
        case .write: self = .writeToPane
        case .wheel: self = .sendMouseEvent
        }
    }

    /// The messages one action goes out as, in order: two for resize to phone, one for any other.
    static func pdus(for action: PaneAction) -> [ExercisePDU] {
        switch action {
        case .spawnTab, .spawnWorkspace: [.spawnV2]
        case .split: [.splitPane]
        case .killPane: [.killPane]
        case .renameTab: [.tabTitleChanged]
        case .renameWorkspace: [.renameWorkspace]
        case .showOnDesktop: [.setFocusedPane]
        case .resizeToPhone: resizeToPhonePDUs
        case .restorePaneSize: restorePaneSizePDUs
        }
    }

    /// The PDU's name in the trace.
    var name: String {
        switch self {
        case .setClientID: "SetClientId"
        case .sendKeyDown: "SendKeyDown"
        case .sendPaste: "SendPaste"
        case .writeToPane: "WriteToPane"
        case .sendMouseEvent: "SendMouseEvent"
        case .spawnV2: "SpawnV2"
        case .splitPane: "SplitPane"
        case .killPane: "KillPane"
        case .tabTitleChanged: "TabTitleChanged"
        case .renameWorkspace: "RenameWorkspace"
        case .setFocusedPane: "SetFocusedPane"
        case .setPaneZoomedOn, .setPaneZoomedOff: "SetPaneZoomed"
        case .resize: "Resize"
        }
    }

    var isInput: Bool {
        switch self {
        case .setClientID, .sendKeyDown, .sendPaste, .writeToPane, .sendMouseEvent: true
        default: false
        }
    }

    /// `SetFocusedPane` goes on its own short-lived session (§4.3).
    var isSideSession: Bool { self == .setFocusedPane }

    /// `pdu=<Name> class=<input|action>[ session=side| zoomed=true| zoomed=false]`.
    var expectLine: String {
        let field = switch self {
        case .setFocusedPane: " session=side"
        case .setPaneZoomedOn: " zoomed=true"
        case .setPaneZoomedOff: " zoomed=false"
        default: ""
        }
        return "pdu=\(name) class=\(isInput ? "input" : "action")" + field
    }
}

/// The non-read PDUs of one exercise run, in order. The main session's `SetClientId` goes once,
/// before its first input or action message (§4.3); the side session's `SetFocusedPane` needs none.
struct ExerciseExpectedPDUs: Sendable, Hashable {
    private(set) var pdus: [ExercisePDU] = []

    /// One message per item, in order.
    mutating func send(_ items: [InputItem]) {
        for item in items { append(ExercisePDU(item)) }
    }

    mutating func act(_ pdu: ExercisePDU) {
        append(pdu)
    }

    private mutating func append(_ pdu: ExercisePDU) {
        if !pdu.isSideSession, !pdus.contains(.setClientID) { pdus.append(.setClientID) }
        pdus.append(pdu)
    }

    /// The `--expect` file: a comment line, then one line per PDU.
    func fileText(comment: String) -> String {
        (["# " + comment] + pdus.map(\.expectLine)).joined(separator: "\n") + "\n"
    }
}

/// One soft-keyboard call an exercise makes on the key-input view (`UIKeyInput`, §6.6).
enum SoftKeyboardCall: Sendable, Hashable {
    case insertText(String)
    case deleteBackward

    /// The items the call produces with no latched modifiers, before custom key mappings.
    var items: [InputItem] {
        switch self {
        case let .insertText(text): SoftKeyboardMapper.items(forInsertText: text, modifiers: [])
        case .deleteBackward: SoftKeyboardMapper.itemsForDeleteBackward(modifiers: [])
        }
    }
}

/// The M1 exercise (`-iwez.exercise m1`): the fixed text, keys and names it uses, and the PDUs
/// they produce. Nothing here names a program; the text is inert in a shell and in the key-echo
/// fixture alike.
enum M1ExercisePlan {
    static let name = "m1"

    /// Typed through the soft keyboard's `insertText`, one character at a time: each is one
    /// scalar, so each goes out as `SendKeyDown` (§6.6).
    static let typedText = "echo m1-typed"
    /// What the soft keyboard inserts for a prediction or dictation after `typedText`: several
    /// scalars in one `insertText`, so one `SendPaste`. `deleteBackward` then takes back its
    /// trailing space as `Backspace`, and `"\n"` is Enter (§6.6).
    static let insertedPrediction = " m1-dictated "
    /// The type-text step's soft-keyboard calls, in order; together they cover every §6.6 row.
    static let typeTextCalls: [SoftKeyboardCall] =
        typedText.map { .insertText(String($0)) } + [.insertText(insertedPrediction), .deleteBackward, .insertText("\n")]
    /// Ctrl+U, Up and Option+b, as `UIKey` reports them. A press makes the app take a hardware
    /// keyboard as attached from then on (`HardwareKeyboardMonitor.keyPressed()`), which hides the
    /// docked accessory bar (§7.5), so these keys go after the docked-bar step.
    static let hardwareKeys: [HardwareKeyPress] = [
        HardwareKeyPress(keyCode: 0x18, characters: "\u{15}", charactersIgnoringModifiers: "u", modifiers: [.control]),
        HardwareKeyPress(keyCode: 0x52, characters: "", charactersIgnoringModifiers: "", modifiers: [.numericPad]),
        HardwareKeyPress(keyCode: 0x05, characters: "∫", charactersIgnoringModifiers: "b", modifiers: [.option]),
    ]
    static let shortPaste = "m1-paste-short"
    /// Eight lines, over `PasteGuard.maximumLines`, so the paste asks first.
    static let longPaste = (1...8).map { "m1-paste-long-\($0)" }.joined(separator: "\n")
    static let keyRowKey = KeyRowKey.digit1
    /// The copy sheet's "Copy last N lines" count: a preset, and more lines than the exercise
    /// panes' viewports hold, so the sheet fetches scrollback (`GetLines`) first.
    static let copyLastLines = 200
    static let composerInsert = "m1-composer-insert"
    static let composerSend = "m1-composer-send"
    static let tabTitle = "m1-renamed-tab"
    static let workspaceName = "m1ex"
    static let renamedWorkspace = "m1ex-renamed"

    /// The items the type-text step produces through the key-input view.
    static func typedItems(keyMappings: [KeyMapping]) -> [InputItem] {
        KeyMapping.resolve(typeTextCalls.flatMap(\.items), with: keyMappings)
    }

    /// The items the hardware keys produce; a key that maps to nothing produces none.
    static func hardwareItems(keyMappings: [KeyMapping]) -> [InputItem] {
        hardwareKeys.flatMap { press -> [InputItem] in
            if case let .send(items) = HardwareKeyMapper.map(press, mappings: keyMappings) { return items }
            return []
        }
    }

    /// The key row tap's items (the row applies the mappings too).
    static func keyRowItems(keyMappings: [KeyMapping]) -> [InputItem] {
        keyRowKey.item.map { KeyMapping.resolve([$0], with: keyMappings) } ?? []
    }

    /// Every non-read PDU a complete run sends, in the order of its steps. Closing the new tab
    /// kills its one pane.
    static func expectedPDUs(keyMappings: [KeyMapping]) -> ExerciseExpectedPDUs {
        var expected = ExerciseExpectedPDUs()
        expected.send(typedItems(keyMappings: keyMappings))
        expected.send([.paste(shortPaste)])
        expected.send([.paste(longPaste)])
        expected.send(keyRowItems(keyMappings: keyMappings))
        expected.send(ComposerSend.insert.items(for: composerInsert))
        expected.send(ComposerSend.send.items(for: composerSend))
        expected.send(hardwareItems(keyMappings: keyMappings))
        for pdu: ExercisePDU in [
            .spawnV2, .splitPane, .splitPane, .tabTitleChanged, .spawnV2, .renameWorkspace, .setFocusedPane,
            .killPane, .killPane,
        ] {
            expected.act(pdu)
        }
        return expected
    }
}

/// The steps of the M1 exercise, in run order; the raw value is the log's `step=`.
enum M1ExerciseStep: String, CaseIterable, Sendable {
    case arm
    case typeText = "type-text"
    case pasteShort = "paste-short"
    case pasteLongConfirm = "paste-long-confirm"
    case keyRowOnce = "key-row-once"
    case composerInsert = "composer-insert"
    case composerSend = "composer-send"
    case hardwareKeys = "hardware-keys"
    case copySheet = "copy-sheet"
    case disarm
    case newTab = "new-tab"
    case splitRight = "split-right"
    case splitDown = "split-down"
    case renameTab = "rename-tab"
    case newWorkspace = "new-workspace"
    case renameWorkspace = "rename-workspace"
    case showOnDesktop = "show-on-desktop"
    case closePane = "close-pane"
    case closeTab = "close-tab"
}

/// The M2 exercise (`-iwez.exercise m2`, DESIGN §10.5, §12.1): the fixture text it looks for, the
/// text and keys it sends, and the PDUs they produce. The session scripts print the same fixture
/// text into the `text` pane (`scripts/m2-fixtures.sh text`). Nothing here names a program.
///
/// Fixture panes, besides the launch pane (`-iwez.openPane`, a key-echo pane): the roles of
/// `-iwez.exercisePanes`. `text` (required) is an 80-column pane showing ``textLines``; `mouse`
/// (a mouse-grabbing byte echo, `fixtures/mouse.pl`, with scrollback above it) is the wheel
/// step's pane, and `split` (one pane of a three-pane tab) the splits step's.
enum M2ExercisePlan {
    static let name = "m2"

    /// The role of the pane the text steps use.
    static let textRole = "text"
    /// The role of the mouse-grabbing pane the wheel step drags on.
    static let mouseRole = "mouse"
    /// The role of one pane of the three-pane tab the splits step shows.
    static let splitRole = "split"
    /// Roles the start line logs when the launch names them.
    static let loggedRoles = ["text", "mouse", "split"]

    /// The wheel notches the armed drag on the mouse pane turns: its travel is this many cell
    /// heights and half of one more, so exactly this many `SendMouseEvent` go out (§7.3, §4.3).
    static let wheelNotches = 3
    /// The cells of travel of the unarmed drag on the mouse pane: local scrollback only.
    static let scrollCells = 6
    /// What the first window pastes into the launch pane while it holds the pane's lock, before
    /// the second window opens (§7.7).
    static let windowHeldText = "m2-window-held"
    /// What the second window pastes into the launch pane once it holds the pane's lock (§7.7).
    static let windowClaimText = "m2-window-last"
    /// What the first window tries to send once the second holds the pane: refused.
    static let windowRefusedText = "m2-window-first"
    /// A pinch scale well below fit-width from any §7.4 default size (the pinch-overview step).
    static let pinchScale: CGFloat = 0.3

    /// A word alone between blanks on a row of the text pane: the long-press selects exactly it.
    static let selectWord = "m2word"
    /// One logical line of 327 columns without blanks, so the 80-column text pane wraps it over
    /// five rows and the Reader must join them back into one line.
    static let longLine = "m2-long:" + (1...80).map { String(format: "%03d", $0) }.joined(separator: ".")
    /// Wide characters (two columns each) and emoji: the Reader must show each once.
    static let wideLine = "m2-wide:漢字かなカナ😀🍣"
    /// Everything the text pane prints, one entry per line.
    static let textLines = ["m2 text fixture", "select \(selectWord) here", longLine, wideLine]

    /// The saved command (§7.11): one placeholder, rendered with ``savedCommandValues``.
    static let savedCommand = SavedCommand(name: "m2 exercise", template: "m2-saved {name} end")
    static let savedCommandValues = ["name": "iwez"]
    /// The accessory bar key whose swipe-up alternate the exercise sends (§7.5).
    static let swipeKey = AccessoryBarKey.hyphen
    /// The alternate the exercise's customized bar gives ``swipeKey`` in place of the default `_`.
    static let swipeAlternate = AccessoryBarKey.tilde
    /// The key the exercise's customized bar moves from the scrolling keys to the fixed ones.
    static let movedAccessoryKey = AccessoryBarKey.controlC

    /// `bar` customized as the Settings accessory-bar section does it (§7.5 M2): the bar gets
    /// ``swipeKey`` and ``movedAccessoryKey`` if it lacks them, ``movedAccessoryKey`` goes to the
    /// fixed keys and ``swipeKey``'s alternate becomes ``swipeAlternate``. The swipe-up step runs on
    /// this bar, so its expected list is built from it.
    static func customizedAccessoryBar(_ bar: AccessoryBarConfiguration) -> AccessoryBarConfiguration {
        var customized = bar
        for key in [swipeKey, movedAccessoryKey] where customized.group(of: key) == nil {
            customized.add(key, to: .scrollable)
        }
        customized.move(movedAccessoryKey, to: .fixed)
        customized.setAlternate(swipeAlternate, for: swipeKey)
        return customized
    }

    /// The D-pad gestures, in order: a swipe right (one arrow), a drag left held for
    /// ``dPadDragHold`` (the first arrow, then its repeats), and a tap (nothing).
    static let dPadSwipe = DPadDirection.right
    static let dPadDrag = DPadDirection.left
    /// Past `DPadTracker.repeatDelay` (300 ms), so the drag repeats at least once. Repeats run on
    /// real time, so the arrows a drag sends are counted from the key-echo pane afterwards
    /// (``keyEchoArrows(in:)``) and go into the expected list then.
    static let dPadDragHold: Duration = .milliseconds(400)
    /// The fewest arrows the held drag must send: the first and one repeat.
    static let dPadDragMinimumArrows = 2
    /// Dictation's interim result (marked text, never sent), then the phrase it commits.
    static let dictationInterim = "m2 dict"
    static let dictationPhrase = "m2 dictated phrase"

    /// The rendered saved command.
    static var savedCommandText: String {
        SavedCommandTemplate(savedCommand.template).render(values: savedCommandValues)
    }

    /// A saved command goes out as a paste, then Enter, under a one-shot grant (§7.11).
    static func savedCommandItems(_ text: String) -> [InputItem] {
        [.paste(text), .key(.enter, [])]
    }

    /// What the swipe-up on ``swipeKey`` sends on `bar`, through the docked bar's key mappings;
    /// nil when the bar has no such key with an alternate.
    static func swipeItems(bar: AccessoryBarConfiguration, keyMappings: [KeyMapping]) -> [InputItem]? {
        guard let item = (bar.fixed + bar.scrollable).first(where: { $0.key == swipeKey }),
              let action = item.action(afterTouchMovedBy: CGPoint(x: 0, y: -2 * AccessoryKeySwipe.minimumRise), liftedOnKey: false),
              item.alternate != nil
        else { return nil }
        return KeyMapping.resolve(action.items(adding: []), with: keyMappings)
    }

    /// The D-pad's arrows: one for the swipe, `dragArrows` for the drag, none for the tap.
    static func dPadItems(keyMappings: [KeyMapping], dragArrows: Int) -> [InputItem] {
        let arrows = [dPadSwipe] + Array(repeating: dPadDrag, count: max(dragArrows, 0))
        return KeyMapping.resolve(arrows.flatMap { $0.key.action.items(adding: []) }, with: keyMappings)
    }

    /// The bytes a byte-echo pane's lines show (`fixtures/keys.pl`, `fixtures/mouse.pl`: one
    /// `k<hex> …` line per byte received), in order; other lines are skipped.
    static func echoedBytes(in lines: [String]) -> [UInt8] {
        lines.compactMap { line -> UInt8? in
            guard line.hasPrefix("k"), line.count >= 3 else { return nil }
            return UInt8(line.dropFirst().prefix(2), radix: 16)
        }
    }

    /// The arrow keys among a key-echo pane's lines: ESC, then `[` or `O`, then `A`…`D`. A
    /// bracketed paste's ESC [ 2 0 0 ~ markers are not arrows. The step takes the difference of
    /// two counts, before and after a gesture.
    static func keyEchoArrows(in lines: [String]) -> Int {
        let bytes = echoedBytes(in: lines)
        guard bytes.count >= 3 else { return 0 }
        return (0...(bytes.count - 3)).filter { i in
            bytes[i] == 0x1B && (bytes[i + 1] == 0x5B || bytes[i + 1] == 0x4F) && (0x41...0x44).contains(bytes[i + 2])
        }.count
    }

    /// The wheel reports among a mouse-echo pane's lines (`fixtures/mouse.pl`, SGR encoding): the
    /// complete `ESC [ < 64|65 ; column ; row M` sequences, each one notch.
    static func wheelEvents(in lines: [String]) -> Int {
        let text = String(decoding: echoedBytes(in: lines), as: UTF8.self)
        return text.matches(of: #/\x1B\[<6[45];[0-9]+;[0-9]+M/#).count
    }

    /// The committed dictation phrase, as the key-input view's `insertText` mapping sends it.
    static func dictationItems(keyMappings: [KeyMapping]) -> [InputItem] {
        KeyMapping.resolve(SoftKeyboardCall.insertText(dictationPhrase).items, with: keyMappings)
    }

    /// The armed drag's wheel notches: a finger moving down turns the wheel up (§7.3 natural
    /// scrolling), one item per notch.
    static var wheelItems: [InputItem] {
        WheelNotches.items(.up, count: wheelNotches, at: (column: 0, row: 0))
    }

    /// The vertical content offsets that bring every part of a scroll view's content into its
    /// viewport, top to bottom, half a viewport apart, the last one at the bottom: the overview
    /// step scrolls its lazy grid through them so every card is made and drawn (§10.5).
    static func scrollOffsets(
        contentHeight: CGFloat, viewportHeight: CGFloat, insetTop: CGFloat, insetBottom: CGFloat
    ) -> [CGFloat] {
        let top = -insetTop
        let bottom = max(top, contentHeight + insetBottom - viewportHeight)
        guard viewportHeight > 0 else { return [top] }
        let step = viewportHeight / 2
        var offsets = Array(stride(from: top, to: bottom, by: step))
        offsets.append(bottom)
        return offsets
    }

    /// Every non-read PDU a complete run sends, in step order, with the held D-pad drag's
    /// `dPadDragArrows` counted by the run and `windowPastes`, the texts the multi-window step's
    /// windows pasted, in order (it runs only where the app has several scenes). Selection, the
    /// copy sheet, the Reader, paging, the overview, splits, both prototype gestures and the focus
    /// guards send none (§4.3 reads only; focus is local, §7.7; nothing under the app lock, §6.3);
    /// the wheel step sends its notches, image paste the uploaded file's path.
    static func expectedPDUs(
        keyMappings: [KeyMapping], accessoryBar: AccessoryBarConfiguration, dPadDragArrows: Int,
        windowPastes: [String]
    ) -> ExerciseExpectedPDUs {
        var expected = ExerciseExpectedPDUs()
        for step in M2ExerciseStep.allCases {
            switch step {
            case .renderMetal, .selectWord, .selectVisible, .copySheetFromMenu, .readerOpen, .paneCycle, .overview,
                 .splits, .tabSwipe, .pinchOverview, .focusGuards:
                break
            case .savedCommand:
                expected.send(savedCommandItems(savedCommandText))
            case .accessorySwipeUp:
                expected.send(swipeItems(bar: accessoryBar, keyMappings: keyMappings) ?? [])
            case .accessoryDPad:
                expected.send(dPadItems(keyMappings: keyMappings, dragArrows: dPadDragArrows))
            case .dictationMarkedText:
                expected.send(dictationItems(keyMappings: keyMappings))
            case .wheel:
                expected.send(wheelItems)
            case .imagePaste:
                // The path, known once uploaded; one paste whatever it is.
                expected.send([.paste("")])
            case .multiWindowLock:
                for text in windowPastes { expected.send([.paste(text)]) }
            }
        }
        return expected
    }
}

/// The steps of the M2 exercise, in run order; the raw value is the log's `step=`. A step is one
/// case here, one branch of `ExerciseRunner.perform(_:screen:launch:text:measured:)`, one branch of
/// `M2ExercisePlan.expectedPDUs`, and one entry of `scripts/m2-exercise-check.sh`'s step list.
enum M2ExerciseStep: String, CaseIterable, Sendable {
    case renderMetal = "render-metal"
    case selectWord = "select-word"
    case selectVisible = "select-visible"
    case copySheetFromMenu = "copy-sheet-from-menu"
    case readerOpen = "reader-open"
    case savedCommand = "saved-command"
    case accessorySwipeUp = "accessory-swipe-up"
    case accessoryDPad = "accessory-dpad"
    case dictationMarkedText = "dictation-marked-text"
    case paneCycle = "pane-cycle"
    case wheel
    case imagePaste = "image-paste"
    case overview
    case splits
    case multiWindowLock = "multi-window-lock"
    case tabSwipe = "tab-swipe"
    case pinchOverview = "pinch-overview"
    /// Sends nothing: a keyboard reported under the composer or the palette, and the app lock's
    /// cover (§6.3, §6.6).
    case focusGuards = "focus-guards"
}

/// The M3 exercise (`-iwez.exercise m3`, DESIGN §10.6, §7.10, E6, U11): resize to phone and its
/// restore, through the pane menu's item, its confirmation, the header chip and leaving the pane.
///
/// Fixture panes: the launch pane (`-iwez.openPane`) is the active pane of a two-pane tab, and
/// the role `other` of `-iwez.exercisePanes` (required) is that tab's other, inactive pane.
enum M3ExercisePlan {
    static let name = "m3"

    /// The role of the launch pane's tab's other pane.
    static let otherRole = "other"

    /// How long each confirmed resize holds the phone size before the exercise goes on: three
    /// periods of the session scripts' 0.5 s mux samples, so the samples show each resize
    /// (`mux/phone-size-seen` of scripts/m3-exercise-check.sh checks both).
    static let phoneSizeHold: Duration = .milliseconds(1500)

    /// Every non-read PDU a complete run sends, in step order: the confirmed resize's zoom and
    /// `Resize`, the restore on leaving the pane, then a second resize and the chip's restore.
    static func expectedPDUs() -> ExerciseExpectedPDUs {
        var expected = ExerciseExpectedPDUs()
        for step in M3ExerciseStep.allCases {
            let pdus: [ExercisePDU] = switch step {
            case .offer, .resizeCancel: []
            case .resizeConfirm: ExercisePDU.resizeToPhonePDUs
            case .restoreLeave: ExercisePDU.restorePaneSizePDUs
            case .restoreChip: ExercisePDU.resizeToPhonePDUs + ExercisePDU.restorePaneSizePDUs
            }
            for pdu in pdus { expected.act(pdu) }
        }
        return expected
    }
}

/// The steps of the M3 exercise, in run order; the raw value is the log's `step=`.
enum M3ExerciseStep: String, CaseIterable, Sendable {
    /// The pane menu's item: offered for the launch pane, refused for the tab's other pane.
    case offer
    /// Asked, then cancelled: nothing is sent.
    case resizeCancel = "resize-cancel"
    case resizeConfirm = "resize-confirm"
    /// Paging to the other pane restores the launch pane's desktop size.
    case restoreLeave = "restore-leave"
    /// Resized again, then restored through the header chip.
    case restoreChip = "restore-chip"
}
