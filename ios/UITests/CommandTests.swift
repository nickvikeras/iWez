import XCTest

/// The §7.6 hardware-keyboard shortcuts on a terminal, pressed as XCUITest key presses: each
/// shows its visible effect.
/// - Cmd+W asks to close the pane (§7.10 "asks first"), and the window stays: the app's Close pane
///   command, or on iPadOS 26+ the system Close (`performClose:`), which the focused terminal
///   answers with the same Close pane (the app logs `command close via=performClose`); Cancel
///   sends nothing;
/// - Cmd+T opens a new tab: its pane shows, one pane more in the workspace;
/// - Cmd+K shows the jump palette;
/// - Cmd+Shift+B closes the palette and shows the Board.
/// Cmd+T sends SetClientId and one SpawnV2 (§4.3); the test reports that as
/// `ui-test actions test=commands pane=<id> pdus=SpawnV2`, and `scripts/ui-tests.sh` checks the
/// launch's PDU trace against exactly that.
final class CommandTests: XCTestCase {
    @MainActor func testShortcutsOnATerminal() throws {
        let config = try UITestConfig.load()
        let pane = config.commands
        let launched = try XCTUnwrap(IWezApp.launchTerminal(config, pane: pane, requiresBottomBar: false))
        let screen = launched.screen
        let app = screen.app

        // The system Close that Cmd+W triggers reaches the pane only through the focused terminal's
        // responder chain. The simulator reports the terminal's focus (`hasKeyboardFocus`) within
        // a few seconds of launch. On the device the synthesized hardware keyboard attaches only
        // with its first key press, so no focus shows; then press Shift alone (a modifier sends no
        // bytes; the app logs it as `result=ignore`) and give the terminal a moment. The device's
        // automation tree does not report the zero-size key-input view's focus even then, so the
        // wait is not asserted: the confirmation below is the proof.
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        if !focused.waitForExistence(timeout: 5) {
            app.typeKey(XCUIKeyboardKey.shift.rawValue, modifierFlags: [])
            _ = focused.waitForExistence(timeout: 3)
        }

        // Cmd+W: the close-pane confirmation, over a window that stays.
        app.typeKey("w", modifierFlags: .command)
        let close = app.alerts.firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5), "Cmd+W showed no close-pane confirmation")
        XCTAssertTrue(close.buttons["Close pane"].exists, "the Cmd+W alert is not the close-pane confirmation")
        XCTAssertEqual(app.state, .runningForeground, "Cmd+W closed the app's window")
        XCTAssertTrue(screen.header.exists, "Cmd+W left the terminal")
        if close.buttons["Cancel"].exists { close.buttons["Cancel"].tap() }
        XCTAssertTrue(close.waitForNonExistence(timeout: 5), "the close-pane confirmation stayed after Cancel")
        XCTAssertEqual(screen.waitForPosition(timeout: 5), launched.position, "Cancel changed the pane on display")

        // Cmd+T: a new tab, whose pane the terminal shows (§7.10).
        let before = try XCTUnwrap(screen.waitForPosition(timeout: 5), "no terminal after the confirmation closed")
        app.typeKey("t", modifierFlags: .command)
        reportActions(test: "commands", pane: pane, pdus: ["SpawnV2"])
        let newTab = PanePosition(index: before.count + 1, count: before.count + 1)
        let deadline = Date().addingTimeInterval(20)
        var after = screen.position
        while after != newTab, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            after = screen.position
        }
        XCTAssertEqual(after, newTab, "Cmd+T from \(before) did not show a new last tab's pane")

        // Cmd+K: the jump palette, over the terminal; the Board is not on screen.
        let board = app.navigationBars["iWez"]
        XCTAssertFalse(board.exists && board.isHittable, "the Board was on screen over the terminal")
        app.typeKey("k", modifierFlags: .command)
        let palette = app.navigationBars["Jump"]
        XCTAssertTrue(palette.waitForExistence(timeout: 5), "Cmd+K showed no palette")

        // Cmd+Shift+B: the palette closes and the Board ("iWez") shows (`AppRouter.showBoard`).
        app.typeKey("b", modifierFlags: [.command, .shift])
        XCTAssertTrue(palette.waitForNonExistence(timeout: 5), "Cmd+Shift+B left the palette up")
        XCTAssertTrue(board.waitForExistence(timeout: 5), "Cmd+Shift+B showed no Board")
        XCTAssertTrue(board.isHittable, "Cmd+Shift+B: the Board is not on screen")
    }
}
