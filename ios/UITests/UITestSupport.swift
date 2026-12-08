import Foundation
import XCTest

/// What `scripts/ui-tests.sh` hands the UI tests: the throwaway host record and the fixture panes
/// it created. It arrives base64-encoded JSON in the test runner's `IWEZ_UI_CONFIG` environment
/// variable (xcodebuild's `TEST_RUNNER_IWEZ_UI_CONFIG`).
struct UITestConfig: Decodable, Sendable {
    /// The HostRecord JSON passed to the app as `-iwez.seedHost` (DESIGN §9.1 agent runs).
    let seedHost: String
    /// The middle tab's pane of a workspace of three tabs of 149-column panes.
    let gesture149: UInt64
    /// The middle tab's pane of a workspace of three tabs of 299-column panes.
    let gesture299: UInt64
    /// A pane printing `vo-1` … `vo-5`, then rewriting a last line `vo-tick-<n>` every 2 s.
    let voiceOver: UInt64
    /// An idle shell pane the soft-keyboard typing test types into.
    let keys: UInt64
    /// A `fixtures/keys.pl` pane the hardware-key test types into: it prints every byte it reads
    /// on its own line as `k<two hex digits> <cat -v form>`.
    let hardwareKeys: UInt64
    /// An idle shell pane in a workspace of its own, which the shortcut test opens a tab beside.
    let commands: UInt64
    /// An 80x40 pane printing 30 rows of `m2word m2word …`, then the 327-column line
    /// `M2Fixture.longLine` (five wrapped rows) and `M2Fixture.wideLine`.
    let m2Text: UInt64
    /// An 80x40 `fixtures/keys.pl` pane the accessory-bar test sends its D-pad arrows and swipe-up
    /// alternate into.
    let m2Keys: UInt64
    /// The left pane of a 120x40 tab split into three (left, right top, right bottom), for the
    /// iPad split-focus test.
    let m2Split: UInt64
    /// A shell pane that sets the `open_url` user var for other clients at its first Return and
    /// runs `bin/wezterm-browser` at its second (`BrowserLoginTests`, §4.9).
    let browserLogin: UInt64

    static let environmentKey = "IWEZ_UI_CONFIG"
    /// Typing and gestures only ever reach throwaway muxes (DESIGN §9 "Throwaway-server safety").
    static let throwawaySocketPrefix = "/tmp/iwez-"

    enum LoadError: Error, CustomStringConvertible {
        case missing
        case malformed(String)
        case socketOutsideThrowaway(String)

        var description: String {
            switch self {
            case .missing:
                "no \(UITestConfig.environmentKey) in the test environment: run the UI tests with scripts/ui-tests.sh"
            case .malformed(let why):
                "\(UITestConfig.environmentKey) is malformed: \(why)"
            case .socketOutsideThrowaway(let path):
                "the seeded host's socket \(path) is not a throwaway socket under \(UITestConfig.throwawaySocketPrefix); refusing to type or swipe"
            }
        }
    }

    /// The config, or a thrown `LoadError` after an `XCTFail`, before any app launch, when it is
    /// missing or its host's socket is outside `/tmp/iwez-`.
    static func load() throws -> UITestConfig {
        do {
            return try decode(ProcessInfo.processInfo.environment[environmentKey])
        } catch {
            XCTFail(String(describing: error))
            throw error
        }
    }

    static func decode(_ encoded: String?) throws -> UITestConfig {
        guard let encoded, !encoded.isEmpty else { throw LoadError.missing }
        guard let data = Data(base64Encoded: encoded) else { throw LoadError.malformed("not base64") }
        let config: UITestConfig
        do {
            config = try JSONDecoder().decode(UITestConfig.self, from: data)
        } catch {
            throw LoadError.malformed(String(describing: error))
        }
        guard let record = try? JSONSerialization.jsonObject(with: Data(config.seedHost.utf8)) as? [String: Any],
              let socket = record["socketPath"] as? String
        else { throw LoadError.malformed("seedHost has no socketPath") }
        guard isThrowawaySocket(socket) else { throw LoadError.socketOutsideThrowaway(socket) }
        return config
    }

    /// `/tmp/iwez-<name>/…` with no `.` or `..` component, so the path cannot leave that directory.
    static func isThrowawaySocket(_ path: String) -> Bool {
        guard path.hasPrefix(throwawaySocketPrefix) else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return !components.contains("..") && !components.contains(".") && components.count >= 4
    }
}

