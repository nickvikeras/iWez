import Foundation
import IWezModel
import Testing
@testable import IWezInput

@Suite struct SoftKeyboardMapperTests {
    @Test func lineBreaksAreEnterWithTheLatchedModifiers() {
        #expect(SoftKeyboardMapper.items(forInsertText: "\n", modifiers: []) == [.key(.enter, [])])
        #expect(SoftKeyboardMapper.items(forInsertText: "\r", modifiers: [.option]) == [.key(.enter, [.option])])
    }

    @Test func oneScalarIsAKeyAndLongerTextIsAPaste() {
        #expect(SoftKeyboardMapper.items(forInsertText: "a", modifiers: []) == [.key(.character("a"), [])])
        #expect(SoftKeyboardMapper.items(forInsertText: "\u{E9}", modifiers: []) == [.key(.character("é"), [])])
        // Decomposed é is two scalars, so it is pasted even though it is one character.
        #expect(SoftKeyboardMapper.items(forInsertText: "e\u{301}", modifiers: []) == [.paste("e\u{301}")])
        #expect(SoftKeyboardMapper.items(forInsertText: "👍🏽", modifiers: [.control]) == [.paste("👍🏽")])
        #expect(SoftKeyboardMapper.items(forInsertText: "hello ", modifiers: [.option]) == [.paste("hello ")])
        #expect(SoftKeyboardMapper.items(forInsertText: "", modifiers: [.control]).isEmpty)
    }

    @Test func deleteBackwardIsBackspace() {
        #expect(SoftKeyboardMapper.itemsForDeleteBackward(modifiers: []) == [.key(.backspace, [])])
        #expect(SoftKeyboardMapper.itemsForDeleteBackward(modifiers: [.option]) == [.key(.backspace, [.option])])
    }

    @Test func latchedModifiersFormKeysAsTheDesktopDoes() {
        // Control sends the unshifted letter (the server encodes Ctrl+C as CSI-u, Ctrl+c as 0x03).
        #expect(SoftKeyboardMapper.items(forInsertText: "C", modifiers: [.control]) == [.key(.character("c"), [.control])])
        #expect(SoftKeyboardMapper.items(forInsertText: "c", modifiers: [.control, .shift])
            == [.key(.character("C"), [.control])])
        #expect(SoftKeyboardMapper.items(forInsertText: "a", modifiers: [.shift]) == [.key(.character("A"), [])])
        #expect(SoftKeyboardMapper.items(forInsertText: "1", modifiers: [.shift]) == [.key(.character("1"), [.shift])])
        #expect(SoftKeyboardMapper.items(forInsertText: "b", modifiers: [.option]) == [.key(.character("b"), [.option])])
        #expect(SoftKeyboardMapper.items(forInsertText: "-", modifiers: [.control]) == [.key(.character("-"), [.control])])
    }
}

private func press(
    _ keyCode: UInt16,
    _ characters: String = "",
    _ ignoringModifiers: String? = nil,
    _ modifiers: HardwareKeyModifiers = []
) -> HardwareKeyPress {
    HardwareKeyPress(
        keyCode: keyCode,
        characters: characters,
        charactersIgnoringModifiers: ignoringModifiers ?? characters,
        modifiers: modifiers
    )
}

private func map(_ press: HardwareKeyPress, _ mappings: [KeyMapping] = []) -> HardwareKeyResult {
    HardwareKeyMapper.map(press, mappings: mappings)
}

// HID usages.
private let keyA: UInt16 = 0x04
private let keyB: UInt16 = 0x05
private let keyC: UInt16 = 0x06
private let keyK: UInt16 = 0x0E
private let key1: UInt16 = 0x1E
private let key2: UInt16 = 0x1F
private let key6: UInt16 = 0x23
private let keyMinus: UInt16 = 0x2D
private let keySlash: UInt16 = 0x38
private let returnKey: UInt16 = 0x28
private let tabKey: UInt16 = 0x2B

@Suite struct HardwareKeyMapperTests {
    @Test func enterChords() {
        #expect(map(press(returnKey, "\r", "\r", [.shift])) == .send([.key(.enter, [.shift])]))
        #expect(map(press(returnKey, "\r", "\r", [.option])) == .send([.key(.enter, [.option])]))
        #expect(map(press(0x58, "\r", "\r", [.numericPad])) == .send([.key(.enter, [])]))
    }

    @Test func controlLetters() {
        #expect(map(press(keyC, "\u{3}", "c", [.control])) == .send([.key(.character("c"), [.control])]))
        // Ctrl+Shift+C is sent as the desktop GUI sends it: uppercase, Shift folded in.
        #expect(map(press(keyC, "\u{3}", "c", [.control, .shift])) == .send([.key(.character("C"), [.control])]))
        // Caps Lock does not change a control chord.
        #expect(map(press(keyC, "\u{3}", "c", [.control, .capsLock])) == .send([.key(.character("c"), [.control])]))
    }

