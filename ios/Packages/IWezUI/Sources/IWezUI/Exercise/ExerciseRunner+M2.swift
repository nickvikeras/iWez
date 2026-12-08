#if canImport(UIKit)
import IWezInput
import IWezModel
import IWezRender
import UIKit

/// The M2 exercise's steps (`M2ExerciseStep`, DESIGN §10.5), each through the objects the user's
/// touches, menus and keys reach: the pane view's long-press handler and edit-menu actions, the pane
/// menu's Reader entry, the saved-commands sheet's row, form and Send, the docked accessory bar's
/// own key and D-pad tracking, the key-input view's marked text, and the Cmd+Opt+←/→ commands; the
/// wave-2 steps are in `ExerciseRunner+M2Gestures.swift` and `ExerciseRunner+M2Workspace.swift`.
/// Pause states: `render`, `selection-menu`, `copy-sheet`, `reader`, `saved-commands`,
/// `accessory-docked`, `split-tab` and `overview`, and where those steps run, `splits` and
/// `second-window`.
extension ExerciseRunner {
    /// What the input side looks like; a selection must leave it as it was (§10.5).
    private struct InputState: Equatable, CustomStringConvertible {
        var armed: PaneRef?
        var firstResponder: Bool
        var softKeyboard: Bool
        var docked: Bool

        @MainActor
        init(_ screen: TerminalExerciseScreen) {
            armed = screen.input.armedPane
            firstResponder = screen.keyboard.keyInput.isFirstResponder
            softKeyboard = screen.input.isSoftKeyboardUp
            docked = screen.input.isAccessoryBarDocked
        }

        var description: String {
            func yesNo(_ value: Bool) -> String { value ? "yes" : "no" }
            return "armed=\(armed.map { String($0.pane) } ?? "no") first_responder=\(yesNo(firstResponder))"
                + " soft_keyboard=\(yesNo(softKeyboard)) docked=\(yesNo(docked))"
        }
    }

    /// Put on the pasteboard before the copying steps, so a copy that writes nothing shows, and
    /// after image paste, so no image is left there.
    static let pasteboardSentinel = "m2-exercise-pasteboard-sentinel"

    /// Runs the M2 steps; returns what the expected PDU list needs from them: how many arrows the
    /// held D-pad drag sent (0 when that step did not get to count them) and what the multi-window
    /// step's windows pasted.
    func runM2(on launchScreen: any ExerciseScreen, pane: PaneRef) async throws -> M2ExerciseMeasurements {
        guard let screen = launchScreen as? TerminalExerciseScreen else { throw Stop.failed(reason: "no-terminal-screen") }
        guard let textPane = exercisePanes[M2ExercisePlan.textRole] else { throw Stop.refused(reason: "no-text-pane") }
        let text = PaneRef(host: pane.host, pane: textPane)
        let measured = M2ExerciseMeasurements()
        // What the steps change in Settings (the saved command they pick, the accessory bar they
        // customize, the gesture switches) holds for this run only: nothing is saved, and every
        // setting gets back the user's value however the run ends.
        try await inputSettings.withRunScopedChanges {
            if let settings {
                try await settings.withRunScopedGestureSwitches {
                    try await runM2Steps(screen: screen, launch: pane, text: text, measured: measured)
                }
            } else {
                try await runM2Steps(screen: screen, launch: pane, text: text, measured: measured)
            }
        }
        return measured
    }

    /// Every M2 step in order, each from the launch pane on screen.
    private func runM2Steps(
        screen: TerminalExerciseScreen, launch pane: PaneRef, text: PaneRef, measured: M2ExerciseMeasurements
    ) async throws {
        for step in M2ExerciseStep.allCases {
            try await runStep(step.rawValue) {
                // Every step starts from the launch pane on screen, whatever the previous one left
                // (the tab strip's local navigation, bounded); the step's own first `show` reports a
                // pane that did not come.
                _ = try await show(pane, on: screen)
                return try await perform(step, screen: screen, launch: pane, text: text, measured: measured)
            }
        }
        _ = try await show(pane, on: screen)
    }

