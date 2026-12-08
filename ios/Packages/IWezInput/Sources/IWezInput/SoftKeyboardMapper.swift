import Foundation
import IWezModel

/// The soft keyboard mapping (DESIGN §6.6, `UIKeyInput.insertText`):
///
/// | Input | Sent as |
/// |---|---|
/// | `"\n"` or `"\r"` | key `Enter` with the latched modifiers |
/// | exactly one Unicode scalar | `SendKeyDown` of that character with the latched modifiers |
/// | anything longer (emoji sequences, predictions, dictation) | `SendPaste`, modifiers not applied |
/// | `deleteBackward` | `Backspace` with the latched modifiers |
public enum SoftKeyboardMapper {
    public static func items(forInsertText text: String, modifiers: TerminalKeyModifiers) -> [InputItem] {
        let scalars = text.unicodeScalars
        guard let first = scalars.first else { return [] }
        guard scalars.count == 1 else { return [.paste(text)] }
        if first == "\n" || first == "\r" { return [.key(.enter, modifiers)] }
        let (key, keyModifiers) = CharacterKeyNormalizer.normalize(first, modifiers)
        return [.key(key, keyModifiers)]
    }

    public static func itemsForDeleteBackward(modifiers: TerminalKeyModifiers) -> [InputItem] {
        [.key(.backspace, modifiers)]
    }
}

/// Forms a character key the way WezTerm's desktop GUI does before it sends `SendKeyDown`
/// (`wezterm-input-types` `normalize_ctrl`/`normalize_shift`, and the macOS window's control-key
/// handling), so the server encodes the same bytes for the phone as for the desktop:
/// - with Control, a control character is turned back into its letter, and an ASCII letter is
///   sent lowercase unless Shift is also held (the server encodes Ctrl+`c` as `0x03` but Ctrl+`C`
///   as a CSI-u sequence);
/// - with Shift, an ASCII letter is sent uppercase and Shift is dropped; Shift stays on every
///   other character, as the GUI keeps it.
enum CharacterKeyNormalizer {
    static func normalize(
        _ scalar: Unicode.Scalar,
        _ modifiers: TerminalKeyModifiers
    ) -> (TerminalKeyName, TerminalKeyModifiers) {
        var modifiers = modifiers
        var scalar = scalar
        if modifiers.contains(.control), scalar.value < 0x20 {
            scalar = Unicode.Scalar(UInt8(scalar.value) | 0x40)
            scalar = lowercased(scalar)
        }
        if isASCIILetter(scalar), modifiers.contains(.control) {
            scalar = modifiers.contains(.shift) ? uppercased(scalar) : lowercased(scalar)
            modifiers.remove(.shift)
        } else if isASCIILetter(scalar), modifiers.contains(.shift) {
            scalar = uppercased(scalar)
            modifiers.remove(.shift)
        }
        return (.character(String(Character(scalar))), modifiers)
    }

    static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    private static func lowercased(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        ("A"..."Z").contains(scalar) ? Unicode.Scalar(UInt8(scalar.value) | 0x20) : scalar
    }

    private static func uppercased(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        ("a"..."z").contains(scalar) ? Unicode.Scalar(UInt8(scalar.value) & ~0x20) : scalar
    }
}
