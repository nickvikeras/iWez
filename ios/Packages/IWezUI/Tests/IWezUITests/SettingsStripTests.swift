import CoreGraphics
import Foundation
import IWezInput
import IWezModel
import Testing
@testable import IWezUI

@Suite struct TabMinimapTests {
    static let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!

    static func pane(_ id: UInt64, cols: UInt16, rows: UInt16, left: UInt16, top: UInt16, active: Bool = false) -> MuxPane {
        MuxPane(paneID: id, title: "pane \(id)", cwd: nil, cols: cols, rows: rows, left: left, top: top, isActive: active, isZoomed: false)
    }

    static func tab(_ panes: [MuxPane]) -> ShownTab {
        Names.shownWorkspaces(host: host, workspaces: [
            MuxWorkspace(name: "w", tabs: [MuxTab(tabID: 1, windowID: 1, title: "relay", panes: panes)]),
        ], prefix: nil)[0].tabs[0]
    }

    static func frames(_ tab: ShownTab, _ size: CGSize) -> [UInt64: CGRect] {
        Dictionary(uniqueKeysWithValues: TabMinimap.cells(for: tab, in: size).map { ($0.pane.pane, $0.frame) })
    }

    @Test func splitRightLeavesTheDividerColumnAsAGap() {
        // 80 | divider | 80 → 161 columns; at 2 pt per column the divider is a 2 pt gap.
        let tab = Self.tab([
            Self.pane(1, cols: 80, rows: 24, left: 0, top: 0),
            Self.pane(2, cols: 80, rows: 24, left: 81, top: 0),
        ])
        let frames = Self.frames(tab, CGSize(width: 322, height: 48))
        #expect(frames[1] == CGRect(x: 0, y: 0, width: 160, height: 48))
        #expect(frames[2] == CGRect(x: 162, y: 0, width: 160, height: 48))
    }

    @Test func splitDownStacksPanesWithARowGap() {
        let tab = Self.tab([
            Self.pane(1, cols: 80, rows: 11, left: 0, top: 0),
            Self.pane(2, cols: 80, rows: 12, left: 0, top: 12),
        ])
        let frames = Self.frames(tab, CGSize(width: 40, height: 24))
        #expect(frames[1] == CGRect(x: 0, y: 0, width: 40, height: 11))
        #expect(frames[2] == CGRect(x: 0, y: 12, width: 40, height: 12))
    }

