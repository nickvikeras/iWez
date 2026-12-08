import XCTest

/// Typing (DESIGN §6.6, §7.2, §7.6), each test in its own throwaway pane:
/// - a tap on the content raises the keyboard and arms input (the input chip reads "typing into …"),
///   and keys typed on the soft keyboard reach an idle shell pane;
/// - hardware keys reach a `fixtures/keys.pl` pane as exactly their bytes.
/// Each test reports how many keys it sent (`reportTypedKeys`); `scripts/ui-tests.sh` checks the
/// panes' text with `get-text` afterwards and each launch's PDU trace against SetClientId plus one
/// SendKeyDown per reported key.
final class KeyboardTests: XCTestCase {
    /// The text typed, then Return. The pane's shell prints it back as the line `ui`.
    static let command = "echo ui"
    static let output = "ui"
    /// Typed after the command and deleted again before Return (soft keyboard only).
    static let extra = "x"

    @MainActor func testTapRaisesKeyboardAndTypingReachesPane() throws {
        // load() fails the test before any launch when the seed is not a throwaway.
        let config = try UITestConfig.load()
        // Portrait on every device: the soft keyboard's key frames stay in one coordinate space.
        XCUIDevice.shared.orientation = .portrait
        // No -iwez.hardwareKeyboard override: the app's own detection decides. The simulator
        // reports its Mac keyboard as attached yet can show the full soft keyboard; a soft
        // keyboard on screen arms input all the same (§6.6). When the soft keyboard stays off
        // screen, the hardware path below arms input with its first key press. The test never
        // uses the bottom bar (a keyboard frame can collapse it).
        let screen = try XCTUnwrap(IWezApp.launchTerminal(config, pane: config.keys, requiresBottomBar: false)).screen
        let app = screen.app
        let before = screen.waitForContent(timeout: 15) { !$0.allSatisfy(\.isEmpty) }
        XCTAssertFalse(before.contains(Self.output), "the keys pane already shows a line \"\(Self.output)\": \(before)")
        XCTAssertFalse(
            before.contains { $0.hasSuffix(Self.command) || $0.hasSuffix(Self.command + Self.extra) },
            "the keys pane's line already holds typed text: \(before)")

        screen.content.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "a tap on the content raised no keyboard input")

        // The soft keyboard's own keys, so every character goes through KeyInputView.insertText
        // (the key-input view is hidden from accessibility, so XCUIApplication.typeText has no
        // focused element to type into). When the simulator has its hardware keyboard connected,
        // the soft keyboard stays off screen (its keys have no hit point): the text then goes in as
        // hardware key presses (KeyInputView.pressesBegan → HardwareKeyMapper), and the first press
        // arms input and is itself sent (§6.6).
        // XCUITest can report an off-screen soft keyboard's keys as hittable; judge by the frame.
        let eKey = keyboard.keys["e"]
        let softKeysOnScreen = eKey.waitForExistence(timeout: 3) && eKey.isHittable
            && app.windows.firstMatch.frame.contains(CGPoint(x: eKey.frame.midX, y: eKey.frame.midY))
        let path = softKeysOnScreen ? "soft-keyboard-insertText" : "hardware-key-presses"
        attach(path, name: "typing-path")
        print("keyboard-test input_path=\(path)")
        let sentKeys: Int
        if softKeysOnScreen {
            // `echo uix`, then Delete (§6.6: deleteBackward → Backspace), then Return.
            let characters = Array(Self.command + Self.extra)
            assertArmed(screen, path: path)
            for character in characters {
                try tapKey(character == " " ? "space" : String(character), on: keyboard)
            }
            try tapKey("delete", on: keyboard)
            try tapReturn(on: keyboard)
            sentKeys = characters.count + 2
        } else {
            // `echo ui`, then Return as `typeKey("\n")`: XCUITest synthesizes a Return press (HID
            // usage 0x28) only from "\n", and its synthesized Delete never reaches the app, so
            // this path types no extra character to delete (M1-3; the hardware-key test marks
            // the gap).
            let characters = Array(Self.command)
            app.typeKey(String(characters[0]), modifierFlags: [])
            assertArmed(screen, path: path)
            for character in characters.dropFirst() {
                app.typeKey(String(character), modifierFlags: [])
            }
            app.typeKey("\n", modifierFlags: [])
            sentKeys = characters.count + 1
        }
        reportTypedKeys(test: "tap-typing", pane: config.keys, keys: sentKeys)

