import XCTest

/// VoiceOver reading of the visible rows (DESIGN §12.2; §7.2 terminal content). The fixture pane
/// prints `vo-1` … `vo-5`, then rewrites its last line `vo-tick-<n>` every 2 s. The rows are short
/// because `XCUIVoiceOverService.Output.utterance` is cut at 64 characters on the iOS 27 simulator
/// (two utterances of exactly 64, one ending mid-word, in ui-tests-sim-20260927-120506): the
/// content's whole speech, "Terminal" and six rows, stays under that.
final class VoiceOverTests: XCTestCase {
    static let fixtureLines = (1...5).map { "vo-\($0)" }
    static let tickPrefix = "vo-tick-"

    /// The content's accessibility value holds the fixture lines in order, one per row, and
    /// follows new output; the header, ⌨︎ button, key row (and each of its keys) and bottom bar
    /// have non-empty labels.
    @MainActor func testContentValueHoldsVisibleRowsAndChromeIsLabelled() throws {
        let config = try UITestConfig.load()
        if !IWezApp.isPad { XCUIDevice.shared.orientation = .portrait }
        let screen = try XCTUnwrap(IWezApp.launchTerminal(config, pane: config.voiceOver)).screen

        let lines = screen.waitForContent(timeout: 30) { Self.tick(in: $0) != nil }
        attach(lines.joined(separator: "\n"), name: "voiceover-value")
        XCTAssertTrue(
            Self.containsInOrder(lines, Self.fixtureLines),
            "the content's value lacks the fixture lines in order, one per row: \(lines)")
        let firstTick = try XCTUnwrap(Self.tick(in: lines), "no \(Self.tickPrefix)<n> line in the value: \(lines)")
        let updated = screen.waitForContent(timeout: 12) { (Self.tick(in: $0) ?? firstTick) != firstTick }
        XCTAssertNotEqual(
            Self.tick(in: updated), firstTick,
            "the content's value did not follow new output within 12 s (still tick \(firstTick))")

        XCTAssertFalse(screen.header.label.isEmpty, "the header has no accessibility label")
        XCTAssertNotNil(PanePosition(screen.header.value as? String ?? ""), "the header's value is not \"pane i of n\"")
        XCTAssertTrue(screen.keyboardButton.waitForExistence(timeout: 5), "no ⌨︎ button")
        XCTAssertFalse(screen.keyboardButton.label.isEmpty, "the ⌨︎ button has no accessibility label")
        XCTAssertFalse(screen.bottomBar.label.isEmpty, "the bottom bar has no accessibility label")
        XCTAssertTrue(screen.keyRow.waitForExistence(timeout: 5), "no key row")
        XCTAssertFalse(screen.keyRow.label.isEmpty, "the key row has no accessibility label")
        let keys = screen.keyRow.buttons.allElementsBoundByIndex
        XCTAssertFalse(keys.isEmpty, "the key row exposes no buttons")
        for (index, key) in keys.enumerated() {
            XCTAssertFalse(key.label.isEmpty, "key row button \(index) has no accessibility label")
        }
        let labels = [
            "header=\(screen.header.label)", "keyboardButton=\(screen.keyboardButton.label)",
            "bottomBar=\(screen.bottomBar.label)", "keyRow=\(screen.keyRow.label)",
        ] + keys.map { "key=\($0.label)" }
        attach(labels.joined(separator: "\n"), name: "voiceover-labels")
    }

