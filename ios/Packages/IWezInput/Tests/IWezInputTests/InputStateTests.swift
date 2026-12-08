import Foundation
import IWezModel
import Testing
@testable import IWezInput

let start = ContinuousClock.now

func at(_ milliseconds: Int) -> ContinuousClock.Instant {
    start.advanced(by: .milliseconds(milliseconds))
}

@MainActor
@Suite struct ModifierLatchTests {
    @Test func tapOnceForAOneShotThatTheNextKeyConsumes() {
        let latch = ModifierLatch()
        latch.tap(.control, at: at(0))
        #expect(latch.state(of: .control) == .oneShot)
        #expect(latch.active == [.control])
        #expect(latch.consume() == [.control])
        #expect(latch.state(of: .control) == .off)
        #expect(latch.consume() == [])
    }

    @Test func doubleTapWithinTheWindowLocks() {
        let latch = ModifierLatch()
        latch.tap(.option, at: at(0))
        latch.tap(.option, at: at(399))
        #expect(latch.state(of: .option) == .locked)
        #expect(latch.consume() == [.option])
        #expect(latch.consume() == [.option])
        latch.tap(.option, at: at(5_000))
        #expect(latch.state(of: .option) == .off)
    }

    @Test func aSecondTapAfterTheWindowReleases() {
        let latch = ModifierLatch()
        latch.tap(.control, at: at(0))
        latch.tap(.control, at: at(400))
        #expect(latch.state(of: .control) == .off)
        // The window runs from the tap that set the one-shot.
        latch.tap(.control, at: at(1_000))
        latch.tap(.control, at: at(1_100))
        #expect(latch.state(of: .control) == .locked)
    }

    @Test func modifiersLatchIndependently() {
        let latch = ModifierLatch()
        latch.tap(.control, at: at(0))
        latch.tap(.control, at: at(100))
        latch.tap(.shift, at: at(200))
        latch.tap(.option, at: at(300))
        #expect(latch.active == [.control, .shift, .option])
        #expect(latch.consume() == [.control, .shift, .option])
        #expect(latch.active == [.control])
    }
}

@MainActor
@Suite struct AccessoryBarConfigurationTests {
    @Test func defaultIsTheDesignedBarWithTheSwipeUpAlternates() {
        let bar = AccessoryBarConfiguration.default
        #expect(bar.fixed.map(\.key.label)
            == ["esc", "ctrl", "alt", "tab", "←", "↓", "↑", "→", "⇧⏎", "|", "~", "/", "-"])
        #expect(bar.scrollable.map(\.key.label) == ["✥", "paste", "pgup", "pgdn", "home", "end", "^C", "✎"])
        let alternates = (bar.fixed + bar.scrollable).compactMap { item in
            item.alternate.map { "\(item.key.label)→\($0.label)" }
        }
        #expect(alternates == ["tab→⇧tab", "|→&", "~→`", "/→\\", "-→_", "pgup→pgdn"])
        let all = bar.fixed + bar.scrollable
        #expect(Set(all.map(\.key)).count == all.count)
    }

    @Test func barKeysTakeTheLatchedModifiers() {
        let latch = ModifierLatch()
        latch.tap(.control, at: at(0))
        #expect(AccessoryBarKey.left.action.items(adding: latch.consume()) == [.key(.left, [.control])])
        #expect(AccessoryBarKey.left.action.items(adding: latch.consume()) == [.key(.left, [])])
        #expect(AccessoryBarKey.shiftEnter.action.items(adding: []) == [.key(.enter, [.shift])])
        #expect(AccessoryBarKey.controlC.action.items(adding: []) == [.key(.character("c"), [.control])])
        #expect(AccessoryBarKey.hyphen.action.items(adding: [.control]) == [.key(.character("-"), [.control])])
        latch.tap(.option, at: at(1_000))
        #expect(AccessoryBarKey.shiftEnter.action.items(adding: latch.consume()) == [.key(.enter, [.shift, .option])])
        #expect(AccessoryBarKey.control.action.items(adding: [.option]).isEmpty)
        #expect(AccessoryBarKey.composer.action.items(adding: [.option]).isEmpty)
        #expect(AccessoryBarKey.dPad.action.items(adding: [.option]).isEmpty)
    }

    @Test func editsKeepEachKeyOnceAndAlternatesOnSendingKeys() {
        var bar = AccessoryBarConfiguration.default
        #expect(!bar.addableKeys.contains(.escape))
        #expect(bar.addableKeys.contains(.underscore))
        #expect(bar.addableKeys == AccessoryBarKey.allCases.filter(bar.addableKeys.contains))

        bar.add(.escape, to: .scrollable)
        #expect(bar == .default)
        bar.add(.underscore, to: .scrollable)
        #expect(bar.scrollable.last == AccessoryBarItem(.underscore))

        bar.move(.controlC, to: .fixed)
        #expect(bar.fixed.last?.key == .controlC)
        bar.move(.pageUp, to: .fixed)
        #expect(bar.fixed.last == AccessoryBarItem(.pageUp, alternate: .pageDown))
        bar.move(.hyphen, to: .scrollable)
        #expect(bar.scrollable.first == AccessoryBarItem(.hyphen, alternate: .underscore))

        bar.setAlternate(.enter, for: .escape)
        #expect(bar.fixed.first == AccessoryBarItem(.escape, alternate: .enter))
        bar.setAlternate(.composer, for: .escape)
        bar.setAlternate(.escape, for: .escape)
        bar.setAlternate(.enter, for: .control)
        #expect(bar.fixed.first == AccessoryBarItem(.escape, alternate: .enter))
        #expect(bar.fixed[1] == AccessoryBarItem(.control))
        bar.setAlternate(nil, for: .escape)
        #expect(bar.fixed.first == AccessoryBarItem(.escape))

        bar.remove(.dPad)
        #expect(bar.group(of: .dPad) == nil)
        #expect(bar.addableKeys.contains(.dPad))
    }
}

