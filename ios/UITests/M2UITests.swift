import UIKit
import XCTest

/// The fixture text `scripts/m2-fixtures.sh ui-text` prints into the `m2Text` pane.
enum M2Fixture {
    static let word = "m2word"
    /// Each of the first 30 rows: the word five times, one blank between.
    static let wordRow = Array(repeating: word, count: 5).joined(separator: " ")
    static let wordRows = 30
    static let longLine = "m2-long:" + (1...80).map { String(format: "%03d", $0) }.joined(separator: ".")
    static let wideLine = "m2-wide:漢字かなカナ😀🍣"
}

/// What XCUITest can drive of M2 on a real device (DESIGN §10.5, §7.3, §7.5), each test in its own
/// launch:
/// - a long-press on a word selects it and shows the edit menu; its Copy puts the word on the
///   pasteboard (pasted into the jump palette's search field, since the runner cannot read the
///   pasteboard on a device; a sentinel is copied there first in the same launch, so a Copy that
///   writes nothing fails) and the keyboard stays down;
/// - the pane menu's Reader shows the wrapped 327-column line as one line and the wide line once;
/// - a long-press on the bottom bar opens the workspace overview, and a tap on another pane's card
///   shows that pane (locally) and closes it;
/// - on the soft keyboard's accessory bar, a D-pad swipe sends one arrow, a held drag repeats, a
///   tap sends nothing, and an upward swipe on `-` sends `_`. This test reports the keys it sent
///   (`reportTypedKeys`), so `scripts/ui-tests.sh` checks its launch's trace against SetClientId
///   plus that many SendKeyDown;
/// - on iPad (§7.7), a three-pane tab shows as three splits, and a tap on another split moves the
///   focus there (the header's "pane i of n") without raising the keyboard, locally only (the
///   launch's trace stays browse-only, so no SetFocusedPane);
/// - on iPad in landscape (§7.7), a tap on a Board tab row shows its pane in the detail column
///   only: the Board stays in the sidebar and no second terminal opens there;
/// - Settings' gesture switches (§7.3): both exist; each is set off before the pinch legs (the
///   default-off rule itself is checked on fresh settings in GesturesAndPasteTests); with "Pinch
///   in to open the overview" off a pinch in only zooms, with it on the same pinch opens the
///   overview. Both end off. (The 2-finger tab swipe has no XCUITest gesture: the scripted M2
///   exercise's tab-swipe step covers it, paging on the iPhone simulator of
///   `scripts/sim-session.sh --m2-only` and staying on iPad, which has no content swipes.)
final class M2UITests: XCTestCase {
    static let launchArguments = ["-iwez.hardwareKeyboard", "NO"]

    // MARK: Selection