    /// One M2 step. `launch` is the key-echo pane the run opened, `text` the fixture text pane;
    /// the D-pad and multi-window steps record what they sent in `measured`.
    private func perform(
        _ step: M2ExerciseStep, screen: TerminalExerciseScreen, launch: PaneRef, text: PaneRef,
        measured: M2ExerciseMeasurements
    ) async throws -> StepResult {
        switch step {
        case .renderMetal:
            return try await renderMetal(screen: screen, pane: launch)
        case .selectWord:
            return try await selectWord(screen: screen, pane: text)
        case .selectVisible:
            return try await selectVisible(screen: screen, pane: text)
        case .copySheetFromMenu:
            return try await copySheetFromMenu(screen: screen, pane: text)
        case .readerOpen:
            return try await readerOpen(screen: screen, pane: text)
        case .savedCommand:
            return try await savedCommand(screen: screen, pane: launch)
        case .accessorySwipeUp:
            return try await accessorySwipeUp(screen: screen, pane: launch)
        case .accessoryDPad:
            return try await accessoryDPad(screen: screen, pane: launch, measured: measured)
        case .dictationMarkedText:
            return try await dictationMarkedText(screen: screen, pane: launch)
        case .paneCycle:
            return try await paneCycle(screen: screen, pane: launch)
        case .wheel:
            return try await wheel(screen: screen, launch: launch)
        case .imagePaste:
            return try await imagePaste(screen: screen, pane: launch)
        case .overview:
            return try await overview(screen: screen, pane: launch)
        case .splits:
            return try await splits(screen: screen, launch: launch)
        case .multiWindowLock:
            return try await multiWindowLock(screen: screen, pane: launch, measured: measured)
        case .tabSwipe:
            return try await tabSwipe(screen: screen, launch: launch)
        case .pinchOverview:
            return try await pinchOverview(screen: screen, pane: launch)
        case .focusGuards:
            return try await focusGuards(screen: screen, pane: launch)
        }
    }

    // MARK: Renderer

    /// The pane view draws with the Metal glyph-atlas renderer (§6.5): its type, font size and
    /// grid, and that a change is drawn: Cmd+= then Cmd+0 (a local zoom, §7.6) each redraw the
    /// pane, `drawn()` returns once those frames completed on the GPU, and the renderer's count of
    /// completed frames grows by at least those two.
    private func renderMetal(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard let view = try await show(pane, on: screen) else { return Self.notShown(pane) }
        let renderer = view.renderer
        let type = String(describing: Swift.type(of: renderer))
        let layer = String(describing: Swift.type(of: renderer.layer))
        let isMetal = renderer.layer is CAMetalLayer
        let fontSize = String(format: "%.3f", Double(renderer.fontSize))
        let cols = renderer.store.cols
        let rows = renderer.store.rows
        let settled = try await drawn(view)
        let framesBefore = renderer.framesDrawn
        let started = ContinuousClock.now
        screen.commands.increaseFontSize()
        let zoomed = abs(renderer.fontSize - CGFloat(Double(fontSize) ?? 0)) > 0.001
        let drawnZoomed = try await drawn(view)
        screen.commands.resetFontSize()
        let drawnReset = try await drawn(view)
        let waited = Self.milliseconds(ContinuousClock.now - started)
        let frames = renderer.framesDrawn - framesBefore
        let restored = String(format: "%.3f", Double(renderer.fontSize)) == fontSize
        try await pause("render")
        let drawn = settled && drawnZoomed && drawnReset
        return StepResult(
            ok: isMetal && drawn && zoomed && restored && cols > 0 && rows > 0 && frames >= 2,
            details: "pane=\(pane.pane) renderer=\(type) layer=\(layer) font_pt=\(fontSize) cols=\(cols) rows=\(rows)"
                + " redraws=\(zoomed ? 2 : 0) frames=\(frames) drawn=\(Self.yesNo(drawn)) restored=\(Self.yesNo(restored))"
                + " waited_ms=\(waited)")
    }

