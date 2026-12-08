import Foundation
import IWezInput
import IWezModel

/// How Settings writes a key chord (§6.6): the modifiers as macOS menu symbols in the order
/// Control, Option, Shift, Command, then the key; and the same chord spelled out for VoiceOver.
enum KeyChordText {
    /// For example `⇧↩`, `⌥←`, `⌃c`. A character shows as typed, since `c` and `C` are different
    /// chords.
    static func symbols(_ chord: KeyChord) -> String {
        modifierSymbols(chord.modifiers) + keySymbol(chord.key)
    }

    /// For example `Shift Return`, `Option Left arrow`, `Control C`.
    static func spoken(_ chord: KeyChord) -> String {
        (modifierNames(chord.modifiers) + [keyName(chord.key)]).joined(separator: " ")
    }

    static func modifierSymbols(_ modifiers: TerminalKeyModifiers) -> String {
        orderedModifiers.filter { modifiers.contains($0.flag) }.map(\.symbol).joined()
    }

    static func modifierNames(_ modifiers: TerminalKeyModifiers) -> [String] {
        orderedModifiers.filter { modifiers.contains($0.flag) }.map(\.name)
    }

    static func keySymbol(_ key: TerminalKeyName) -> String {
        switch key {
        case let .character(text): text == " " ? "Space" : text
        case .enter: "↩"
        case .tab: "⇥"
        case .backspace: "⌫"
        case .escape: "⎋"
        case .delete: "⌦"
        case .insert: "Ins"
        case .home: "↖"
        case .end: "↘"
        case .pageUp: "⇞"
        case .pageDown: "⇟"
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case let .function(number): "F\(number)"
        }
    }

    static func keyName(_ key: TerminalKeyName) -> String {
        switch key {
        case let .character(text): text == " " ? "Space" : text
        case .enter: "Return"
        case .tab: "Tab"
        case .backspace: "Backspace"
        case .escape: "Escape"
        case .delete: "Forward delete"
        case .insert: "Insert"
        case .home: "Home"
        case .end: "End"
        case .pageUp: "Page up"
        case .pageDown: "Page down"
        case .up: "Up arrow"
        case .down: "Down arrow"
        case .left: "Left arrow"
        case .right: "Right arrow"
        case let .function(number): "F\(number)"
        }
    }

    /// `data` as space-separated uppercase hex bytes, for example `1B 0D`.
    static func hex(_ data: Data) -> String {
        data.map { byte in
            let digits = String(byte, radix: 16, uppercase: true)
            return byte < 0x10 ? "0" + digits : digits
        }.joined(separator: " ")
    }

    private static let orderedModifiers: [(flag: TerminalKeyModifiers, symbol: String, name: String)] = [
        (.control, "⌃", "Control"),
        (.option, "⌥", "Option"),
        (.shift, "⇧", "Shift"),
        (.command, "⌘", "Command"),
    ]
}

/// The kinds of key the mapping editor offers: every `TerminalKeyName`, with a character and a
/// function-key number entered separately.
enum KeyChoice: String, CaseIterable, Identifiable, Hashable {
    case character, enter, tab, backspace, escape, delete, insert
    case home, end, pageUp, pageDown, up, down, left, right
    case function

    var id: String { rawValue }

    static let functionNumbers: ClosedRange<Int> = 1...24

    init(_ key: TerminalKeyName) {
        self = switch key {
        case .character: .character
        case .enter: .enter
        case .tab: .tab
        case .backspace: .backspace
        case .escape: .escape
        case .delete: .delete
        case .insert: .insert
        case .home: .home
        case .end: .end
        case .pageUp: .pageUp
        case .pageDown: .pageDown
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        case .function: .function
        }
    }