@Suite struct AccessoryKeySwipeTests {
    private let hyphen = AccessoryBarItem(.hyphen, alternate: .underscore)

    @Test func anUpwardSwipeOnAKeyWithAnAlternateSendsTheAlternate() {
        #expect(hyphen.action(afterTouchMovedBy: CGPoint(x: 3, y: -20), liftedOnKey: false)
            == AccessoryBarKey.underscore.action)
        #expect(hyphen.action(afterTouchMovedBy: CGPoint(x: 0, y: -16), liftedOnKey: true)
            == AccessoryBarKey.underscore.action)
    }

    @Test func aKeyWithoutAnAlternateSendsItselfForAnUpwardSwipe() {
        let escape = AccessoryBarItem(.escape)
        #expect(escape.action(afterTouchMovedBy: CGPoint(x: 0, y: -20), liftedOnKey: true) == AccessoryBarKey.escape.action)
        #expect(escape.action(afterTouchMovedBy: CGPoint(x: 0, y: -60), liftedOnKey: false) == nil)
    }

    @Test func shortSidewaysAndDownwardMovesSendTheKey() {
        for translation in [CGPoint(x: 0, y: -15), CGPoint(x: 25, y: -20), CGPoint(x: -20, y: -20), CGPoint(x: 0, y: 30)] {
            #expect(hyphen.action(afterTouchMovedBy: translation, liftedOnKey: true) == AccessoryBarKey.hyphen.action)
            #expect(hyphen.action(afterTouchMovedBy: translation, liftedOnKey: false) == nil)
        }
    }
}

@Suite struct PasteGuardTests {
    @Test func lineLimit() {
        let five = (1...5).map(String.init).joined(separator: "\n")
        #expect(!PasteGuard.needsConfirmation(five))
        #expect(!PasteGuard.needsConfirmation(five + "\n"))
        #expect(PasteGuard.needsConfirmation(five + "\n6"))
        #expect(PasteGuard.needsConfirmation((1...6).map(String.init).joined(separator: "\r\n")))
        #expect(!PasteGuard.needsConfirmation(""))
    }

    @Test func byteLimit() {
        #expect(!PasteGuard.needsConfirmation(String(repeating: "a", count: 2048)))
        #expect(PasteGuard.needsConfirmation(String(repeating: "a", count: 2049)))
        // 1024 two-byte characters are 2048 bytes; one more ASCII byte crosses the limit.
        #expect(!PasteGuard.needsConfirmation(String(repeating: "é", count: 1024)))
        #expect(PasteGuard.needsConfirmation(String(repeating: "é", count: 1024) + "a"))
    }
}