    /// Waits up to the state timeout for `view`'s renderer to finish every frame it was given.
    func drawn(_ view: TerminalPaneUIView) async throws -> Bool {
        let done = ExerciseFlag()
        Task { @MainActor [view] in
            await view.renderer.drawn()
            done.isSet = true
        }
        return try await waitUntil(timing.stateTimeout) { done.isSet }
    }

    // MARK: Selection

    /// With the terminal focused and input armed (a content tap, §6.6), a long-press on the
    /// fixture's word selects exactly it and the edit menu's Copy puts it on the pasteboard;
    /// neither changes the keyboard, first responder or arming (§10.5). The keyboard then goes down.
    private func selectWord(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard let view = try await show(pane, on: screen) else { return Self.notShown(pane) }
        let word = M2ExercisePlan.selectWord
        var point: CGPoint?
        _ = try await waitUntil(timing.stateTimeout) {
            point = Self.point(of: word, in: view)
            return point != nil
        }
        guard point != nil else { return StepResult(ok: false, details: "pane=\(pane.pane) reason=word-not-on-screen") }
        // A tap on the content: the keyboard rises and input arms for the text pane.
        screen.focusTerminal()
        let armed = try await waitUntil(timing.stateTimeout) {
            screen.input.armedPane == pane && screen.input.isSoftKeyboardUp && screen.keyboard.keyInput.isFirstResponder
        }
        guard armed else { return StepResult(ok: false, details: "pane=\(pane.pane) reason=not-armed \(InputState(screen))") }
        // The keyboard may move the rows; find the word again.
        guard let point = Self.point(of: word, in: view) else {
            return StepResult(ok: false, details: "pane=\(pane.pane) reason=word-not-on-screen-with-keyboard")
        }
        let before = InputState(screen)
        UIPasteboard.general.string = Self.pasteboardSentinel
        // The long-press recognizer's path: it begins on the word and lifts there.
        view.longPress(.began, at: point)
        view.longPress(.ended, at: point)
        let selected = view.selectionView.selectedText
        try await pause("selection-menu")
        // The edit menu's Copy.
        let copied = view.selectionView.copySelection()
        let pasteboard = UIPasteboard.general.string
        let after = InputState(screen)
        // The keyboard goes down again (the ⌨︎ button); input disarms.
        view.selectionView.clearSelection()
        screen.unfocusTerminal()
        let disarmed = try await waitUntil(timing.stateTimeout) { screen.input.armedPane == nil }
        return StepResult(
            ok: selected == word && copied && pasteboard == word && before == after && disarmed,
            details: "pane=\(pane.pane) selected=\(Self.yesNo(selected == word)) chars=\(selected?.count ?? 0)"
                + " copied=\(Self.yesNo(copied)) pasteboard=\(Self.yesNo(pasteboard == word))"
                + " input_unchanged=\(Self.yesNo(before == after)) \(after) disarmed=\(Self.yesNo(disarmed))")
    }

    /// The edit menu's Select Visible selects the rows on screen (the long line whole, §10.5), and
    /// its Copy puts that text on the pasteboard.
    private func selectVisible(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard let view = try await show(pane, on: screen) else { return Self.notShown(pane) }
        UIPasteboard.general.string = Self.pasteboardSentinel
        view.selectionView.selectVisible()
        let selected = view.selectionView.selectedText ?? ""
        let copied = view.selectionView.copySelection()
        let pasteboard = UIPasteboard.general.string
        view.selectionView.clearSelection()
        let hasWord = selected.contains(M2ExercisePlan.selectWord)
        let hasLongLine = selected.contains(M2ExercisePlan.longLine)
        return StepResult(
            ok: hasWord && hasLongLine && copied && pasteboard == selected,
            details: "pane=\(pane.pane) lines=\(selected.split(separator: "\n", omittingEmptySubsequences: false).count)"
                + " word=\(Self.yesNo(hasWord)) long_line=\(Self.yesNo(hasLongLine)) copied=\(Self.yesNo(copied))"
                + " pasteboard=\(Self.yesNo(pasteboard == selected))")
    }