    /// With VoiceOver on (XCUIDevice.voiceOverService), moving through the screen reaches the
    /// content, whose speech holds the fixture lines in order and the tick row; then VoiceOver's
    /// last spoken phrase (`currentSpeech`) follows new output with a later tick. On iPad the Board
    /// sidebar (§7.7) comes first in VoiceOver's order, a row per workspace and pane of the host, so
    /// the walk there is longer.
    @MainActor func testVoiceOverSpeaksVisibleRows() throws {
        let config = try UITestConfig.load()
        if !IWezApp.isPad { XCUIDevice.shared.orientation = .portrait }
        let screen = try XCTUnwrap(IWezApp.launchTerminal(config, pane: config.voiceOver)).screen
        // On iPad the Board sidebar comes first in VoiceOver's order; the walk below is long
        // enough to pass it and the terminal's own chrome.
        let maxMoves = IWezApp.isPad ? 160 : 40
        let lines = screen.waitForContent(timeout: 30) { Self.tick(in: $0) != nil }
        XCTAssertTrue(Self.containsInOrder(lines, Self.fixtureLines), "fixture lines not on screen: \(lines)")

        let voiceOver = XCUIDevice.shared.voiceOverService
        do {
            try voiceOver.enable()
        } catch {
            #if targetEnvironment(simulator)
            throw XCTSkip("VoiceOver did not start on this simulator: \(error)")
            #else
            XCTFail("VoiceOver did not start: \(error)")
            return
            #endif
        }
        defer { try? voiceOver.disable() }

        var spoken: [String] = []
        var contentSpeech: String?
        for _ in 0..<maxMoves {
            guard let utterance = try? voiceOver.moveForward().utterance else { continue }
            spoken.append(utterance)
            if Self.speechContainsInOrder(utterance, [Self.fixtureLines[0]]) {
                contentSpeech = utterance
                break
            }
        }
        attach(spoken.joined(separator: "\n---\n"), name: "voiceover-speech")
        let speech = try XCTUnwrap(contentSpeech, "VoiceOver never spoke the fixture lines in \(maxMoves) moves")
        XCTAssertTrue(
            Self.speechContainsInOrder(speech, Self.fixtureLines),
            "VoiceOver's speech lacks the fixture lines in order: \(speech)")
        let firstTick = Self.tick(inText: speech)
        XCTAssertNotNil(firstTick, "VoiceOver's speech of the content lacks the last row \(Self.tickPrefix)<n>: \(speech)")

        // Every distinct phrase VoiceOver speaks while the content stays focused and prints.
        var heard: [String] = []
        var later: String?
        let started = Date()
        while Date().timeIntervalSince(started) < 12 {
            Thread.sleep(forTimeInterval: 1)
            guard let current = try? voiceOver.currentSpeech().utterance else { continue }
            let entry = String(format: "t=%.0fs %@", Date().timeIntervalSince(started), current)
            if heard.last.map({ !$0.hasSuffix(current) }) ?? true { heard.append(entry) }
            if let tick = Self.tick(inText: current), tick != firstTick {
                later = current
                break
            }
        }
        if later == nil {
            // Whether the content's speech holds the new output once VoiceOver reads it again.
            _ = try? voiceOver.moveBackward()
            let refocused = (try? voiceOver.moveForward().utterance) ?? "none"
            heard.append("refocused: \(refocused)")
        }
        attach(heard.isEmpty ? "none" : heard.joined(separator: "\n---\n"), name: "voiceover-speech-after-output")
        XCTAssertNotNil(
            later,
            "VoiceOver's speech of the content did not follow new output within 12 s (first tick "
                + "\(firstTick.map(String.init) ?? "none"); heard: \(heard.joined(separator: " | ")))")
    }

    // MARK: Helpers

    /// The tick number on the last row that has one.
    static func tick(in lines: [String]) -> Int? {
        lines.reversed().lazy.compactMap { line -> Int? in
            guard line.hasPrefix(tickPrefix) else { return nil }
            return Int(line.dropFirst(tickPrefix.count))
        }.first
    }

    /// The last tick number anywhere in `text` (speech need not keep one row per line).
    static func tick(inText text: String) -> Int? {
        var result: Int?
        var rest = Substring(text)
        while let range = rest.range(of: tickPrefix) {
            rest = rest[range.upperBound...]
            let digits = rest.prefix { $0.isNumber }
            if let value = Int(digits) { result = value }
        }
        return result
    }

    /// Whether `expected` appear as whole lines of `lines`, in that order.
    static func containsInOrder(_ lines: [String], _ expected: [String]) -> Bool {
        var remaining = expected[...]
        for line in lines where line == remaining.first {
            remaining = remaining.dropFirst()
            if remaining.isEmpty { return true }
        }
        return remaining.isEmpty
    }

    /// Whether `expected` appear in `text` in that order, each not followed by another digit.
    static func speechContainsInOrder(_ text: String, _ expected: [String]) -> Bool {
        var rest = Substring(text)
        for word in expected {
            var found = false
            while let range = rest.range(of: word) {
                rest = rest[range.upperBound...]
                if rest.first?.isNumber != true {
                    found = true
                    break
                }
            }
            if !found { return false }
        }
        return true
    }
}
