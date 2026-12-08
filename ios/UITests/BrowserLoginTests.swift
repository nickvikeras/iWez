import XCTest

/// Browser logins (DESIGN §4.9) on a device against the throwaway on the remote Linux host, through the pane
/// `scripts/ui-tests.sh` spawns for it (`uibrowser`). That pane waits for a Return, then sets the
/// `open_url` user var for another client ("Other-Mac") and for none (the empty name), prints
/// `browser-login other-clients-asked`, waits for a second Return, prints `wezterm cli
/// list-clients`, and runs the user's own `bin/wezterm-browser` with an https URL whose
/// `redirect_uri` is `http://127.0.0.1:17846/iwez-login-callback`. The URL is httpbin.org's
/// `redirect-to`, which redirects the login sheet to that loopback URL; the throwaway's
/// `uihttp` pane serves 127.0.0.1:17846 on the remote host.
///
/// The test checks what the device shows: nothing for the other clients' values; for its own, the
/// system's consent alert, then the sheet, which closes by itself once the redirect was served
/// through the loopback forward. The script checks the host side: the `uihttp` pane logged the
/// callback request, the `uibrowser` pane printed "Opening in the browser of iWez (iPad)", and the
/// app log says the login ended because it was served.
///
/// The simulator shares the Mac's loopback with the throwaway on the Mac, so the forward and the
/// callback server would bind the same port: the test runs on devices only.
final class BrowserLoginTests: XCTestCase {
    static let readyLine = "browser-login ready"
    static let othersAskedLine = "browser-login other-clients-asked"

    @MainActor func testOpenURLForThisDeviceShowsALoginWhoseRedirectReachesTheHost() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("needs a device: on the simulator the forward and the throwaway share the Mac's loopback")
        #else
        let config = try UITestConfig.load()
        let pane = config.browserLogin
        let screen = try XCTUnwrap(IWezApp.launchTerminal(config, pane: pane, requiresBottomBar: false)).screen
        let app = screen.app
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // The consent alert shows over the app; whether the app or SpringBoard hosts it varies.
        let anyAlert = { () -> XCUIElement? in
            [app.alerts.firstMatch, springboard.alerts.firstMatch].first { $0.exists }
        }
        let ready = screen.waitForContent(timeout: 15) { $0.contains(Self.readyLine) }
        XCTAssertTrue(ready.contains(Self.readyLine), "the browser-login pane is not ready: \(ready)")

        // The first Return also registers this device with the mux (SetClientId, §4.3).
        let sentKeys = 2
        try pressReturn(screen)
        let asked = screen.waitForContent(timeout: 15) { $0.contains(Self.othersAskedLine) }
        XCTAssertTrue(asked.contains(Self.othersAskedLine), "the pane never asked for the other clients: \(asked)")
        // Values naming another client or none open nothing here.
        Thread.sleep(forTimeInterval: 5)
        XCTAssertNil(anyAlert(), "an open_url for another client showed \(anyAlert()?.label ?? "")")
        XCTAssertEqual(app.state, .runningForeground, "an open_url for another client left the app")

        try pressReturn(screen)
        reportTypedKeys(test: "browser-login", pane: pane, keys: sentKeys)
        // iOS asks whether iWez may use the site to sign in (a non-ephemeral session).
        XCTAssertTrue(IWezApp.waitUntil(timeout: 20, anyAlert() != nil), "no sign-in consent alert after wezterm-browser")
        let consent = try XCTUnwrap(anyAlert())
        attach(consent.label, name: "consent-alert")
        let proceed = consent.buttons["Continue"]
        XCTAssertTrue(proceed.exists, "the consent alert has no Continue: \(consent.buttons.allElementsBoundByIndex.map(\.label))")
        proceed.tap()
        XCTAssertTrue(consent.waitForNonExistence(timeout: 10), "the consent alert stayed after Continue")

        // The sheet loads httpbin.org, follows its redirect to the loopback callback, and closes
        // once the forward reports the callback served. Its chrome has a Cancel button; the
        // element tree while it shows is kept for the record.
        let sheetCancel = app.buttons["Cancel"]
        let sheetSeen = sheetCancel.waitForExistence(timeout: 20)
        attach(app.debugDescription, name: "login-sheet-tree")
        print("ui-test browser-login sheet_seen=\(sheetSeen ? "yes" : "no")")
        let closed = IWezApp.waitUntil(
            timeout: 60, !sheetCancel.exists && anyAlert() == nil && screen.header.exists && screen.header.isHittable)
        let after = screen.contentLines
        attach(after.joined(separator: "\n"), name: "browser-login-pane")
        XCTAssertTrue(closed, "the login sheet did not close within 60 s of Continue")
        XCTAssertEqual(app.state, .runningForeground, "the login left the app")
        #endif
    }

    /// Return into the pane: the soft keyboard's Return key when it shows, else a hardware Return
    /// (§6.6); either arms input first.
    @MainActor
    private func pressReturn(_ screen: TerminalScreenElements) throws {
        let app = screen.app
        if !app.keyboards.firstMatch.exists { screen.content.tap() }
        let keyboard = app.keyboards.firstMatch
        if keyboard.waitForExistence(timeout: 5) {
            for name in ["Return", "return", "Enter", "enter"] {
                for candidate in [keyboard.buttons[name], keyboard.keys[name]] where candidate.exists && candidate.isHittable {
                    candidate.tap()
                    return
                }
            }
        }
        app.typeKey("\n", modifierFlags: [])
    }
}