    /// What the key picker lists.
    var title: String {
        switch self {
        case .character: "Character"
        case .function: "Function key"
        case .enter: KeyChordText.keyName(.enter)
        case .tab: KeyChordText.keyName(.tab)
        case .backspace: KeyChordText.keyName(.backspace)
        case .escape: KeyChordText.keyName(.escape)
        case .delete: KeyChordText.keyName(.delete)
        case .insert: KeyChordText.keyName(.insert)
        case .home: KeyChordText.keyName(.home)
        case .end: KeyChordText.keyName(.end)
        case .pageUp: KeyChordText.keyName(.pageUp)
        case .pageDown: KeyChordText.keyName(.pageDown)
        case .up: KeyChordText.keyName(.up)
        case .down: KeyChordText.keyName(.down)
        case .left: KeyChordText.keyName(.left)
        case .right: KeyChordText.keyName(.right)
        }
    }
}

/// A custom key mapping (§6.6) while Settings edits it: the key, modifiers, the bytes in
/// `ByteNotation` and the label, validated before saving.
struct KeyMappingDraft: Hashable, Identifiable {
    enum Problem: Hashable {
        /// The character field is not exactly one Unicode scalar.
        case characterNotOneScalar
        case bytesEmpty
        /// The bytes have an unknown or incomplete escape.
        case bytesInvalid
        /// Another mapping has the same chord; its label (or chord) is attached.
        case chordTaken(by: String)

        var message: String {
            switch self {
            case .characterNotOneScalar: "Enter exactly one character."
            case .bytesEmpty: "Enter the bytes to send."
            case .bytesInvalid: "Unknown or incomplete escape. Use \\x followed by two hex digits, \\e, \\r, \\n, \\t or \\\\."
            case let .chordTaken(by): "This chord is already mapped (\(by))."
            }
        }
    }

    let id: UUID
    /// False when the draft edits a saved mapping.
    let isNew: Bool
    var key: KeyChoice
    /// The character of a `.character` key, as typed.
    var character: String
    /// The number of a `.function` key, within `KeyChoice.functionNumbers`.
    var functionNumber: Int
    var modifiers: TerminalKeyModifiers
    var bytesText: String
    var label: String

    /// An empty draft for a mapping to add.
    init() {
        id = UUID()
        isNew = true
        key = .enter
        character = ""
        functionNumber = 1
        modifiers = []
        bytesText = ""
        label = ""
    }

    /// A draft of a saved mapping.
    init(editing mapping: KeyMapping) {
        id = mapping.id
        isNew = false
        key = KeyChoice(mapping.chord.key)
        if case let .character(text) = mapping.chord.key { character = text } else { character = "" }
        if case let .function(number) = mapping.chord.key { functionNumber = Int(number) } else { functionNumber = 1 }
        modifiers = mapping.chord.modifiers
        // The keyboards send an uppercase ASCII letter without Shift (`A`, or `C` with Control for
        // Control+Shift+C); the draft holds it as the key pressed with Shift, so `chord` forms
        // the saved chord again.
        if let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1,
           ("A"..."Z").contains(scalar) {
            modifiers.insert(.shift)
        }
        bytesText = ByteNotation.format(mapping.bytes)
        label = mapping.label
    }

    /// Whether `flag` is among the draft's modifiers; a binding target for the editor's toggles.
    subscript(modifier flag: TerminalKeyModifiers) -> Bool {
        get { modifiers.contains(flag) }
        set {
            if newValue { modifiers.insert(flag) } else { modifiers.remove(flag) }
        }
    }

