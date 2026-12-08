import Foundation
import IWezModel
#if canImport(UIKit)
import UIKit
#endif

/// Modifier flags of one hardware key press (`UIKeyModifierFlags`).
public struct HardwareKeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = HardwareKeyModifiers(rawValue: 1 << 0)
    public static let control = HardwareKeyModifiers(rawValue: 1 << 1)
    public static let option = HardwareKeyModifiers(rawValue: 1 << 2)
    public static let command = HardwareKeyModifiers(rawValue: 1 << 3)
    public static let capsLock = HardwareKeyModifiers(rawValue: 1 << 4)
    /// Set for keypad keys and, as on the Mac, for the arrow keys.
    public static let numericPad = HardwareKeyModifiers(rawValue: 1 << 5)
}

/// One hardware key press, as `UIKey` reports it (§6.6, §7.6).
public struct HardwareKeyPress: Sendable, Hashable {
    /// The USB HID usage of the key (`UIKeyboardHIDUsage`).
    public var keyCode: UInt16
    /// The text the press produces with its modifiers applied (Option+b gives `"∫"`).
    public var characters: String
    /// The text the press produces with no modifiers, Shift included (Shift+n gives `"n"`).
    public var charactersIgnoringModifiers: String
    public var modifiers: HardwareKeyModifiers

    public init(
        keyCode: UInt16,
        characters: String,
        charactersIgnoringModifiers: String,
        modifiers: HardwareKeyModifiers = []
    ) {
        self.keyCode = keyCode
        self.characters = characters
        self.charactersIgnoringModifiers = charactersIgnoringModifiers
        self.modifiers = modifiers
    }
}

#if canImport(UIKit)
extension HardwareKeyModifiers {
    public init(_ flags: UIKeyModifierFlags) {
        self = []
        if flags.contains(.shift) { insert(.shift) }
        if flags.contains(.control) { insert(.control) }
        if flags.contains(.alternate) { insert(.option) }
        if flags.contains(.command) { insert(.command) }
        if flags.contains(.alphaShift) { insert(.capsLock) }
        if flags.contains(.numericPad) { insert(.numericPad) }
    }
}

extension HardwareKeyPress {
    @MainActor
    public init(_ key: UIKey) {
        self.init(
            keyCode: UInt16(truncatingIfNeeded: key.keyCode.rawValue),
            characters: key.characters,
            charactersIgnoringModifiers: key.charactersIgnoringModifiers,
            modifiers: HardwareKeyModifiers(key.modifierFlags)
        )
    }
}
#endif

/// What the key-input view does with a hardware key press.
public enum HardwareKeyResult: Sendable, Hashable {
    /// A Cmd chord: an app command (§7.6), never sent to the pane. The view passes the press on
    /// so the `UIKeyCommand`s declared in the menu handle it.
    case appCommand
    /// Input for the pane.
    case send([InputItem])
    /// Nothing to send: a modifier key alone, or a key that produces no text.
    case ignore
}

/// The hardware keyboard mapping (§6.6, §7.6). Every key goes to the pane with `SendKeyDown`,
/// except Cmd chords, which are app commands. Option acts as Meta: Option+b sends `b` with Option
/// (the server writes `ESC b`), not the composed `∫`. Keys are formed as WezTerm's desktop GUI
/// forms them, so the server encodes the same bytes (see `CharacterKeyNormalizer`).
public enum HardwareKeyMapper {
    public static func map(_ press: HardwareKeyPress, mappings: [KeyMapping]) -> HardwareKeyResult {
        if HIDUsage.modifierKeys.contains(press.keyCode) { return .ignore }
        var modifiers: TerminalKeyModifiers = []
        if press.modifiers.contains(.shift) { modifiers.insert(.shift) }
        if press.modifiers.contains(.control) { modifiers.insert(.control) }
        if press.modifiers.contains(.option) { modifiers.insert(.option) }
        if press.modifiers.contains(.command) { modifiers.insert(.command) }

        let chord: KeyChord
        if let key = namedKey(press) {
            chord = KeyChord(key: key, modifiers: modifiers)
        } else {
            switch characterChord(press, modifiers) {
            case .none: return modifiers.contains(.command) ? .appCommand : .ignore
            case let .text(text): return .send([.paste(text)])
            case let .chord(characterChord): chord = characterChord
            }
        }
        if let bytes = KeyMapping.bytes(for: chord, in: mappings) { return .send([.write(bytes)]) }
        if modifiers.contains(.command) { return .appCommand }
        return .send([.key(chord.key, chord.modifiers)])
    }

    /// The named key (Enter, an arrow, F5…) a press stands for, by its HID usage or its text.
    static func namedKey(_ press: HardwareKeyPress) -> TerminalKeyName? {
        HIDUsage.namedKeys[press.keyCode] ?? controlCharacterKey(press)
    }

