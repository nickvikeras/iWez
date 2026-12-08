import Foundation
import IWezModel

/// A key plus modifiers, as the app sends it with `SendKeyDown` (§6.6).
public struct KeyChord: Sendable, Hashable, Codable {
    public var key: TerminalKeyName
    public var modifiers: TerminalKeyModifiers

    public init(key: TerminalKeyName, modifiers: TerminalKeyModifiers = []) {
        self.key = key
        self.modifiers = modifiers
    }
}

/// A custom key mapping (§6.6): a chord sent as raw bytes with `WriteToPane` instead of
/// `SendKeyDown`, for example Shift+Enter → `\x1b\r` or Alt+← → `ESC b`. None are set by
/// default. A mapping applies to the chord whichever key produced it: the hardware keyboard, the
/// soft keyboard with latched modifiers, the accessory bar or the key row.
public struct KeyMapping: Sendable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var chord: KeyChord
    public var bytes: Data
    /// What Settings shows for the mapping.
    public var label: String

    public init(id: UUID = UUID(), chord: KeyChord, bytes: Data, label: String) {
        self.id = id
        self.chord = chord
        self.bytes = bytes
        self.label = label
    }

    /// `items` with every key whose chord has a mapping replaced by that mapping's bytes. The
    /// first mapping of a chord wins.
    public static func resolve(_ items: [InputItem], with mappings: [KeyMapping]) -> [InputItem] {
        guard !mappings.isEmpty else { return items }
        return items.map { item in
            guard case let .key(key, modifiers) = item,
                  let bytes = bytes(for: KeyChord(key: key, modifiers: modifiers), in: mappings)
            else { return item }
            return .write(bytes)
        }
    }

    static func bytes(for chord: KeyChord, in mappings: [KeyMapping]) -> Data? {
        mappings.first { $0.chord == chord }?.bytes
    }
}

/// The notation the Settings editor uses for a mapping's bytes (§6.6): plain text is sent as
/// UTF-8, and `\x1b` (two hex digits), `\e`, `\r`, `\n`, `\t` and `\\` are escapes. `ESC b` is
/// written `\eb`; Shift+Enter's `ESC CR` is `\x1b\r` or `\e\r`.
public enum ByteNotation {
    /// The bytes `text` denotes, or nil when it is empty or has an unknown or incomplete escape.
    public static func parse(_ text: String) -> Data? {
        var bytes: [UInt8] = []
        var utf8 = Array(text.utf8)[...]
        while let byte = utf8.popFirst() {
            guard byte == UInt8(ascii: "\\") else {
                bytes.append(byte)
                continue
            }
            switch utf8.popFirst() {
            case UInt8(ascii: "\\"): bytes.append(UInt8(ascii: "\\"))
            case UInt8(ascii: "e"): bytes.append(0x1B)
            case UInt8(ascii: "r"): bytes.append(0x0D)
            case UInt8(ascii: "n"): bytes.append(0x0A)
            case UInt8(ascii: "t"): bytes.append(0x09)
            case UInt8(ascii: "x"):
                guard let high = utf8.popFirst().flatMap(hexValue), let low = utf8.popFirst().flatMap(hexValue)
                else { return nil }
                bytes.append(high << 4 | low)
            default:
                return nil
            }
        }
        return bytes.isEmpty ? nil : Data(bytes)
    }

    /// `data` in the notation `parse` reads: valid UTF-8 text stays text, and control bytes,
    /// DEL, backslashes and bytes that are not valid UTF-8 become escapes.
    public static func format(_ data: Data) -> String {
        var text = ""
        var bytes = Array(data)[...]
        while let byte = bytes.first {
            if byte < 0x80 {
                bytes.removeFirst()
                text += escape(byte)
                continue
            }
            let length = utf8SequenceLength(leadByte: byte)
            if length > 1, bytes.count >= length,
               let decoded = String(validating: bytes.prefix(length), as: UTF8.self) {
                text += decoded
                bytes.removeFirst(length)
            } else {
                text += hexEscape(byte)
                bytes.removeFirst()
            }
        }
        return text
    }

    private static func escape(_ byte: UInt8) -> String {
        switch byte {
        case 0x1B: "\\e"
        case 0x0D: "\\r"
        case 0x0A: "\\n"
        case 0x09: "\\t"
        case UInt8(ascii: "\\"): "\\\\"
        case 0x20..<0x7F: String(UnicodeScalar(byte))
        default: hexEscape(byte)
        }
    }

    private static func hexEscape(_ byte: UInt8) -> String {
        let digits = Array("0123456789abcdef")
        return "\\x" + String(digits[Int(byte >> 4)]) + String(digits[Int(byte & 0x0F)])
    }

    private static func hexValue(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    private static func utf8SequenceLength(leadByte: UInt8) -> Int {
        switch leadByte {
        case 0xC2...0xDF: 2
        case 0xE0...0xEF: 3
        case 0xF0...0xF4: 4
        default: 1
        }
    }
}