@Suite struct KeyRowTapGateTests {
    @Test func showsHalfASecondAfterThePaneAppears() {
        var gate = KeyRowTapGate()
        #expect(!gate.isVisible(at: at(10_000), foreground: true, unlocked: true))
        gate.paneAppeared(at: at(0))
        #expect(!gate.isVisible(at: at(499), foreground: true, unlocked: true))
        #expect(gate.isVisible(at: at(500), foreground: true, unlocked: true))
        #expect(!gate.isVisible(at: at(500), foreground: false, unlocked: true))
        #expect(!gate.isVisible(at: at(500), foreground: true, unlocked: false))
        gate.paneAppeared(at: at(1_000))
        #expect(!gate.isVisible(at: at(1_200), foreground: true, unlocked: true))
        gate.paneDisappeared()
        #expect(!gate.isVisible(at: at(5_000), foreground: true, unlocked: true))
    }

    @Test func ignoresTapsDuringAndJustAfterAGesture() {
        var gate = KeyRowTapGate()
        #expect(gate.accepts(tapAt: at(0)))
        gate.scrollOrPageGestureChanged(active: true, at: at(100))
        #expect(!gate.accepts(tapAt: at(150)))
        gate.scrollOrPageGestureChanged(active: false, at: at(1_000))
        #expect(!gate.accepts(tapAt: at(900)))
        #expect(!gate.accepts(tapAt: at(1_299)))
        #expect(gate.accepts(tapAt: at(1_300)))
    }
}

@Suite struct InputArmingTests {
    private let paneA = PaneRef(host: UUID(), pane: 1)
    private let paneB = PaneRef(host: UUID(), pane: 2)

    private func live(focusedOn pane: PaneRef) -> InputArming {
        var arming = InputArming(sceneForeground: true, sessionLive: true)
        #expect(arming.handle(.focusedPane(pane)).isEmpty)
        return arming
    }

    @Test func softKeyboardOrAccessoryBarArms() {
        var arming = live(focusedOn: paneA)
        #expect(arming.handle(.softKeyboard(up: true)) == [.arm(paneA, .softKeyboard)])
        #expect(arming.handle(.accessoryBar(up: true)).isEmpty)
        #expect(arming.handle(.softKeyboard(up: false)).isEmpty)
        #expect(arming.armedPane == paneA)
        #expect(arming.handle(.accessoryBar(up: false)) == [.disarm(paneA, .accessoryBar(up: false))])
        #expect(arming.armedPane == nil)
    }

    @Test func nothingArmsUntilTheSessionIsLive() {
        var arming = InputArming(sceneForeground: true, sessionLive: false)
        _ = arming.handle(.focusedPane(paneA))
        #expect(arming.handle(.softKeyboard(up: true)).isEmpty)
        #expect(arming.handle(.sessionLive(true)) == [.arm(paneA, .softKeyboard)])
        #expect(arming.handle(.sessionLive(false)) == [.disarm(paneA, .sessionLive(false))])
    }

    @Test func backgroundDisarms() {
        var arming = live(focusedOn: paneA)
        _ = arming.handle(.softKeyboard(up: true))
        #expect(arming.handle(.sceneForeground(false)) == [.disarm(paneA, .sceneForeground(false))])
        #expect(arming.handle(.accessoryBar(up: true)).isEmpty)
        #expect(arming.handle(.sceneForeground(true)) == [.arm(paneA, .softKeyboard)])
    }

    @Test func paneChangeMovesTheGrant() {
        var arming = live(focusedOn: paneA)
        _ = arming.handle(.softKeyboard(up: true))
        #expect(arming.handle(.focusedPane(paneB)) == [.disarm(paneA, .focusedPane(paneB)), .arm(paneB, .softKeyboard)])
        #expect(arming.handle(.focusedPane(nil)) == [.disarm(paneB, .focusedPane(nil))])
    }

    @Test func theFirstHardwarePressWithTheTerminalFocusedArms() {
        var arming = live(focusedOn: paneA)
        #expect(arming.handle(.hardwareKeyPressed).isEmpty)  // terminal not focused yet
        #expect(arming.handle(.terminalFocus(true)).isEmpty)
        #expect(arming.handle(.hardwareKeyPressed) == [.arm(paneA, .hardwareKey)])
        #expect(arming.handle(.hardwareKeyPressed).isEmpty)
        #expect(arming.handle(.terminalFocus(false)) == [.disarm(paneA, .terminalFocus(false))])
        #expect(arming.handle(.terminalFocus(true)).isEmpty)
        #expect(arming.handle(.hardwareKeyPressed) == [.arm(paneA, .hardwareKey)])
    }