/// The terminal screen's elements, by the accessibility identifiers of IWezUI's Terminal views.
@MainActor
struct TerminalScreenElements {
    let app: XCUIApplication

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    var header: XCUIElement { element("terminal.header") }
    var content: XCUIElement { element("terminal.content") }
    var bottomBar: XCUIElement { element("terminal.bottomBar") }
    var keyRow: XCUIElement { element("terminal.keyRow") }
    var keyboardButton: XCUIElement { element("terminal.keyboardButton") }
    var inputChip: XCUIElement { element("terminal.inputChip") }
    /// The workspace overview (§10.5), a full-screen cover over the terminal.
    var overview: XCUIElement { element("overview") }
    var overviewDone: XCUIElement { element("overview.done") }

    /// The edit menu's item titled `title` (§10.5: Copy, Select Visible, "Copy visible / last N
    /// lines…"), as a menu item or a button, whichever the system shows.
    func editMenuItem(_ title: String) -> XCUIElement {
        let menuItem = app.menuItems[title]
        return menuItem.exists ? menuItem : app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    /// Waits for the edit menu's item titled `title`, a menu item or a button; nil when neither
    /// shows within `timeout`.
    func waitForEditMenuItem(_ title: String, timeout: TimeInterval) -> XCUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            let item = editMenuItem(title)
            if item.exists { return item }
            Thread.sleep(forTimeInterval: 0.2)
        } while Date() < deadline
        return nil
    }

    /// Whether the edit menu has an item titled `title`, paging it forward when it does not fit:
    /// the horizontal edit menu of a compact-width window (iPhone, a windowed iPad) shows only its
    /// first items (iPhone simulator runs 20260928-222307 and -224210: menu items Copy and Select
    /// Visible) and puts the rest behind its pager buttons, "Previous Page" / "Next Page" (run
    /// -225234), which are not inside `app.menus`. Bounded to a few pages; the menu stays open.
    func editMenuHasItem(_ title: String) -> Bool {
        if editMenuItem(title).exists { return true }
        let forward = NSPredicate(format: "identifier IN %@ OR label IN %@",
            ["forward", "chevron.forward", "chevron.right"], ["Next Page", "Forward", "Next", "chevron.forward"])
        for _ in 0..<3 {
            let arrow = app.buttons.matching(forward).firstMatch
            guard arrow.exists, arrow.isHittable else {
                let buttons = app.buttons.allElementsBoundByIndex.map { "\($0.identifier)|\($0.label)" }
                print("ui-test edit-menu no Next Page for '\(title)'; buttons: \(buttons)")
                return false
            }
            arrow.tap()
            if waitForEditMenuItem(title, timeout: 1) != nil { return true }
        }
        return false
    }

    /// The first element whose accessibility label is `label` (the accessory bar's keys).
    func labelled(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    var window: XCUIElement { app.windows.firstMatch }

    /// The header's "pane i of n" (§7.2), nil when the terminal is not on screen.
    var position: PanePosition? {
        guard header.exists, let value = header.value as? String else { return nil }
        return PanePosition(value)
    }

    /// Waits until the header reads "pane i of n" for some pane.
    func waitForPosition(timeout: TimeInterval) -> PanePosition? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let position { return position }
            _ = header.waitForExistence(timeout: 1)
        } while Date() < deadline
        return position
    }

    /// The first position other than `old` within `timeout`, or the position at the end.
    func waitForPositionChange(from old: PanePosition?, timeout: TimeInterval) -> PanePosition? {
        let deadline = Date().addingTimeInterval(timeout)
        var current = position
        while current == old, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            current = position
        }
        return current
    }

    /// The content's accessibility value: the visible rows, one line per row.
    var contentLines: [String] {
        guard let value = content.value as? String else { return [] }
        return value.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Waits until the content's lines satisfy `condition`; returns the last lines read.
    func waitForContent(timeout: TimeInterval, _ condition: ([String]) -> Bool) -> [String] {
        let deadline = Date().addingTimeInterval(timeout)
        var lines = contentLines
        while !condition(lines), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            lines = contentLines
        }
        return lines
    }
}

/// The header's accessibility value "pane i of n".
struct PanePosition: Hashable, Sendable, CustomStringConvertible {
    let index: Int
    let count: Int