    /// The edit menu's "Copy visible / last N lines…" opens the M1 copy sheet, whose Copy visible
    /// still copies the rows on screen (§7.3).
    private func copySheetFromMenu(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard let view = try await show(pane, on: screen) else { return Self.notShown(pane) }
        UIPasteboard.general.string = Self.pasteboardSentinel
        view.selectionView.onOpenCopySheet()
        let shown = try await waitUntil(timing.stateTimeout) { screen.copySheetIsShown }
        try await pause("copy-sheet")
        let sheet = screen.copySheet
        sheet.copyVisible()
        let visible = Self.copiedLines(sheet.phase)
        let pasteboard = UIPasteboard.general.string ?? ""
        screen.setCopySheetShown(false)
        try await settle()
        let hasWord = pasteboard.contains(M2ExercisePlan.selectWord)
        return StepResult(
            ok: shown && visible > 0 && hasWord,
            details: "pane=\(pane.pane) sheet=\(Self.yesNo(shown)) visible=\(visible) word=\(Self.yesNo(hasWord))")
    }

    // MARK: Reader

    /// The pane menu's Reader shows the fixture's wrapped long line as one logical line and its wide
    /// characters once (§10.5 "Reading"), then closes.
    private func readerOpen(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard try await show(pane, on: screen) != nil else { return Self.notShown(pane) }
        let long = M2ExercisePlan.longLine
        let wide = M2ExercisePlan.wideLine
        // The pane menu's Reader button.
        screen.reader.open()
        let opened = try await waitUntil(timing.stateTimeout) { screen.reader.model != nil }
        var lines: [String] = []
        _ = try await waitUntil(timing.stateTimeout) {
            lines = screen.reader.model?.lines.map { String($0.text.characters) } ?? []
            return lines.contains(long) && lines.contains(wide)
        }
        try await pause("reader")
        let longLines = lines.filter { $0 == long }.count
        let wideLines = lines.filter { $0 == wide }.count
        // A piece of the long line on a line of its own means a wrap point was not joined.
        let fragments = lines.filter { !$0.isEmpty && $0 != long && (long.contains($0) || $0.hasPrefix("m2-long:")) }.count
        // The sheet's Done.
        screen.reader.model = nil
        try await settle()
        return StepResult(
            ok: opened && longLines == 1 && wideLines == 1 && fragments == 0,
            details: "pane=\(pane.pane) opened=\(Self.yesNo(opened)) lines=\(lines.count) long_line=\(longLines)"
                + " wide_line=\(wideLines) fragments=\(fragments)")
    }

    // MARK: Input

    /// The saved command (§7.11) seeded for this run only (the run scopes Settings changes, so the
    /// user's commands come back and nothing is saved), then from the saved-commands sheet: its row
    /// picked from the list the sheet shows, its `{name}` placeholder answered in the form the sheet
    /// asks with, and the sheet's Send, which sends a paste then Enter under a one-shot grant.
    /// `rows=` is how many commands the sheet listed, `prompted=` the placeholders its form asked for.
    private func savedCommand(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard try await show(pane, on: screen) != nil else { return Self.notShown(pane) }
        let text = M2ExercisePlan.savedCommandText
        inputSettings.savedCommands = [M2ExercisePlan.savedCommand]
        // Cmd+Shift+S (the pane menu's Saved commands).
        screen.commands.openSavedCommands()
        let shown = try await waitUntil(timing.stateTimeout) { screen.input.savedCommandSheet?.pane == pane }
        let sheet = screen.input.savedCommandSheet
        let rows = inputSettings.savedCommands
        // The sheet's row, its form's field, then its Send.
        if let row = rows.first(where: { $0.id == M2ExercisePlan.savedCommand.id }) { sheet?.pick(row) }
        let prompted = sheet?.picked.map { SavedCommandTemplate($0.template).placeholders } ?? []
        for name in prompted { sheet?.values[name] = M2ExercisePlan.savedCommandValues[name] }
        try await pause("saved-commands")
        try ensureAllowed()
        let rendered = sheet?.text == text
        let sent = sheet?.send() ?? false
        if !sent { screen.input.closeSavedCommands() }
        try await settle()
        return StepResult(
            ok: shown && rows.count == 1 && prompted == ["name"] && rendered && sent,
            details: "pane=\(pane.pane) rows=\(rows.count) prompted=\(prompted.isEmpty ? "-" : prompted.joined(separator: ","))"
                + " sheet=\(Self.yesNo(shown)) rendered=\(Self.yesNo(rendered)) sent=\(Self.yesNo(sent))")
    }