    @Test func aHardwarePressArmsOnlyForAFocusedLivePaneInTheForeground() {
        var notLive = InputArming(sceneForeground: true, sessionLive: false)
        _ = notLive.handle(.focusedPane(paneA))
        _ = notLive.handle(.terminalFocus(true))
        #expect(notLive.handle(.hardwareKeyPressed).isEmpty)
        #expect(notLive.handle(.sessionLive(true)).isEmpty, "a press while not live is not remembered")

        var background = InputArming(sceneForeground: false, sessionLive: true)
        _ = background.handle(.focusedPane(paneA))
        _ = background.handle(.terminalFocus(true))
        #expect(background.handle(.hardwareKeyPressed).isEmpty)
        #expect(background.handle(.sceneForeground(true)).isEmpty)

        var noPane = InputArming(sceneForeground: true, sessionLive: true)
        _ = noPane.handle(.terminalFocus(true))
        #expect(noPane.handle(.hardwareKeyPressed).isEmpty)
        #expect(noPane.handle(.focusedPane(paneA)).isEmpty)
    }

    /// A hardware keyboard on the simulator: the tap raises a keyboard frame, and iOS hides and
    /// shows frames around hardware presses. Once a press has armed input, frames coming and going
    /// never disarm it, and every later press is sent.
    @Test func keyboardFramesAroundHardwarePressesNeverDisarm() {
        var arming = live(focusedOn: paneA)
        #expect(arming.handle(.terminalFocus(true)).isEmpty)
        #expect(arming.handle(.softKeyboard(up: true)) == [.arm(paneA, .softKeyboard)])
        #expect(arming.handle(.hardwareKeyPressed).isEmpty)  // armed already; the key is sent
        for _ in 0..<9 {
            #expect(arming.handle(.softKeyboard(up: false)).isEmpty)
            #expect(arming.armedPane == paneA)
            #expect(arming.handle(.hardwareKeyPressed).isEmpty)
            #expect(arming.armedPane == paneA)
            #expect(arming.handle(.softKeyboard(up: true)).isEmpty)
            #expect(arming.handle(.accessoryBar(up: true)).isEmpty)
            #expect(arming.handle(.accessoryBar(up: false)).isEmpty)
        }
        #expect(arming.handle(.softKeyboard(up: false)).isEmpty)
        #expect(arming.condition == .hardwareKey)
        #expect(arming.handle(.terminalFocus(false)) == [.disarm(paneA, .terminalFocus(false))])
    }

    /// The keyboard frame went down before the first press: that disarms, and the press that comes
    /// while disarmed arms again before it is sent.
    @Test func aPressWhileDisarmedArmsAgain() {
        var arming = live(focusedOn: paneA)
        _ = arming.handle(.terminalFocus(true))
        _ = arming.handle(.softKeyboard(up: true))
        #expect(arming.handle(.softKeyboard(up: false)) == [.disarm(paneA, .softKeyboard(up: false))])
        #expect(arming.handle(.hardwareKeyPressed) == [.arm(paneA, .hardwareKey)])
        #expect(arming.handle(.softKeyboard(up: true)).isEmpty)
        #expect(arming.handle(.softKeyboard(up: false)).isEmpty)
        #expect(arming.armedPane == paneA)
    }

    @Test func aPaneChangeNeedsAFreshHardwarePress() {
        var arming = live(focusedOn: paneA)
        _ = arming.handle(.terminalFocus(true))
        _ = arming.handle(.hardwareKeyPressed)
        #expect(arming.handle(.focusedPane(paneB)) == [.disarm(paneA, .focusedPane(paneB))])
        #expect(arming.handle(.hardwareKeyPressed) == [.arm(paneB, .hardwareKey)])
        #expect(arming.handle(.sceneForeground(false)) == [.disarm(paneB, .sceneForeground(false))])
        #expect(arming.handle(.sceneForeground(true)).isEmpty)
        #expect(arming.handle(.hardwareKeyPressed) == [.arm(paneB, .hardwareKey)])
        #expect(arming.handle(.sessionLive(false)) == [.disarm(paneB, .sessionLive(false))])
        #expect(arming.handle(.sessionLive(true)).isEmpty)
    }
}