    @Test func controlShiftPunctuationSendsTheShiftedCharacter() {
        // Ctrl+Shift+2 is Ctrl+@ and Ctrl+Shift+- is Ctrl+_ (undo), as the desktop GUI sends them,
        // whether the text is the shifted character or its control code.
        #expect(map(press(key2, "@", "2", [.control, .shift])) == .send([.key(.character("@"), [.control, .shift])]))
        #expect(map(press(key2, "\u{0}", "2", [.control, .shift])) == .send([.key(.character("@"), [.control, .shift])]))
        #expect(map(press(keyMinus, "\u{1F}", "-", [.control, .shift])) == .send([.key(.character("_"), [.control, .shift])]))
        #expect(map(press(key6, "\u{1E}", "6", [.control, .shift])) == .send([.key(.character("^"), [.control, .shift])]))
        #expect(map(press(keySlash, "\u{7F}", "/", [.control, .shift])) == .send([.key(.character("?"), [.control, .shift])]))
        // Space shifts to itself: Ctrl+Shift+Space stays a space.
        #expect(map(press(0x2C, "\u{0}", " ", [.control, .shift])) == .send([.key(.character(" "), [.control, .shift])]))
        // Without Shift, Control keeps the unshifted key.
        #expect(map(press(keyMinus, "\u{1F}", "-", [.control])) == .send([.key(.character("-"), [.control])]))
    }

    @Test func namedKeys() {
        #expect(map(press(0x52, "", "", [.numericPad])) == .send([.key(.up, [])]))
        #expect(map(press(0x51, "", "", [.numericPad])) == .send([.key(.down, [])]))
        #expect(map(press(0x50, "", "", [.numericPad, .control])) == .send([.key(.left, [.control])]))
        #expect(map(press(0x4F, "", "", [.numericPad, .option])) == .send([.key(.right, [.option])]))
        #expect(map(press(0x4A)) == .send([.key(.home, [])]))
        #expect(map(press(0x4D)) == .send([.key(.end, [])]))
        #expect(map(press(0x4B)) == .send([.key(.pageUp, [])]))
        #expect(map(press(0x4E)) == .send([.key(.pageDown, [])]))
        #expect(map(press(0x29, "\u{1B}")) == .send([.key(.escape, [])]))
        #expect(map(press(tabKey, "\t")) == .send([.key(.tab, [])]))
        #expect(map(press(tabKey, "\t", "\t", [.shift])) == .send([.key(.tab, [.shift])]))
        #expect(map(press(0x2A, "\u{8}")) == .send([.key(.backspace, [])]))
        #expect(map(press(0x2A, "\u{8}", "\u{8}", [.option])) == .send([.key(.backspace, [.option])]))
        #expect(map(press(0x4C, "\u{7F}")) == .send([.key(.delete, [])]))
        #expect(map(press(0x3A)) == .send([.key(.function(1), [])]))
        #expect(map(press(0x45)) == .send([.key(.function(12), [])]))
        #expect(map(press(0x68)) == .send([.key(.function(13), [])]))
        #expect(map(press(0x73, "", "", [.shift])) == .send([.key(.function(24), [.shift])]))
    }

    @Test func deleteAndReturnAsXCUITestTypesThem() {
        // XCUIKeyboardKey.delete and .return may arrive with DEL and CR as the text.
        #expect(map(press(0x2A, "\u{7F}")) == .send([.key(.backspace, [])]))
        #expect(map(press(returnKey, "\r")) == .send([.key(.enter, [])]))
        // The same text with no HID usage still names the key, never a character.
        #expect(map(press(0, "\u{7F}")) == .send([.key(.backspace, [])]))
        #expect(map(press(0, "\u{8}")) == .send([.key(.backspace, [])]))
        #expect(map(press(0, "\r")) == .send([.key(.enter, [])]))
        #expect(map(press(0, "\n")) == .send([.key(.enter, [])]))
        #expect(map(press(0, "\t")) == .send([.key(.tab, [])]))
        #expect(map(press(0, "\u{1B}")) == .send([.key(.escape, [])]))
        #expect(map(press(0, "\r", "\r", [.shift])) == .send([.key(.enter, [.shift])]))
        // A letter chord whose text is a control character stays the letter's chord.
        #expect(map(press(0x0B, "\u{8}", "h", [.control])) == .send([.key(.character("h"), [.control])]))
        #expect(map(press(0x10, "\r", "m", [.control])) == .send([.key(.character("m"), [.control])]))
    }

    @Test func printableKeysAreSentAsTyped() {
        #expect(map(press(keyA, "a")) == .send([.key(.character("a"), [])]))
        #expect(map(press(keyA, "A", "a", [.shift])) == .send([.key(.character("A"), [])]))
        #expect(map(press(keyA, "A", "a", [.capsLock])) == .send([.key(.character("A"), [])]))
        #expect(map(press(key1, "!", "1", [.shift])) == .send([.key(.character("!"), [.shift])]))
        #expect(map(press(0x2C, " ")) == .send([.key(.character(" "), [])]))
    }

    @Test func optionIsMeta() {
        #expect(map(press(keyB, "∫", "b", [.option])) == .send([.key(.character("b"), [.option])]))
        #expect(map(press(keyB, "ı", "b", [.option, .shift])) == .send([.key(.character("B"), [.option])]))
        #expect(map(press(keyC, "\u{3}", "c", [.option, .control])) == .send([.key(.character("c"), [.control, .option])]))
    }