    /// The chord the mapping matches, or nil when the character is not exactly one Unicode scalar.
    /// A character key is formed as the keyboards form it (`SoftKeyboardMapper`), so the chord is
    /// the one a key press sends: Shift+`a` matches `A` without Shift, Control+`A` matches `a`
    /// with Control.
    var chord: KeyChord? {
        switch key {
        case .character:
            guard character.unicodeScalars.count == 1,
                  case let .key(name, keyModifiers)? = SoftKeyboardMapper.items(forInsertText: character, modifiers: modifiers).first
            else { return nil }
            return KeyChord(key: name, modifiers: keyModifiers)
        case .function:
            let number = min(max(functionNumber, KeyChoice.functionNumbers.lowerBound), KeyChoice.functionNumbers.upperBound)
            return KeyChord(key: .function(UInt8(number)), modifiers: modifiers)
        case .enter: return KeyChord(key: .enter, modifiers: modifiers)
        case .tab: return KeyChord(key: .tab, modifiers: modifiers)
        case .backspace: return KeyChord(key: .backspace, modifiers: modifiers)
        case .escape: return KeyChord(key: .escape, modifiers: modifiers)
        case .delete: return KeyChord(key: .delete, modifiers: modifiers)
        case .insert: return KeyChord(key: .insert, modifiers: modifiers)
        case .home: return KeyChord(key: .home, modifiers: modifiers)
        case .end: return KeyChord(key: .end, modifiers: modifiers)
        case .pageUp: return KeyChord(key: .pageUp, modifiers: modifiers)
        case .pageDown: return KeyChord(key: .pageDown, modifiers: modifiers)
        case .up: return KeyChord(key: .up, modifiers: modifiers)
        case .down: return KeyChord(key: .down, modifiers: modifiers)
        case .left: return KeyChord(key: .left, modifiers: modifiers)
        case .right: return KeyChord(key: .right, modifiers: modifiers)
        }
    }

    /// The bytes `bytesText` denotes, or nil when it is empty or invalid.
    var bytes: Data? { ByteNotation.parse(bytesText) }

    /// A hint that does not stop saving: a character key with Shift (and no Option) whose character
    /// is one Shift usually changes, such as `1`. A hardware keyboard sends the character Shift
    /// types (`!` for Shift+1 on a US layout), so the chord matches only on a layout where the
    /// character itself needs Shift (the digits on AZERTY).
    var hint: String? {
        guard key == .character, modifiers.contains(.shift), !modifiers.contains(.option),
              character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first,
              Self.usuallyShiftedToAnotherCharacter.contains(scalar)
        else { return nil }
        return "Most keyboards send the character Shift types, so Shift+\(character) matches only where \(character) itself needs Shift. "
            + "Otherwise enter that character with Shift, for example ! for Shift+1 on a US keyboard."
    }

    /// The digits and the punctuation a US layout types without Shift.
    private static let usuallyShiftedToAnotherCharacter = Set("0123456789`-=[]\\;',./".unicodeScalars)

    /// What stops the draft from being saved among `mappings` (the saved mappings, this one's
    /// saved version included), in the order the editor shows them.
    func problems(among mappings: [KeyMapping]) -> [Problem] {
        var problems: [Problem] = []
        if let chord {
            if let other = mappings.first(where: { $0.id != id && $0.chord == chord }) {
                problems.append(.chordTaken(by: other.label.isEmpty ? KeyChordText.symbols(other.chord) : other.label))
            }
        } else {
            problems.append(.characterNotOneScalar)
        }
        if bytesText.isEmpty {
            problems.append(.bytesEmpty)
        } else if bytes == nil {
            problems.append(.bytesInvalid)
        }
        return problems
    }

    /// The mapping to save, or nil while `problems(among:)` is not empty. The label is trimmed.
    func mapping(among mappings: [KeyMapping]) -> KeyMapping? {
        guard problems(among: mappings).isEmpty, let chord, let bytes else { return nil }
        return KeyMapping(
            id: id,
            chord: chord,
            bytes: bytes,
            label: label.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// `mappings` with `mapping` replacing the saved mapping of the same id, or appended.
    static func saving(_ mapping: KeyMapping, into mappings: [KeyMapping]) -> [KeyMapping] {
        var result = mappings
        if let index = result.firstIndex(where: { $0.id == mapping.id }) {
            result[index] = mapping
        } else {
            result.append(mapping)
        }
        return result
    }
}