        let after = screen.waitForContent(timeout: 15) { $0.contains(Self.output) }
        attach(after.joined(separator: "\n"), name: "keys-pane-value")
        XCTAssertTrue(after.contains(Self.output), "the pane never showed the line \"\(Self.output)\": \(after)")
    }

    /// Hardware keys (§6.6, §7.6) into a keys.pl pane, which prints every byte it reads: `u`, `i`,
    /// Tab, Up and Return arrive as exactly their bytes, each key once. XCUITest synthesizes a
    /// Return press (HID usage 0x28) only from `typeKey("\n")`; its synthesized Delete and Escape
    /// reach neither `pressesBegan` nor `deleteBackward`, so those two are expected failures here
    /// and wait for a real keyboard (M1-3).
    @MainActor func testHardwareKeysReachPaneAsTheirBytes() throws {
        let config = try UITestConfig.load()
        XCUIDevice.shared.orientation = .portrait
        let screen = try XCTUnwrap(
            IWezApp.launchTerminal(config, pane: config.hardwareKeys, requiresBottomBar: false)
        ).screen
        let app = screen.app
        let ready = screen.waitForContent(timeout: 15) { $0.contains("keys ready") }
        XCTAssertTrue(ready.contains("keys ready"), "the keys.pl pane never showed \"keys ready\": \(ready)")
        XCTAssertEqual(Self.receivedBytes(ready), [], "the keys.pl pane had received bytes before the test typed")
        screen.content.tap()
        // The tap focuses the terminal only once the double-tap has failed, and taking first
        // responder brings up a keyboard session; the simulator's keyboard report can also come
        // mid-launch and focus it then. A key synthesized before that session is up reaches no
        // responder, so the first key waits until the ⌨︎ button says the terminal has the keyboard.
        let focusedLabels = ["Hide keyboard", "Stop typing into the terminal"]
        let focused = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label IN %@", focusedLabels), object: screen.keyboardButton)
        XCTAssertEqual(
            XCTWaiter.wait(for: [focused], timeout: 10), .completed,
            "the tap never gave the terminal the keyboard: ⌨︎ button \"\(screen.keyboardButton.label)\"")
        print("keyboard-test input_path=hardware-key-presses")
        attach("hardware key presses", name: "typing-path")
        // On a device with no keyboard attached the tap raises the soft keyboard, and the first key
        // XCUITest synthesizes attaches a hardware keyboard: the soft keyboard drops and comes back
        // (the app logs input-disarm soft-keyboard-down, then input-arm soft-keyboard, about a
        // second apart) and that press reaches neither pressesBegan nor insertText. A Shift press
        // takes that place: the app sends nothing for a modifier alone (§6.6, `HardwareKeyMapper`),
        // and `u` below stays the first key sent. The keys start once the keyboard has settled.
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        Thread.sleep(forTimeInterval: 1)
        app.typeKey(XCUIKeyboardKey.shift, modifierFlags: [])
        Thread.sleep(forTimeInterval: 2.5)

        var expected: [String] = []
        // The keys the test sent, for the launch's PDU trace (one SendKeyDown each): every key it
        // requires counts as soon as it is typed, so a key that never arrives fails the trace
        // check too; a key that `mayNotArrive` (Delete, Escape) counts only once it arrives.
        var sentKeys = 0
        // Presses one key; true once the pane has printed exactly the bytes so far plus `bytes`.
        func press(_ bytes: [String], timeout: TimeInterval = 10, mayNotArrive: Bool = false, _ type: () -> Void) -> Bool {
            type()
            if !mayNotArrive { sentKeys += 1 }
            let want = expected + bytes
            let lines = screen.waitForContent(timeout: timeout) { Self.receivedBytes($0) == want }
            guard Self.receivedBytes(lines) == want else { return false }
            expected = want
            if mayNotArrive { sentKeys += 1 }
            return true
        }
        func received() -> [String] { Self.receivedBytes(screen.contentLines) }

        XCTAssertTrue(press(["k75 u"]) { app.typeKey("u", modifierFlags: []) }, "u: \(received())")
        assertArmed(screen, path: "hardware-key-presses")
        XCTAssertTrue(press(["k69 i"]) { app.typeKey("i", modifierFlags: []) }, "i: \(received())")
        XCTAssertTrue(press(["k09 ^I"]) { app.typeKey(XCUIKeyboardKey.tab, modifierFlags: []) }, "Tab: \(received())")
        XCTAssertTrue(
            press(["k1b ^[", "k5b [", "k41 A"]) { app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: []) },
            "Up: \(received())")
        XCTAssertTrue(press(["k0d ^M"]) { app.typeKey("\n", modifierFlags: []) }, "Return: \(received())")

        let synthesisGap = XCTExpectedFailure.Options()
        // A device or a later Xcode that delivers them passes too.
        synthesisGap.isStrict = false
        XCTExpectFailure(
            "M1-3: XCUITest's synthesized Delete/Escape never reach the app (no pressesBegan, no deleteBackward)",
            options: synthesisGap
        ) {
            XCTAssertTrue(
                press(["k7f ^?"], timeout: 5, mayNotArrive: true) { app.typeKey(XCUIKeyboardKey.delete, modifierFlags: []) },
                "Delete: \(received())")
            XCTAssertTrue(
                press(["k1b ^["], timeout: 5, mayNotArrive: true) { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) },
                "Escape: \(received())")
        }
        reportTypedKeys(test: "hardware-keys", pane: config.hardwareKeys, keys: sentKeys)

        // No key arrives twice or late.
        Thread.sleep(forTimeInterval: 1)
        let after = screen.contentLines
        attach(after.joined(separator: "\n"), name: "hardware-keys-pane-value")
        XCTAssertEqual(Self.receivedBytes(after), expected, "the keys.pl pane's bytes")
    }

    /// The keys.pl lines `k<two hex digits> <cat -v form>` among the content's rows, in order.
    static func receivedBytes(_ lines: [String]) -> [String] {
        lines.filter { $0.wholeMatch(of: #/k[0-9a-f]{2} \S+/#) != nil }
    }

    /// The input chip shows "typing into …" (§6.6).
    @MainActor
    private func assertArmed(_ screen: TerminalScreenElements, path: String) {
        XCTAssertTrue(screen.inputChip.waitForExistence(timeout: 5), "no input chip while typing (\(path))")
        XCTAssertTrue(
            screen.inputChip.label.hasPrefix("typing into"),
            "the input chip does not say input is armed (\(path)): \(screen.inputChip.label)")
        attach(screen.inputChip.label, name: "input-chip")
    }

    struct MissingKey: Error, CustomStringConvertible {
        let name: String
        var description: String { "the soft keyboard has no key \"\(name)\"" }
    }

    @MainActor
    private func tapKey(_ name: String, on keyboard: XCUIElement) throws {
        let key = keyboard.keys[name]
        guard key.waitForExistence(timeout: 3) else { throw MissingKey(name: name) }
        key.tap()
    }

    @MainActor
    private func tapReturn(on keyboard: XCUIElement) throws {
        for name in ["Return", "return", "Enter", "enter"] {
            for candidate in [keyboard.buttons[name], keyboard.keys[name]] where candidate.exists {
                candidate.tap()
                return
            }
        }
        throw MissingKey(name: "Return")
    }
}