    @Test func commandChordsAreAppCommands() {
        #expect(map(press(keyK, "k", "k", [.command])) == .appCommand)
        #expect(map(press(returnKey, "\r", "\r", [.command, .shift])) == .appCommand)
        #expect(map(press(0x50, "", "", [.command, .option, .numericPad])) == .appCommand)
    }

    @Test func pressesThatSendNothing() {
        for modifierKey: UInt16 in [0xE0, 0xE1, 0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0x39] {
            #expect(map(press(modifierKey, "", "", [.shift])) == .ignore)
        }
        // A dead key's first press produces no text.
        #expect(map(press(0x08, "", "")) == .ignore)
    }

    @Test func customMappingsWinOverEveryOtherRule() {
        let shiftEnter = KeyMapping(chord: KeyChord(key: .enter, modifiers: [.shift]), bytes: Data([0x1B, 0x0D]), label: "⇧⏎")
        let altLeft = KeyMapping(chord: KeyChord(key: .left, modifiers: [.option]), bytes: Data([0x1B, 0x62]), label: "word left")
        let commandK = KeyMapping(chord: KeyChord(key: .character("k"), modifiers: [.command]), bytes: Data([0x0B]), label: "kill")
        let mappings = [shiftEnter, altLeft, commandK]
        #expect(map(press(returnKey, "\r", "\r", [.shift]), mappings) == .send([.write(Data([0x1B, 0x0D]))]))
        #expect(map(press(0x50, "", "", [.option, .numericPad]), mappings) == .send([.write(Data([0x1B, 0x62]))]))
        #expect(map(press(keyK, "k", "k", [.command]), mappings) == .send([.write(Data([0x0B]))]))
        // The chord must match exactly.
        #expect(map(press(returnKey, "\r", "\r", [.shift, .control]), mappings) == .send([.key(.enter, [.shift, .control])]))
        #expect(map(press(returnKey, "\r"), mappings) == .send([.key(.enter, [])]))
    }

    @Test func resolveReplacesOnlyMappedKeys() {
        let shiftEnter = KeyMapping(chord: KeyChord(key: .enter, modifiers: [.shift]), bytes: Data([0x1B, 0x0D]), label: "⇧⏎")
        let first = KeyMapping(chord: KeyChord(key: .tab), bytes: Data([0x01]), label: "first")
        let second = KeyMapping(chord: KeyChord(key: .tab), bytes: Data([0x02]), label: "second")
        let items: [InputItem] = [.key(.enter, [.shift]), .key(.enter, []), .paste("x"), .key(.tab, [])]
        #expect(KeyMapping.resolve(items, with: [shiftEnter, first, second])
            == [.write(Data([0x1B, 0x0D])), .key(.enter, []), .paste("x"), .write(Data([0x01]))])
    }
}

@Suite struct ByteNotationTests {
    @Test func parsesEscapesAndText() {
        #expect(ByteNotation.parse("\\x1b\\r") == Data([0x1B, 0x0D]))
        #expect(ByteNotation.parse("\\eb") == Data([0x1B, 0x62]))
        #expect(ByteNotation.parse("\\X") == nil)
        #expect(ByteNotation.parse("\\x1B\\n\\t\\\\") == Data([0x1B, 0x0A, 0x09, 0x5C]))
        #expect(ByteNotation.parse("é") == Data([0xC3, 0xA9]))
    }

    @Test func rejectsEmptyAndBrokenEscapes() {
        for text in ["", "\\", "a\\", "\\q", "\\x", "\\x1", "\\x1g", "\\E"] {
            #expect(ByteNotation.parse(text) == nil, "\(text)")
        }
    }

    @Test func formatsControlBytesAsEscapes() {
        #expect(ByteNotation.format(Data([0x1B, 0x0D])) == "\\e\\r")
        #expect(ByteNotation.format(Data([0x1B, 0x62])) == "\\eb")
        #expect(ByteNotation.format(Data([0x00, 0x7F, 0x5C])) == "\\x00\\x7f\\\\")
        #expect(ByteNotation.format(Data([0xC3, 0xA9, 0xFF])) == "é\\xff")
    }

    @Test func roundTrips() {
        let samples: [Data] = [
            Data([0x1B, 0x0D]),
            Data([0x1B, 0x5B, 0x41]),
            Data("naïve ⌘ 👍🏽\\x1b".utf8),
            Data([0xC3]), Data([0xE2, 0x82]), Data([0xF0, 0x9F, 0x91, 0x8D, 0x80]), Data([0xED, 0xA0, 0x80]),
            Data((0...255).map { UInt8($0) }),
        ]
        for data in samples {
            #expect(ByteNotation.parse(ByteNotation.format(data)) == data)
        }
        for text in ["\\e\\r", "\\eb", "plain", "\\x00\\\\é"] {
            #expect(ByteNotation.format(ByteNotation.parse(text)!) == text)
        }
    }
}