    /// Accessory bar customization (§7.5 M2), then its swipe-up: the bar is customized as the
    /// Settings section does it (``M2ExercisePlan/customizedAccessoryBar(_:)``: `^C` moved to the
    /// fixed keys, `-`'s alternate changed to `~`), for this run only. The ⌨︎ button with the
    /// keyboard hidden docks the bar and arms input (§6.6); the docked bar must show the change
    /// (`^C` outside the scrolling group) and an upward swipe on `-` sends the customized alternate.
    /// The user's bar comes back before the next step.
    private func accessorySwipeUp(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard try await show(pane, on: screen) != nil else { return Self.notShown(pane) }
        let before = inputSettings.accessoryBar
        let customized = M2ExercisePlan.customizedAccessoryBar(before)
        inputSettings.accessoryBar = customized
        defer { inputSettings.accessoryBar = before }
        let docked = try await dockBar(screen, pane: pane)
        let applied = try await waitUntil(timing.stateTimeout) { screen.keyboard.dockedBar.configuration == customized }
        let movedShown = screen.dockedBarKey(M2ExercisePlan.movedAccessoryKey).map { !Self.isInScrollView($0) } ?? false
        try await pause("accessory-docked")
        let key = M2ExercisePlan.swipeKey
        let alternate = (customized.fixed + customized.scrollable).first { $0.key == key }?.alternate
        guard let alternate, let control = screen.dockedBarKey(key) else {
            return StepResult(ok: false, details: "pane=\(pane.pane) key=\(key.rawValue) docked=\(Self.yesNo(docked)) reason=key-not-on-bar")
        }
        try ensureAllowed()
        let finger = ExerciseFinger(on: control)
        finger.move(by: CGPoint(x: 0, y: -2 * AccessoryKeySwipe.minimumRise))
        finger.lift()
        try await settle()
        let armed = screen.input.armedPane == pane
        return StepResult(
            ok: docked && applied && movedShown && armed,
            details: "pane=\(pane.pane) customized=\(Self.yesNo(applied)) moved=\(M2ExercisePlan.movedAccessoryKey.rawValue)"
                + " moved_shown=\(Self.yesNo(movedShown)) key=\(key.rawValue) alternate=\(alternate.rawValue)"
                + " docked=\(Self.yesNo(docked)) armed=\(Self.yesNo(armed))")
    }

    /// Whether `view` sits in a scroll view (the docked bar's scrolling group).
    private static func isInScrollView(_ view: UIView) -> Bool {
        var ancestor = view.superview
        while let current = ancestor {
            if current is UIScrollView { return true }
            ancestor = current.superview
        }
        return false
    }