    /// The named key of a press whose key code names no key but whose text is that key's control
    /// character: Backspace (the Mac's Delete) as `"\u{7f}"` or `"\u{8}"`, Return as `"\r"` or
    /// `"\n"`, Tab, Escape. A synthesized press (XCUITest's `typeKey`) may carry the text without
    /// the HID usage; sent as a character, the server would not treat it as that key. The text is
    /// taken without modifiers, so Ctrl+H stays a chord of `h`.
    private static func controlCharacterKey(_ press: HardwareKeyPress) -> TerminalKeyName? {
        let text = press.charactersIgnoringModifiers.isEmpty ? press.characters : press.charactersIgnoringModifiers
        switch singleScalar(text)?.value {
        case 0x08, 0x7F: return .backspace
        case 0x0A, 0x0D: return .enter
        case 0x09: return .tab
        case 0x1B: return .escape
        default: return nil
        }
    }

    private enum CharacterInput {
        case none
        case chord(KeyChord)
        /// More than one scalar with no Control, Option or Command: sent as a paste, as the soft
        /// keyboard sends it.
        case text(String)
    }

    /// With Control, Option or Command the key is taken from `charactersIgnoringModifiers`, the
    /// way the desktop GUI takes the unmodified key when Option is Meta; an ASCII letter is
    /// uppercased when Shift is held. Otherwise the key is the text the press produced.
    private static func characterChord(
        _ press: HardwareKeyPress,
        _ modifiers: TerminalKeyModifiers
    ) -> CharacterInput {
        let chorded = !modifiers.isDisjoint(with: [.control, .option, .command])
        var text = chorded ? press.charactersIgnoringModifiers : press.characters
        if text.isEmpty { text = press.charactersIgnoringModifiers }
        if chorded, modifiers.contains(.shift), !modifiers.contains(.option),
           let base = singleScalar(text), !CharacterKeyNormalizer.isASCIILetter(base),
           let shifted = singleScalar(press.characters),
           (shifted.value >= 0x20 && shifted.value != 0x7F) || (modifiers.contains(.control) && base != " ") {
            // Ctrl+Shift+2 on a US layout: the shifted character (`@`), as the desktop GUI sends.
            // With Control, the text may be the shifted key's control code (0x00 for `@`, 0x1F
            // for `_`), which `CharacterKeyNormalizer` turns back into the character; DEL is `?`.
            // Space shifts to itself, so its control code (Ctrl+Space is 0x00) is not taken.
            text = shifted.value == 0x7F ? "?" : String(Character(shifted))
        }
        guard let scalar = singleScalar(text) else {
            return text.isEmpty || chorded ? .none : .text(text)
        }
        let (key, keyModifiers) = CharacterKeyNormalizer.normalize(scalar, modifiers)
        return .chord(KeyChord(key: key, modifiers: keyModifiers))
    }

    private static func singleScalar(_ text: String) -> Unicode.Scalar? {
        let scalars = text.unicodeScalars
        return scalars.count == 1 ? scalars.first : nil
    }
}

/// USB HID usages (`UIKeyboardHIDUsage`) the mapper names.
enum HIDUsage {
    static let returnOrEnter: UInt16 = 0x28
    static let escape: UInt16 = 0x29
    static let backspace: UInt16 = 0x2A
    static let tab: UInt16 = 0x2B
    static let capsLock: UInt16 = 0x39
    static let f1: UInt16 = 0x3A
    static let f12: UInt16 = 0x45
    static let insert: UInt16 = 0x49
    static let home: UInt16 = 0x4A
    static let pageUp: UInt16 = 0x4B
    static let deleteForward: UInt16 = 0x4C
    static let end: UInt16 = 0x4D
    static let pageDown: UInt16 = 0x4E
    static let rightArrow: UInt16 = 0x4F
    static let leftArrow: UInt16 = 0x50
    static let downArrow: UInt16 = 0x51
    static let upArrow: UInt16 = 0x52
    static let keypadNumLock: UInt16 = 0x53
    static let keypadEnter: UInt16 = 0x58
    static let f13: UInt16 = 0x68
    static let f24: UInt16 = 0x73
    static let lang1: UInt16 = 0x90
    static let lang2: UInt16 = 0x91
    /// Left and right Control, Shift, Option and Command.
    static let leftControl: UInt16 = 0xE0
    static let rightCommand: UInt16 = 0xE7

    /// Keys that only change modifiers or input sources; pressed alone they send nothing.
    static let modifierKeys: Set<UInt16> = Set(leftControl...rightCommand)
        .union([capsLock, keypadNumLock, lang1, lang2])

    static let namedKeys: [UInt16: TerminalKeyName] = {
        var keys: [UInt16: TerminalKeyName] = [
            returnOrEnter: .enter, keypadEnter: .enter, escape: .escape, backspace: .backspace, tab: .tab,
            insert: .insert, home: .home, pageUp: .pageUp, deleteForward: .delete, end: .end,
            pageDown: .pageDown, rightArrow: .right, leftArrow: .left, downArrow: .down, upArrow: .up,
        ]
        for usage in f1...f12 { keys[usage] = .function(UInt8(usage - f1 + 1)) }
        for usage in f13...f24 { keys[usage] = .function(UInt8(usage - f13 + 13)) }
        return keys
    }()
}