@MainActor
@Suite struct InputSettingsTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "iwez.input.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test func defaultsWhenNothingIsStored() {
        withDefaults { defaults in
            let settings = InputSettings(defaults: defaults)
            #expect(settings.keyRow == .default)
            #expect(settings.keyRow.keys.map(\.label) == ["1", "2", "3", "⏎", "esc", "⇧tab", "✎"])
            #expect(settings.keyRow.visibility == .everyPane)
            #expect(settings.keyMappings.isEmpty)
            #expect(settings.accessoryBar == .default)
            #expect(settings.savedCommands.isEmpty)
        }
    }

    @Test func persistsAcrossInstances() {
        withDefaults { defaults in
            let settings = InputSettings(defaults: defaults)
            let mapping = KeyMapping(
                chord: KeyChord(key: .enter, modifiers: [.shift]),
                bytes: ByteNotation.parse("\\x1b\\r")!,
                label: "⇧⏎"
            )
            settings.keyRow = KeyRowConfiguration(keys: [.escape, .controlC], visibility: .whileTyping)
            settings.keyMappings = [mapping]

            let reloaded = InputSettings(defaults: defaults)
            #expect(reloaded.keyRow == KeyRowConfiguration(keys: [.escape, .controlC], visibility: .whileTyping))
            #expect(reloaded.keyMappings == [mapping])
            #expect(defaults.data(forKey: "iwez.input.keyRow") != nil)

            reloaded.resetKeyRow()
            #expect(InputSettings(defaults: defaults).keyRow == .default)
            #expect(InputSettings(defaults: defaults).keyMappings == [mapping])
        }
    }

    @Test func accessoryBarAndSavedCommandsPersistAndRestore() {
        withDefaults { defaults in
            let settings = InputSettings(defaults: defaults)
            var bar = AccessoryBarConfiguration.default
            bar.move(.controlC, to: .fixed)
            bar.setAlternate(.enter, for: .escape)
            bar.remove(.dPad)
            let command = SavedCommand(name: "Switch branch", template: "git switch -c {branch}")
            settings.accessoryBar = bar
            settings.savedCommands = [command]

            let reloaded = InputSettings(defaults: defaults)
            #expect(reloaded.accessoryBar == bar)
            #expect(reloaded.savedCommands == [command])

            reloaded.resetAccessoryBar()
            #expect(reloaded.accessoryBar == .default)
            #expect(InputSettings(defaults: defaults).accessoryBar == .default)
            #expect(InputSettings(defaults: defaults).savedCommands == [command])
        }
    }

    @Test func unreadableValuesFallBackToDefaults() {
        withDefaults { defaults in
            defaults.set(Data("not json".utf8), forKey: InputSettings.keyRowKey)
            defaults.set(Data(#"[{"unknown":1}]"#.utf8), forKey: InputSettings.keyMappingsKey)
            defaults.set(Data(#"{"fixed":[{"key":"noSuchKey"}],"scrollable":[]}"#.utf8), forKey: InputSettings.accessoryBarKey)
            defaults.set(Data("[1,2]".utf8), forKey: InputSettings.savedCommandsKey)
            let settings = InputSettings(defaults: defaults)
            #expect(settings.keyRow == .default)
            #expect(settings.keyMappings.isEmpty)
            #expect(settings.accessoryBar == .default)
            #expect(settings.savedCommands.isEmpty)
        }
    }

    private struct RunCutShort: Error {}

    /// An exercise run's seed (a saved command, a customized bar) holds for the run only: it is
    /// never saved, not even while the run is going (a run killed there leaves nothing behind), and
    /// every setting reads as the user had it once the run ends, also when it ends by throwing.
    @Test func aRunScopedChangeNeverReachesTheSavedSettings() async throws {
        let suite = "iwez.input.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = InputSettings(defaults: defaults)
        let users = SavedCommand(name: "Switch branch", template: "git switch -c {branch}")
        settings.savedCommands = [users]
        let seed = SavedCommand(name: "m2 exercise", template: "m2-saved {name} end")
        var bar = AccessoryBarConfiguration.default
        bar.move(.controlC, to: .fixed)

        await #expect(throws: RunCutShort.self) {
            try await settings.withRunScopedChanges {
                settings.savedCommands = [seed]
                settings.accessoryBar = bar
                settings.keyRow = KeyRowConfiguration(keys: [.escape], visibility: .whileTyping)
                #expect(settings.savedCommands == [seed], "the seed takes effect in the process")
                let stored = InputSettings(defaults: defaults)
                #expect(stored.savedCommands == [users], "nothing is saved mid-run")
                #expect(stored.accessoryBar == .default)
                #expect(stored.keyRow == .default)
                throw RunCutShort()
            }
        }
        for reading in [settings, InputSettings(defaults: defaults)] {
            #expect(reading.savedCommands == [users])
            #expect(reading.accessoryBar == .default)
            #expect(reading.keyRow == .default)
        }

        settings.accessoryBar = bar
        #expect(InputSettings(defaults: defaults).accessoryBar == bar, "outside a run a change is saved")
    }
}