    /// The D-pad key on the docked bar (§7.5): a swipe sends one arrow, a drag held past the repeat
    /// delay sends its first arrow and repeats, a tap sends nothing. The repeats run on real time,
    /// so the step counts what reached the key-echo pane (its own feed, a §4.3 read) and puts the
    /// drag's count in `measured` for the expected list. Then the bar goes away and input disarms.
    private func accessoryDPad(
        screen: TerminalExerciseScreen, pane: PaneRef, measured: M2ExerciseMeasurements
    ) async throws -> StepResult {
        guard try await show(pane, on: screen) != nil else { return Self.notShown(pane) }
        let docked = try await dockBar(screen, pane: pane)
        guard let pad = screen.dockedBarKey(.dPad) else {
            return StepResult(ok: false, details: "pane=\(pane.pane) docked=\(Self.yesNo(docked)) reason=dpad-not-on-bar")
        }
        let distance = DPadTracker.activationDistance + 8
        let start = try await echoedArrows(screen)
        try ensureAllowed()
        let swipe = ExerciseFinger(on: pad)
        swipe.move(by: Self.offset(M2ExercisePlan.dPadSwipe, distance))
        swipe.lift()
        let afterSwipe = try await echoedArrows(screen)
        try ensureAllowed()
        let drag = ExerciseFinger(on: pad)
        drag.move(by: Self.offset(M2ExercisePlan.dPadDrag, distance))
        try await Task.sleep(for: M2ExercisePlan.dPadDragHold)
        drag.lift()
        let afterDrag = try await echoedArrows(screen)
        let tap = ExerciseFinger(on: pad)
        tap.lift()
        let afterTap = try await echoedArrows(screen)
        let swiped = afterSwipe - start
        let dragged = afterDrag - afterSwipe
        let tapped = afterTap - afterDrag
        measured.dragArrows = dragged
        let armed = screen.input.armedPane == pane
        screen.input.setAccessoryBarRequested(false)
        let disarmed = try await waitUntil(timing.stateTimeout) { screen.input.armedPane == nil }
        return StepResult(
            ok: docked && armed && disarmed && swiped == 1 && dragged >= M2ExercisePlan.dPadDragMinimumArrows && tapped == 0,
            details: "pane=\(pane.pane) swipe=\(M2ExercisePlan.dPadSwipe) swipe_arrows=\(swiped) drag=\(M2ExercisePlan.dPadDrag)"
                + " hold_ms=\(Self.milliseconds(M2ExercisePlan.dPadDragHold)) drag_arrows=\(dragged) tap_arrows=\(tapped)"
                + " docked=\(Self.yesNo(docked)) disarmed=\(Self.yesNo(disarmed))")
    }

    /// The arrows the key-echo pane on screen shows so far, once its rows stop changing: what
    /// reached the pane, not what was sent.
    private func echoedArrows(_ screen: TerminalExerciseScreen) async throws -> Int {
        try await settled { M2ExercisePlan.keyEchoArrows(in: Self.visibleLines(screen.session.currentFeed)) }
    }

    /// `read()` once it stopped changing for 600 ms (at most the state timeout): what a byte-echo
    /// pane shows once the bytes sent so far have reached it.
    func settled<Value: Equatable>(_ read: () -> Value) async throws -> Value {
        let deadline = ContinuousClock.now + timing.stateTimeout
        var last = read()
        var stableSince = ContinuousClock.now
        while ContinuousClock.now < deadline, ContinuousClock.now - stableSince < .milliseconds(600) {
            try await Task.sleep(for: .milliseconds(50))
            let now = read()
            if now != last { last = now; stableSince = ContinuousClock.now }
        }
        return last
    }

    /// The rows of `feed`'s live viewport, one line each (§4.3 reads only).
    static func visibleLines(_ feed: TerminalPaneFeed) -> [String] {
        let store = feed.store
        return CopyText.visibleText(store: store, top: store.top, rowCount: store.rows).lines
    }