    @MainActor func testLongPressSelectsWordAndEditMenuCopies() throws {
        let config = try UITestConfig.load()
        XCUIDevice.shared.orientation = .portrait
        let screen = try XCTUnwrap(IWezApp.launchTerminal(
            config, pane: config.m2Text, extraArguments: Self.launchArguments, requiresBottomBar: false)).screen
        let lines = screen.waitForContent(timeout: 20) { $0.filter { $0 == M2Fixture.wordRow }.count >= 10 }
        XCTAssertGreaterThanOrEqual(lines.filter { $0 == M2Fixture.wordRow }.count, 10, "the text pane's word rows: \(lines)")
        try Self.copySentinel(on: screen)
        XCTAssertEqual(screen.app.keyboards.count, 0, "the keyboard is up before the long-press")

        // Column 3 of an 80-column pane at fit width lies inside the first word of every word row;
        // a fifth of the way down is inside the first 30 of its 40 rows.
        let frame = screen.content.frame
        let point = screen.content.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: frame.width * 3.5 / 80, dy: frame.height * 0.2))
        let app = screen.app
        point.press(forDuration: 1.0)

        XCTAssertNotNil(
            screen.waitForEditMenuItem("Copy", timeout: 5), "no edit menu with Copy after a long-press on the word")
        XCTAssertTrue(screen.editMenuHasItem("Select Visible"), "the edit menu lacks Select Visible")
        XCTAssertTrue(screen.editMenuHasItem("Copy visible / last N lines…"), "the edit menu lacks the copy sheet entry")
        XCTAssertEqual(screen.app.keyboards.count, 0, "a selection raised the keyboard (§10.5: input stays as it was)")
        // Paging a compact menu forward hides Copy: a tap on the selection shows the menu again
        // from its first page.
        if !screen.editMenuItem("Copy").exists { point.tap() }
        let copy = try XCTUnwrap(
            screen.waitForEditMenuItem("Copy", timeout: 5), "no Copy after a tap on the selection")
        copy.tap()
        XCTAssertFalse(copy.waitForExistence(timeout: 1) && copy.isHittable, "the edit menu stayed after Copy")
        XCTAssertEqual(screen.app.keyboards.count, 0, "Copy raised the keyboard")

        // The runner cannot read the pasteboard on a device: iOS refuses a background app's reads
        // ("Pasteboard com.apple.UIKit.pboard.general is not available at this time"). The app
        // pastes it instead, into the jump palette's search field (a bottom-bar tap), which sends
        // nothing to the pane and keeps no text: the field then holds exactly the selected word.
        XCTAssertTrue(screen.bottomBar.waitForExistence(timeout: 5), "no bottom bar to open the jump palette")
        screen.bottomBar.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5), "a tap on the bottom bar opened no jump palette")
        // The iPad's shortcuts bar over the soft keyboard has Paste; otherwise the field's edit menu.
        var paste = screen.waitForEditMenuItem("Paste", timeout: 3)
        if paste == nil {
            search.tap()
            paste = screen.waitForEditMenuItem("Paste", timeout: 3)
        }
        if paste == nil {
            search.press(forDuration: 1.0)
            paste = screen.waitForEditMenuItem("Paste", timeout: 3)
        }
        try XCTUnwrap(paste, "no Paste for the jump palette's search field").tap()
        let pasted = IWezApp.waitUntil(timeout: 5, (search.value as? String) == M2Fixture.word)
        XCTAssertTrue(pasted, "Copy did not put the word on the pasteboard: the pasted search reads \(String(describing: search.value))")
    }

    /// Something other than the word, copied in this launch before the long-press: typed into the
    /// jump palette's search field (a bottom-bar tap), selected with a double tap and copied from the
    /// field's edit menu; the palette then closes with its cancellation button. Nothing reaches the
    /// pane. When the field's menu never offers Copy (seen on the iPhone simulator, run
    /// 20260928-221754), the runner writes the sentinel to the general pasteboard itself: a write
    /// needs no permission, and the later paste check needs only that the word replaced something.
    @MainActor private static func copySentinel(on screen: TerminalScreenElements) throws {
        let app = screen.app
        XCTAssertTrue(screen.bottomBar.waitForExistence(timeout: 5), "no bottom bar to open the jump palette")
        screen.bottomBar.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5), "a tap on the bottom bar opened no jump palette")
        search.typeText(pasteboardSentinel)
        if let copy = copyItemForTypedWord(in: search, on: screen) {
            copy.tap()
        } else {
            print("ui-test note sentinel=runner-write (no Copy in the search field's menu)")
            UIPasteboard.general.string = pasteboardSentinel
        }
        // The palette's Cancel (`palette.cancel`): iOS 27 shows it as "Cancel" on iPad. On iPhone
        // an active search puts its own "Close" in the bar, and that first tap only ends the search
        // (iPhone simulator run 20260928-214123); so prefer the identifier and tap again, bounded,
        // while the palette is still up.
        let bar = app.navigationBars["Jump"]
        var lastLabel = ""
        for _ in 0..<3 where search.exists {
            let byID = bar.buttons["palette.cancel"]
            let cancel = byID.exists ? byID : bar.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "Close"])).firstMatch
            guard cancel.waitForExistence(timeout: 5) else { break }
            lastLabel = cancel.label
            cancel.tap()
            _ = search.waitForNonExistence(timeout: 3)
        }
        XCTAssertFalse(search.exists, "the jump palette stayed after its \(lastLabel.isEmpty ? "Cancel or Close (none found)" : lastLabel)")
        _ = IWezApp.waitUntil(timeout: 5, app.keyboards.count == 0)
    }

    /// Selects the word typed into `field` and returns the edit menu's Copy; nil when none shows.
    /// First it lets the sheet settle: the software keyboard can arrive after the typing and move
    /// the sheet up, and a double tap synthesized at the field's old place while it moves selects
    /// nothing. Then a double tap on the text, 70 pt into the field (past the magnifier), not at
    /// the field's centre beyond the end of a short text; failing that, a long press there and the
    /// menu's Select All.
    @MainActor private static func copyItemForTypedWord(in field: XCUIElement, on screen: TerminalScreenElements) -> XCUIElement? {
        _ = IWezApp.waitUntil(timeout: 5, (field.value as? String) == pasteboardSentinel)
        _ = screen.app.keyboards.firstMatch.waitForExistence(timeout: 3)
        _ = IWezApp.waitForStableFrame(field, timeout: 3)
        let onText = { field.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: min(70, field.frame.width / 2), dy: 0)) }
        onText().doubleTap()
        if let copy = screen.waitForEditMenuItem("Copy", timeout: 4) { return copy }
        _ = IWezApp.waitForStableFrame(field, timeout: 3)
        onText().press(forDuration: 1.0)
        if let copy = screen.waitForEditMenuItem("Copy", timeout: 2) { return copy }
        guard let selectAll = screen.waitForEditMenuItem("Select All", timeout: 3) else { return nil }
        selectAll.tap()
        return screen.waitForEditMenuItem("Copy", timeout: 4)
    }

    /// One word (a double tap selects all of it), unlike the fixture's word.
    static let pasteboardSentinel = "iwezsentinel"

    // MARK: Reader

    @MainActor func testReaderShowsTheWrappedLineAsOneLine() throws {
        let config = try UITestConfig.load()
        XCUIDevice.shared.orientation = .portrait
        let screen = try XCTUnwrap(IWezApp.launchTerminal(
            config, pane: config.m2Text, extraArguments: Self.launchArguments, requiresBottomBar: false)).screen
        let app = screen.app
        _ = screen.waitForContent(timeout: 20) { $0.contains(M2Fixture.wideLine) }

        let menu = app.descendants(matching: .any).matching(identifier: "terminal.actionsMenu").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "no pane menu")
        menu.tap()
        // A SwiftUI Menu shows as a UIKit menu, whose items keep their labels but not their
        // accessibility identifiers.
        let reader = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "terminal.reader", "Reader")).firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 5), "the pane menu has no Reader entry")
        reader.tap()

        let long = app.staticTexts.matching(NSPredicate(format: "label == %@", M2Fixture.longLine))
        XCTAssertTrue(long.firstMatch.waitForExistence(timeout: 10), "the Reader does not show the long line as one line")
        XCTAssertEqual(long.count, 1, "the long line shows \(long.count) times")
        let pieces = app.staticTexts.matching(NSPredicate(
            format: "label BEGINSWITH %@ AND label != %@", "m2-long:", M2Fixture.longLine))
        XCTAssertEqual(pieces.count, 0, "a wrap point of the long line was not joined: \(pieces.allElementsBoundByIndex.map(\.label))")
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", M2Fixture.wideLine)).count, 1,
            "the wide line is not shown once, each wide character once")

        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "the Reader has no Done button")
        done.tap()
        XCTAssertTrue(long.firstMatch.waitForNonExistence(timeout: 5), "the Reader stayed open after Done")
        XCTAssertNotNil(screen.waitForPosition(timeout: 5), "the terminal is not back after the Reader")
    }

    // MARK: Overview

    @MainActor func testBottomBarLongPressOpensOverviewAndCardShowsPane() throws {
        let config = try UITestConfig.load()
        XCUIDevice.shared.orientation = .portrait
        let launched = try XCTUnwrap(IWezApp.launchTerminal(config, pane: config.gesture149, extraArguments: Self.launchArguments))
        let screen = launched.screen
        let before = launched.position

        screen.bottomBar.press(forDuration: 0.8)
        XCTAssertTrue(screen.overview.waitForExistence(timeout: 5), "a long-press on the bottom bar did not open the overview")
        let cards = screen.app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "overview.pane."))
        XCTAssertGreaterThanOrEqual(cards.count, before.count, "the overview shows \(cards.count) pane cards for \(before.count) panes")
        let other = cards.allElementsBoundByIndex.first { !$0.isSelected && $0.isHittable }
        let card = try XCTUnwrap(other, "no card of another pane to tap")
        let cardID = card.identifier
        card.tap()

        XCTAssertTrue(screen.overview.waitForNonExistence(timeout: 5), "the overview stayed after a tap on \(cardID)")
        let after = screen.waitForPositionChange(from: before, timeout: 5)
        XCTAssertNotNil(after, "the terminal is not on screen after the overview")
        XCTAssertNotEqual(after, before, "a tap on \(cardID) did not show another pane")
    }

    // MARK: Accessory bar

    @MainActor func testAccessoryDPadAndSwipeUp() throws {
        let config = try UITestConfig.load()
        XCUIDevice.shared.orientation = .portrait
        let screen = try XCTUnwrap(IWezApp.launchTerminal(
            config, pane: config.m2Keys, extraArguments: Self.launchArguments, requiresBottomBar: false)).screen
        let app = screen.app
        let ready = screen.waitForContent(timeout: 15) { $0.contains("keys ready") }
        XCTAssertTrue(ready.contains("keys ready"), "the keys.pl pane never showed \"keys ready\": \(ready)")
        XCTAssertEqual(KeyboardTests.receivedBytes(ready), [], "the keys.pl pane had received bytes before the test")

        screen.content.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "a tap on the content raised no keyboard")
        let pad = screen.labelled("Arrow pad")
        let hyphen = screen.labelled("Hyphen")
        XCTAssertTrue(pad.waitForExistence(timeout: 5), "no D-pad on the accessory bar")
        XCTAssertTrue(hyphen.exists, "no - key on the accessory bar")
        let arrow = { (letter: String) in ["k1b ^[", "k5b [", "k\(letter == "C" ? "43" : "44") \(letter)"] }
        func received() -> [String] { KeyboardTests.receivedBytes(screen.contentLines) }
        func wait(for count: Int) -> [String] {
            let deadline = Date().addingTimeInterval(5)
            var bytes = received()
            while bytes.count < count, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.2)
                bytes = received()
            }
            return bytes
        }

        // A swipe right: one Right arrow.
        let center = pad.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 25, dy: 0)),
                     withVelocity: XCUIGestureVelocity(rawValue: 1500), thenHoldForDuration: 0)
        var bytes = wait(for: 3)
        XCTAssertEqual(bytes, arrow("C"), "a D-pad swipe right")
        let afterSwipe = bytes.count

        // A drag left held 0.8 s: the first Left at once, then repeats from 0.3 s.
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -25, dy: 0)),
                     withVelocity: XCUIGestureVelocity(rawValue: 1500), thenHoldForDuration: 0.8)
        bytes = wait(for: afterSwipe + 6)
        let lefts = Array(bytes.dropFirst(afterSwipe))
        XCTAssertGreaterThanOrEqual(lefts.count / 3, 2, "a held D-pad drag sent \(lefts.count / 3) Left arrows, want repeats")
        XCTAssertEqual(lefts, Array((0..<(lefts.count / 3)).map { _ in arrow("D") }.joined()), "a held D-pad drag left")
        Thread.sleep(forTimeInterval: 0.5)
        let afterDrag = received().count

        // A tap: nothing.
        pad.tap()
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(received().count, afterDrag, "a D-pad tap sent something")

        // An upward swipe on -: its alternate _.
        let key = hyphen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        key.press(forDuration: 0.05, thenDragTo: key.withOffset(CGVector(dx: 0, dy: -30)),
                  withVelocity: XCUIGestureVelocity(rawValue: 1500), thenHoldForDuration: 0)
        bytes = wait(for: afterDrag + 1)
        XCTAssertEqual(Array(bytes.dropFirst(afterDrag)), ["k5f _"], "an upward swipe on -")

        Thread.sleep(forTimeInterval: 1)
        let all = received()
        attach(all.joined(separator: "\n"), name: "accessory-bar-pane-bytes")
        let keys = all.filter { $0 == "k1b ^[" }.count + all.filter { $0 == "k5f _" }.count
        reportTypedKeys(test: "accessory-bar", pane: config.m2Keys, keys: keys)
    }

    // MARK: Splits

    @MainActor func testSplitTapMovesFocusLocally() throws {
        guard IWezApp.isPad else { throw XCTSkip("real splits are iPad only (§7.7)") }
        let config = try UITestConfig.load()
        XCUIDevice.shared.orientation = .portrait
        let launched = try XCTUnwrap(IWezApp.launchTerminal(
            config, pane: config.m2Split, extraArguments: Self.launchArguments, requiresBottomBar: false))
        let screen = launched.screen
        let app = screen.app
        let layout = IWezApp.windowLayout(app)
        let splits = app.descendants(matching: .any).matching(identifier: "terminal.splits").firstMatch
        let shown = splits.waitForExistence(timeout: 15)
        if !shown, layout.windowed {
            // A window the system gave compact width shows the iPhone layout, without splits
            // (§7.7). scripts/ui-tests.sh fails simulator/full-screen-apps for a windowed launch.
            throw XCTSkip("no splits in the app's \(layout.note); run it with full-screen apps")
        }
        XCTAssertTrue(shown, "the three-pane tab does not show as splits (\(layout.note))")
        let contents = app.descendants(matching: .any).matching(identifier: "terminal.content")
        let deadline = Date().addingTimeInterval(10)
        while contents.count != 3, Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        let views = contents.allElementsBoundByIndex
        XCTAssertEqual(views.count, 3, "want one content view per split")
        guard views.count == 3 else { return }
        // Tab-major order: the left pane, then the right column top to bottom.
        let left = try XCTUnwrap(views.min { $0.frame.minX < $1.frame.minX })
        let right = views.filter { $0 != left }.sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertEqual(launched.position.index, 1, "the launch pane is the tab's first split")
        var position = launched.position
        for (element, index) in [(right[0], 2), (right[1], 3), (left, 1)] {
            element.tap()
            let moved = screen.waitForPositionChange(from: position, timeout: 5)
            XCTAssertEqual(moved?.index, index, "a tap on split \(index) did not focus it")
            XCTAssertEqual(app.keyboards.count, 0, "a tap on an unfocused split raised the keyboard")
            XCTAssertEqual(contents.count, 3, "the splits changed after a focus tap")
            position = moved ?? position
        }
    }

    // MARK: Board

    @MainActor func testBoardRowShowsItsPaneInTheDetailColumnOnly() throws {
        guard IWezApp.isPad else { throw XCTSkip("the Board sidebar beside a detail column is iPad only (§7.7)") }
        let config = try UITestConfig.load()
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let app = IWezApp.launch(config, pane: IWezApp.noPane, extraArguments: Self.launchArguments)
        let board = app.navigationBars["iWez"]
        XCTAssertTrue(board.waitForExistence(timeout: 30), "no Board after a launch without a pane")
        let layout = IWezApp.windowLayout(app)
        if layout.windowed {
            // A window the system gave compact width shows the iPhone layout: no sidebar (§7.7).
            throw XCTSkip("no sidebar in the app's \(layout.note); run it with full-screen apps")
        }
        XCTAssertTrue(IWezApp.waitUntil(timeout: 10, board.isHittable), "the landscape launch hid the Board (\(layout.note))")
        let screen = TerminalScreenElements(app: app)
        let headers = app.descendants(matching: .any).matching(identifier: "terminal.header")
        // Each tap goes through the sidebar's navigation; a terminal pushed there shows a second
        // header beside the detail column's. The pause gives such a push time to land.
        for pane in [config.commands, config.gesture149, config.commands] {
            let row = try XCTUnwrap(Self.boardRow(app, "board.tab.\(pane)", beside: board), "no Board row for pane \(pane)")
            row.tap()
            XCTAssertNotNil(screen.waitForPosition(timeout: 30), "a tap on pane \(pane)'s row showed no terminal")
            Thread.sleep(forTimeInterval: 2)
            XCTAssertEqual(headers.count, 1, "a tap on pane \(pane)'s row showed \(headers.count) terminals")
            XCTAssertTrue(board.exists && board.isHittable, "a tap on pane \(pane)'s row took the Board out of the sidebar")
        }
    }

    /// The Board row `identifier`, scrolled into view with drags on the Board's column: toward the
    /// row when the list has built it off screen, else down for the first half of the drags and
    /// back up for the rest (the list builds only the rows near the screen, and an earlier lookup
    /// may have left it scrolled past the row); nil when it is not hittable after `maxDrags` drags.
    private static func boardRow(
        _ app: XCUIApplication, _ identifier: String, beside board: XCUIElement, maxDrags: Int = 16
    ) -> XCUIElement? {
        let row = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        let window = app.windows.firstMatch
        let column = board.frame.midX / max(window.frame.width, 1)
        for drag in 0..<maxDrags {
            if row.exists, row.isHittable { return row }
            let towardTop = row.exists ? row.frame.midY < window.frame.midY : drag >= maxDrags / 2
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: column, dy: towardTop ? 0.35 : 0.75))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: column, dy: towardTop ? 0.75 : 0.35))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        return row.exists && row.isHittable ? row : nil
    }

    // MARK: Gesture switches

    @MainActor func testPinchToOverviewFollowsItsSettingsSwitch() throws {
        let config = try UITestConfig.load()
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in
            let app = IWezApp.launchSettings(config)
            _ = IWezApp.setSwitch(app, "settings.pinchToOverview", on: false)
            _ = IWezApp.setSwitch(app, "settings.twoFingerTabSwipe", on: false)
            app.terminate()
        }
        var settings = IWezApp.launchSettings(config)
        XCTAssertNotNil(IWezApp.settingsSwitch(settings, "settings.twoFingerTabSwipe"), "no tab-swipe switch")
        XCTAssertTrue(IWezApp.setSwitch(settings, "settings.twoFingerTabSwipe", on: false), "the tab-swipe switch stays on")
        XCTAssertTrue(IWezApp.setSwitch(settings, "settings.pinchToOverview", on: false), "the pinch switch stays on")
        settings.terminate()

        // Off: a pinch in well past fit-width only zooms.
        var screen = try XCTUnwrap(IWezApp.launchTerminal(
            config, pane: config.m2Text, extraArguments: Self.launchArguments, requiresBottomBar: false)).screen
        _ = screen.waitForContent(timeout: 20) { $0.contains(M2Fixture.wideLine) }
        screen.content.pinch(withScale: 0.25, velocity: -1)
        XCTAssertFalse(screen.overview.waitForExistence(timeout: 3), "a pinch opened the overview with its switch off")
        screen.app.terminate()

        // On: the same pinch opens the overview.
        settings = IWezApp.launchSettings(config)
        XCTAssertTrue(IWezApp.setSwitch(settings, "settings.pinchToOverview", on: true), "the pinch switch did not turn on")
        settings.terminate()
        screen = try XCTUnwrap(IWezApp.launchTerminal(
            config, pane: config.m2Text, extraArguments: Self.launchArguments, requiresBottomBar: false)).screen
        _ = screen.waitForContent(timeout: 20) { $0.contains(M2Fixture.wideLine) }
        screen.content.pinch(withScale: 0.25, velocity: -1)
        XCTAssertTrue(screen.overview.waitForExistence(timeout: 5), "a pinch in did not open the overview with its switch on")
        if screen.overviewDone.exists { screen.overviewDone.tap() }
        XCTAssertTrue(screen.overview.waitForNonExistence(timeout: 5), "the overview stayed after Done")
        screen.app.terminate()
    }
}