    @Test func threeWaySplitKeepsProportionsAndPaneOrder() {
        // A full-height left pane; the right column split into top and bottom.
        let tab = Self.tab([
            Self.pane(3, cols: 99, rows: 12, left: 100, top: 13),
            Self.pane(1, cols: 99, rows: 25, left: 0, top: 0),
            Self.pane(2, cols: 99, rows: 12, left: 100, top: 0),
        ])
        let cells = TabMinimap.cells(for: tab, in: CGSize(width: 199, height: 25))
        #expect(cells.map(\.pane.pane) == tab.panes.map(\.ref.pane))
        let frames = Self.frames(tab, CGSize(width: 199, height: 25))
        #expect(frames[1] == CGRect(x: 0, y: 0, width: 99, height: 25))
        #expect(frames[2] == CGRect(x: 100, y: 0, width: 99, height: 12))
        #expect(frames[3] == CGRect(x: 100, y: 13, width: 99, height: 12))
        // Every cell stays inside the minimap, and no two cells overlap.
        let bounds = CGRect(x: 0, y: 0, width: 199, height: 25)
        for cell in cells { #expect(bounds.contains(cell.frame)) }
        for (index, cell) in cells.enumerated() {
            for other in cells[(index + 1)...] { #expect(!cell.frame.intersects(other.frame)) }
        }
    }

    @Test func scalesToTheGivenSizeIndependentlyPerAxis() {
        // 100 | divider | 99 → 200 columns by 50 rows, drawn into 50 × 25 pt.
        let tab = Self.tab([
            Self.pane(1, cols: 100, rows: 50, left: 0, top: 0),
            Self.pane(2, cols: 99, rows: 50, left: 101, top: 0),
        ])
        let frames = Self.frames(tab, CGSize(width: 50, height: 25))
        #expect(frames[1] == CGRect(x: 0, y: 0, width: 25, height: 25))
        #expect(frames[2] == CGRect(x: 25.25, y: 0, width: 24.75, height: 25))
    }

    @Test func emptyTabOrEmptySizeHasNoCells() {
        #expect(TabMinimap.cells(for: Self.tab([]), in: CGSize(width: 36, height: 20)).isEmpty)
        let tab = Self.tab([Self.pane(1, cols: 80, rows: 24, left: 0, top: 0)])
        #expect(TabMinimap.cells(for: tab, in: .zero).isEmpty)
        #expect(TabMinimap.cells(for: tab, in: CGSize(width: 36, height: 0)).isEmpty)
    }

    @Test func tappingATabShowsTheCurrentPaneElseTheActivePane() {
        let tab = Self.tab([
            Self.pane(1, cols: 80, rows: 24, left: 0, top: 0),
            Self.pane(2, cols: 80, rows: 24, left: 81, top: 0, active: true),
        ])
        let elsewhere = PaneRef(host: Self.host, pane: 9)
        #expect(TabStripPanes.paneToShow(for: tab, current: elsewhere) == PaneRef(host: Self.host, pane: 2))
        let first = PaneRef(host: Self.host, pane: 1)
        #expect(TabStripPanes.paneToShow(for: tab, current: first) == first)
        #expect(TabStripPanes.paneToShow(for: Self.tab([]), current: first) == nil)
    }
}

@Suite struct KeyMappingDraftTests {
    static func draft(_ key: KeyChoice, character: String = "", modifiers: TerminalKeyModifiers = [], bytes: String) -> KeyMappingDraft {
        var draft = KeyMappingDraft()
        draft.key = key
        draft.character = character
        draft.modifiers = modifiers
        draft.bytesText = bytes
        return draft
    }

    @Test func shiftEnterMapsToEscapeReturn() throws {
        var draft = Self.draft(.enter, modifiers: [.shift], bytes: #"\x1b\r"#)
        draft.label = "  newline in prompt  "
        let mapping = try #require(draft.mapping(among: []))
        #expect(mapping.chord == KeyChord(key: .enter, modifiers: [.shift]))
        #expect(mapping.bytes == Data([0x1B, 0x0D]))
        #expect(mapping.label == "newline in prompt")
        #expect(KeyChordText.hex(mapping.bytes) == "1B 0D")
    }

    /// Whether a hardware key press fires `draft`'s mapping.
    static func fires(_ draft: KeyMappingDraft, on press: HardwareKeyPress) throws -> Bool {
        let mapping = try #require(draft.mapping(among: []))
        return HardwareKeyMapper.map(press, mappings: [mapping]) == .send([.write(mapping.bytes)])
    }

    @Test func characterChordsMatchWhatTheKeyboardsSend() throws {
        let shiftA = HardwareKeyPress(keyCode: 0x04, characters: "A", charactersIgnoringModifiers: "a", modifiers: [.shift])
        let controlA = HardwareKeyPress(keyCode: 0x04, characters: "\u{1}", charactersIgnoringModifiers: "a", modifiers: [.control])
        #expect(try Self.fires(Self.draft(.character, character: "a", modifiers: [.shift], bytes: "x"), on: shiftA))
        #expect(try Self.fires(Self.draft(.character, character: "A", modifiers: [.control], bytes: "x"), on: controlA))

        // Shift+1 types `!` on a US layout and `1` on AZERTY: `!` with Shift matches the first,
        // `1` with Shift only the second, and the editor hints at that.
        let usShift1 = HardwareKeyPress(keyCode: 0x1E, characters: "!", charactersIgnoringModifiers: "1", modifiers: [.shift])
        let azertyShift1 = HardwareKeyPress(keyCode: 0x1E, characters: "1", charactersIgnoringModifiers: "&", modifiers: [.shift])
        let bang = Self.draft(.character, character: "!", modifiers: [.shift], bytes: "x")
        let one = Self.draft(.character, character: "1", modifiers: [.shift], bytes: "x")
        #expect(try Self.fires(bang, on: usShift1))
        #expect(bang.hint == nil)
        #expect(try !Self.fires(one, on: usShift1))
        #expect(try Self.fires(one, on: azertyShift1))
        #expect(one.hint != nil)
        #expect(one.problems(among: []).isEmpty)
        // Option keeps the unshifted key, so Option+Shift+1 needs no hint.
        #expect(Self.draft(.character, character: "1", modifiers: [.shift, .option], bytes: "x").hint == nil)
    }

    @Test func characterMustBeOneScalar() {
        #expect(Self.draft(.character, character: "", bytes: "x").problems(among: []) == [.characterNotOneScalar])
        #expect(Self.draft(.character, character: "ab", bytes: "x").problems(among: []) == [.characterNotOneScalar])
        #expect(Self.draft(.character, character: "👍🏽", bytes: "x").mapping(among: []) == nil)
        #expect(Self.draft(.character, character: "é", bytes: "x").problems(among: []).isEmpty)
    }

    @Test func bytesMustParse() {
        #expect(Self.draft(.left, modifiers: [.option], bytes: "").problems(among: []) == [.bytesEmpty])
        #expect(Self.draft(.left, modifiers: [.option], bytes: #"\x1"#).problems(among: []) == [.bytesInvalid])
        #expect(Self.draft(.left, modifiers: [.option], bytes: #"\q"#).problems(among: []) == [.bytesInvalid])
        #expect(Self.draft(.left, modifiers: [.option], bytes: #"\eb"#).mapping(among: [])?.bytes == Data([0x1B, 0x62]))
    }

    @Test func aChordMappedElsewhereIsRejectedButItsOwnSavedVersionIsNot() throws {
        let saved = try #require(Self.draft(.right, modifiers: [.option], bytes: #"\ef"#).mapping(among: []))
        let duplicate = Self.draft(.right, modifiers: [.option], bytes: #"\eF"#)
        #expect(duplicate.problems(among: [saved]) == [.chordTaken(by: "⌥→")])
        var edited = KeyMappingDraft(editing: saved)
        edited.bytesText = #"\x1bf"#
        #expect(edited.problems(among: [saved]).isEmpty)
    }

    @Test(arguments: [
        KeyChord(key: .character("C"), modifiers: [.control]),
        KeyChord(key: .character("A")),
        KeyChord(key: .character("!"), modifiers: [.shift]),
        KeyChord(key: .character("c"), modifiers: [.control, .option]),
    ])
    func reopeningACharacterMappingKeepsItsChord(chord: KeyChord) throws {
        let saved = KeyMapping(chord: chord, bytes: Data([0x1B]), label: "")
        let draft = KeyMappingDraft(editing: saved)
        #expect(draft.chord == chord)
        #expect(draft.mapping(among: [saved]) == saved)
    }

    @Test func editingRoundTripsASavedMapping() throws {
        let saved = KeyMapping(chord: KeyChord(key: .function(5), modifiers: [.control]), bytes: Data([0x1B, 0x5B, 0x7F, 0x00]), label: "F5")
        let draft = KeyMappingDraft(editing: saved)
        #expect(!draft.isNew)
        #expect(draft.key == .function && draft.functionNumber == 5)
        #expect(draft.mapping(among: [saved]) == saved)
    }

    @Test func savingReplacesByIDOrAppends() throws {
        let first = KeyMapping(chord: KeyChord(key: .enter, modifiers: [.shift]), bytes: Data([0x1B, 0x0D]), label: "a")
        let second = KeyMapping(chord: KeyChord(key: .left, modifiers: [.option]), bytes: Data([0x1B, 0x62]), label: "b")
        var changed = first
        changed.label = "changed"
        #expect(KeyMappingDraft.saving(changed, into: [first, second]) == [changed, second])
        #expect(KeyMappingDraft.saving(second, into: [first]) == [first, second])
    }

    @Test func chordTextOrdersModifiersLikeMacMenus() {
        let chord = KeyChord(key: .character("c"), modifiers: [.command, .shift, .option, .control])
        #expect(KeyChordText.symbols(chord) == "⌃⌥⇧⌘c")
        #expect(KeyChordText.spoken(chord) == "Control Option Shift Command c")
        #expect(KeyChordText.symbols(KeyChord(key: .character(" "))) == "Space")
        #expect(KeyChordText.spoken(KeyChord(key: .left, modifiers: [.option])) == "Option Left arrow")
    }
}

@Suite struct KeyRowEditingTests {
    @Test func addableKeysAreTheCatalogueMinusTheRowInCatalogueOrder() {
        let addable = KeyRowEditing.addableKeys(to: KeyRowConfiguration.default.keys)
        #expect(Set(addable).isDisjoint(with: KeyRowConfiguration.default.keys))
        #expect(addable.count + KeyRowConfiguration.default.keys.count == KeyRowKey.allCases.count)
        #expect(addable == KeyRowKey.allCases.filter(addable.contains))
        #expect(KeyRowEditing.addableKeys(to: KeyRowKey.allCases).isEmpty)
    }
}