    /// Dictation's interim results are marked text, which stays local; committing it sends the
    /// phrase once, as a paste (§6.6). "Dictation at the cursor" (§10.5): the rects the key-input
    /// view reports through `UITextInput` for the marked text and the caret (where the system puts
    /// its dictation and candidate UI) are the terminal cursor's cell, one cell of the pane view's
    /// font, inside the pane on screen (``ExerciseCaretPlacement``: `caret_at_cursor=`, with
    /// `caret_dx=`/`caret_dy=` in points and the cursor's `caret_one_cell=` and `caret_in_pane=`).
    /// DESIGN asks for no drawing of interim text, so the step has no pause of its own.
    private func dictationMarkedText(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard let view = try await show(pane, on: screen) else { return Self.notShown(pane) }
        let input = screen.input
        screen.focusTerminal()
        let armed = try await waitUntil(timing.stateTimeout) { input.armedPane == pane }
        guard armed else { return StepResult(ok: false, details: "pane=\(pane.pane) reason=not-armed") }
        let keyInput = screen.keyboard.keyInput
        try ensureAllowed()
        for interim in [M2ExercisePlan.dictationInterim, M2ExercisePlan.dictationPhrase] {
            keyInput.setMarkedText(interim, selectedRange: NSRange(location: (interim as NSString).length, length: 0))
        }
        let markedRange = keyInput.markedTextRange
        let marked = markedRange != nil
        let placement = ExerciseCaretPlacement(
            marked: markedRange.map { keyInput.firstRect(for: $0) },
            caret: keyInput.selectedTextRange.map { keyInput.caretRect(for: $0.end) },
            cursor: view.cursorRect(in: keyInput), pane: view.convert(view.bounds, to: keyInput),
            cell: view.renderer.metrics)
        try ensureAllowed()
        keyInput.unmarkText()
        let committed = keyInput.markedTextRange == nil
        try await settle()
        screen.unfocusTerminal()
        let disarmed = try await waitUntil(timing.stateTimeout) { input.armedPane == nil }
        return StepResult(
            ok: marked && placement.atCursor && committed && disarmed,
            details: "pane=\(pane.pane) marked=\(Self.yesNo(marked)) \(placement.details)"
                + " committed=\(Self.yesNo(committed)) disarmed=\(Self.yesNo(disarmed))")
    }

    // MARK: Paging

    /// Cmd+Opt+← until the pane stops changing (the workspace's first pane), then Cmd+Opt+→ until
    /// it stops (the last), then ← back to the first: `visited=` and `back=` are the panes shown, in
    /// order. §7.3 pages through the tab-major sequence, and the pager does not wrap
    /// (`PaneSequence.step`, Navigation.swift): at either end another press stays on that pane.
    /// `scripts/m2-exercise-check.sh` compares `visited=` with the tab-major order it builds from
    /// the mux's own pane list, not from this app's model.
    private func paneCycle(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard try await show(pane, on: screen) != nil else { return Self.notShown(pane) }
        let shortcuts = IWezCommand.nextPane.key == .rightArrow && IWezCommand.previousPane.key == .leftArrow
            && IWezCommand.nextPane.modifiers == [.command, .option] && IWezCommand.previousPane.modifiers == [.command, .option]
        // At most this many presses each way: more panes than any fixture workspace holds.
        let limit = 64
        var presses = 0
        while presses < limit, try await page(screen, .previous) { presses += 1 }
        var visited = [screen.pane]
        var splitTabShown = false
        while visited.count <= limit, try await page(screen, .next) {
            visited.append(screen.pane)
            if !splitTabShown, (stores.model.location(of: screen.pane)?.tab.panes.count ?? 0) >= 3 {
                splitTabShown = try await show(screen.pane, on: screen) != nil
                try await pause("split-tab")
            }
        }
        let last = screen.pane
        let movedPastEnd = try await page(screen, .next)
        let stayedAtEnd = !movedPastEnd && screen.pane == last
        var back = [screen.pane]
        while back.count <= limit, try await page(screen, .previous) { back.append(screen.pane) }
        let first = screen.pane
        let movedPastStart = try await page(screen, .previous)
        let stayedAtStart = !movedPastStart && screen.pane == first
        _ = try await show(pane, on: screen)
        let ids = { (panes: [PaneRef]) in panes.map { String($0.pane) }.joined(separator: ",") }
        let distinct = Set(visited).count == visited.count
        let ok = visited.count >= 2 && distinct && back == visited.reversed() && visited.contains(pane)
            && stayedAtEnd && stayedAtStart && shortcuts
        return StepResult(
            ok: ok,
            details: "pane=\(pane.pane) panes=\(visited.count) visited=\(ids(visited)) back=\(ids(back))"
                + " wrap=no end_next=\(stayedAtEnd ? "stay" : "moved") end_previous=\(stayedAtStart ? "stay" : "moved")"
                + " split_tab=\(Self.yesNo(splitTabShown)) shortcut=\(shortcuts ? "cmd+opt+arrows" : "other")")
    }