    init(index: Int, count: Int) {
        self.index = index
        self.count = count
    }

    init?(_ value: String) {
        let words = value.split(separator: " ")
        guard words.count == 4, words[0] == "pane", words[2] == "of",
              let index = Int(words[1]), let count = Int(words[3])
        else { return nil }
        self.init(index: index, count: count)
    }

    var description: String { "pane_\(index)_of_\(count)" }
}

@MainActor
enum IWezApp {
    /// Launches iWez seeded with the throwaway host only (`-iwez.seedOnly YES` removes every other
    /// record before anything connects) and opening `pane`. Turns VoiceOver off first, in case an
    /// earlier test left it on.
    static func launch(_ config: UITestConfig, pane: UInt64, extraArguments: [String] = []) -> XCUIApplication {
        let voiceOver = XCUIDevice.shared.voiceOverService
        if voiceOver.isEnabled { try? voiceOver.disable() }
        let app = XCUIApplication()
        app.launchArguments = [
            "-iwez.seedHost", config.seedHost, "-iwez.seedOnly", "YES", "-iwez.openPane", String(pane),
            "-iwez.skipAppLock", "YES", "-iwez.pduTrace", "YES",
        ] + extraArguments
        app.launch()
        return app
    }

    /// A pane id no fixture has: a launch with it opens no pane (the Board, or `-iwez.openScreen`).
    static let noPane: UInt64 = 999_999

    /// Launches with nothing open but Settings (`-iwez.openScreen settings`).
    static func launchSettings(_ config: UITestConfig) -> XCUIApplication {
        launch(config, pane: noPane, extraArguments: ["-iwez.openScreen", "settings"])
    }