    /// Cmd+Opt+→ or ← through the screen's command target (what the menu bar's command calls);
    /// true when the pane changed (then waits for its view), false when it stayed for the settle time.
    private func page(_ screen: TerminalExerciseScreen, _ direction: PageDirection) async throws -> Bool {
        let before = screen.pane
        if direction == .next { screen.commands.nextPane() } else { screen.commands.previousPane() }
        let moved = try await waitUntil(timing.settle) { screen.pane != before }
        if moved { _ = try await waitUntil(timing.stateTimeout) { screen.paneView != nil } }
        return moved
    }

    // MARK: Helpers

    /// Shows `target` on the screen (the tab strip's and header dots' local navigation, §7.7) and
    /// waits for its pane view to draw its rows.
    func show(_ target: PaneRef, on screen: TerminalExerciseScreen) async throws -> TerminalPaneUIView? {
        if screen.pane != target { screen.session.go(to: target) }
        var view: TerminalPaneUIView?
        _ = try await waitUntil(timing.stateTimeout + timing.stateTimeout) {
            view = screen.pane == target && screen.hasFrame ? screen.paneView : nil
            return view != nil
        }
        return view
    }

    /// The ⌨︎ button with the soft keyboard down: the bar docks and input arms (§6.6).
    func dockBar(_ screen: TerminalExerciseScreen, pane: PaneRef) async throws -> Bool {
        screen.unfocusTerminal()
        screen.input.setAccessoryBarRequested(true)
        return try await waitUntil(timing.stateTimeout) {
            screen.input.isAccessoryBarDocked && screen.input.armedPane == pane && screen.dockedBarKey(.dPad) != nil
        }
    }

    /// The centre of the middle cell of `word`, where it stands alone between blanks on a row
    /// shown in `view`, in the view's coordinates.
    private static func point(of word: String, in view: TerminalPaneUIView) -> CGPoint? {
        let grid = view.selectionView.grid
        let geometry = view.selectionView.geometry
        let shown = geometry.shownRows
        let length = word.count
        for row in grid.rows where shown.contains(row) {
            let cells = grid.layout(of: row).cells
            guard cells.count >= length else { continue }
            for start in 0...(cells.count - length) {
                guard cells[start..<(start + length)].map({ String($0.text) }).joined() == word,
                      start == 0 || cells[start - 1].isBlank,
                      start + length == cells.count || cells[start + length].isBlank
                else { continue }
                let middle = cells[start + length / 2]
                let rect = geometry.rect(row: row, columns: middle.column..<middle.endColumn, in: grid.store)
                let point = CGPoint(x: rect.midX, y: rect.midY)
                return view.bounds.contains(point) ? point : nil
            }
        }
        return nil
    }

    /// A finger translation of `distance` points toward `direction` (y grows downward).
    private static func offset(_ direction: DPadDirection, _ distance: CGFloat) -> CGPoint {
        switch direction {
        case .up: CGPoint(x: 0, y: -distance)
        case .down: CGPoint(x: 0, y: distance)
        case .left: CGPoint(x: -distance, y: 0)
        case .right: CGPoint(x: distance, y: 0)
        }
    }

    static func notShown(_ pane: PaneRef) -> StepResult {
        StepResult(ok: false, details: "pane=\(pane.pane) reason=pane-not-shown")
    }

    /// The lines the copy sheet's last copy put on the pasteboard; 0 before it copied.
    private static func copiedLines(_ phase: CopySheetModel.Phase) -> Int {
        guard case let .copied(lines, _, _) = phase else { return 0 }
        return lines
    }
}

/// Set once from a task the exercise waits on.
@MainActor
private final class ExerciseFlag {
    var isSet = false
}

/// What the M2 steps measured for the run's expected PDU list: the arrows the held D-pad drag sent
/// and the texts the multi-window step's windows pasted, in order.
@MainActor
final class M2ExerciseMeasurements {
    var dragArrows = 0
    var windowPastes: [String] = []
}

/// A count one step keeps while it drives a gesture.
@MainActor
final class ExerciseCount {
    var value = 0
}
#endif