    /// The Settings switch `identifier` (`settings.twoFingerTabSwipe`, `settings.pinchToOverview`),
    /// scrolled into view: a Form builds only the rows on screen, and the Gestures section sits
    /// below the key row, key mapping, accessory bar and saved commands sections. Scrolls with
    /// coordinate drags on the form (a collection view is rarely hittable itself: its hit point
    /// lands on a row), up while the switch is not built yet or below the form's middle, down once
    /// it has scrolled past the top; at most `maxDrags` drags. Nil when it is not hittable within
    /// `timeout`.
    static func settingsSwitch(
        _ app: XCUIApplication, _ identifier: String, timeout: TimeInterval = 20, maxDrags: Int = 16
    ) -> XCUIElement? {
        let toggle = app.switches[identifier]
        let deadline = Date().addingTimeInterval(timeout)
        var drags = 0
        repeat {
            if toggle.exists, toggle.isHittable { return toggle }
            if drags < maxDrags, let form = settingsForm(app) {
                let up = !toggle.exists || toggle.frame.midY > form.frame.midY
                let from = form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.75 : 0.3))
                let to = form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.3 : 0.75))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
                drags += 1
            } else {
                Thread.sleep(forTimeInterval: 0.5)
            }
        } while Date() < deadline
        return toggle.exists && toggle.isHittable ? toggle : nil
    }

    /// The Settings form: of the collection views on screen, the one holding a switch or the
    /// "Hosts" section, else the last (the frontmost; on iPad the Board's list may linger behind
    /// Settings in the sidebar).
    private static func settingsForm(_ app: XCUIApplication) -> XCUIElement? {
        let window = app.windows.firstMatch.frame
        let forms = app.collectionViews.allElementsBoundByIndex.filter {
            $0.exists && !$0.frame.isEmpty && (window.isEmpty || $0.frame.intersects(window))
        }
        return forms.first { $0.switches.count > 0 }
            ?? forms.first { $0.staticTexts["Hosts"].exists }
            ?? forms.last
    }

    /// Waits until `element`'s frame reads the same twice 0.3 s apart (a sheet that the arriving
    /// keyboard moves has settled); false when it still moved at `timeout`.
    static func waitForStableFrame(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var last = element.frame
        repeat {
            Thread.sleep(forTimeInterval: 0.3)
            let now = element.frame
            if now == last, !now.isEmpty { return true }
            last = now
        } while Date() < deadline
        return false
    }

    /// The app's window beside the screen, e.g. "window 375x667 of screen 834x1210 (windowed)":
    /// in the iPad's Windowed Apps or Stage Manager mode the app can get a window smaller than the
    /// screen, and a compact-width window shows no splits or tab strip.
    static func windowLayout(_ app: XCUIApplication) -> (window: CGRect, screen: CGRect, windowed: Bool, note: String) {
        let window = app.windows.firstMatch.frame
        let screen = XCUIApplication(bundleIdentifier: "com.apple.springboard").frame
        // By area, so a landscape window against a portrait-reported screen still reads full.
        let windowed = !screen.isEmpty && window.width * window.height < screen.width * screen.height * 0.98
        let note = "window \(Int(window.width))x\(Int(window.height)) of screen \(Int(screen.width))x\(Int(screen.height))"
            + (windowed ? " (windowed)" : "")
        return (window, screen, windowed, note)
    }

    /// Sets a Settings switch (`settings.twoFingerTabSwipe`, `settings.pinchToOverview`) to `on`;
    /// false when the switch is missing or did not change.
    static func setSwitch(_ app: XCUIApplication, _ identifier: String, on: Bool) -> Bool {
        guard let toggle = settingsSwitch(app, identifier) else { return false }
        let isOn = { (toggle.value as? String) == "1" }
        if isOn() == on { return true }
        toggle.tap()
        if !waitUntil(timeout: 2, isOn() == on) {
            // The row's label may take the tap; the switch sits at the trailing edge.
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        }
        return waitUntil(timeout: 2, isOn() == on)
    }

    /// Polls `condition` until it holds or `timeout` passes; its last answer.
    static func waitUntil(timeout: TimeInterval, _ condition: @autoclosure () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        return condition()
    }

    /// Launches and waits for the opened pane's terminal: the header reads "pane i of n" and, when
    /// `requiresBottomBar`, the bottom bar is hittable within 10 s (it is not while a rotation or
    /// the launch's layout settles). Fails the test and returns nil otherwise. On iPad it prints
    /// `ui-test layout <windowLayout note>`, which `scripts/ui-tests.sh` sums up in its summary.
    static func launchTerminal(
        _ config: UITestConfig, pane: UInt64, extraArguments: [String] = [], timeout: TimeInterval = 90,
        requiresBottomBar: Bool = true
    ) -> (screen: TerminalScreenElements, position: PanePosition)? {
        let app = launch(config, pane: pane, extraArguments: extraArguments)
        let screen = TerminalScreenElements(app: app)
        guard let position = screen.waitForPosition(timeout: timeout) else {
            XCTFail("pane \(pane): the terminal header never read \"pane i of n\" within \(Int(timeout)) s")
            return nil
        }
        let layout = isPad ? windowLayout(app).note : nil
        if let layout { print("ui-test layout \(layout)") }
        guard !requiresBottomBar || (screen.bottomBar.waitForExistence(timeout: 10)
            && waitUntil(timeout: 10, screen.bottomBar.isHittable))
        else {
            XCTFail("pane \(pane): no hittable bottom bar" + (layout.map { " (\($0))" } ?? ""))
            return nil
        }
        return (screen, position)
    }

    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
}

extension XCTestCase {
    /// Keeps `text` in the result bundle as a named attachment.
    @MainActor
    func attach(_ text: String, name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Reports the number of `SendKeyDown` PDUs a typing test sent to `pane` in one launch, as the
    /// line `keyboard-test typed test=<name> pane=<id> keys=<n>` (printed and attached).
    /// `scripts/ui-tests.sh` checks that launch's PDU trace against SetClientId followed by
    /// exactly `keys` SendKeyDown, and fails any trace with input PDUs no report names.
    @MainActor
    func reportTypedKeys(test: String, pane: UInt64, keys: Int) {
        let line = "keyboard-test typed test=\(test) pane=\(pane) keys=\(keys)"
        print(line)
        attach(line, name: "typed-keys")
    }

    /// Reports the action PDUs a test sent to `pane`'s host in one launch, in order, as the line
    /// `ui-test actions test=<name> pane=<id> pdus=<Name>,<Name>…` (printed and attached).
    /// `scripts/ui-tests.sh` checks that launch's PDU trace against SetClientId followed by exactly
    /// those action PDUs.
    @MainActor
    func reportActions(test: String, pane: UInt64, pdus: [String]) {
        let line = "ui-test actions test=\(test) pane=\(pane) pdus=\(pdus.joined(separator: ","))"
        print(line)
        attach(line, name: "actions")
    }
}
