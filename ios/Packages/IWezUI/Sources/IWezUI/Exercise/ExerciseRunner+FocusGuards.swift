#if canImport(UIKit)
import IWezModel
import UIKit

/// The focus-guards step (`M2ExerciseStep.focusGuards`): where a hardware keyboard's keys must not
/// reach the terminal (DESIGN §6.6, §6.3), through the screen's own `TerminalKeyboard`.
/// - The composer and the jump palette each have their field focused when a hardware keyboard is
///   reported: the terminal leaves the focus there (`HardwareKeyboardAutoFocus`).
/// - The app lock's cover over the screen: the terminal gives up first responder, refuses to take
///   it back, and a Cmd+V paste, typed text and Cmd+C do nothing; once the cover lifts, the
///   terminal takes the keyboard back. Agent runs skip the real lock, so the step reports the lock
///   to the keyboard itself (`TerminalKeyboard.setAppLock(covered:locked:)`), bypassing the
///   `AppLockCover` → environment → `TerminalKeyInputHost` path; the key-input host reports only
///   changes of the environment's values, so a view update does not undo the stand-in.
/// The step sends no input PDU: the run's expected PDU list has nothing for it, so
/// `pdu-trace-check.sh --expect` fails on any paste or key it let through, and so does
/// `m2-exercise-check.sh`'s `keys/bytes` (the step runs on the key-echo launch pane).
extension ExerciseRunner {
    /// Put on the pasteboard before the covered paste: a paste that got through would send it.
    static let coveredPasteMarker = "m2-exercise-covered-paste"

    func focusGuards(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        let keyboard = screen.keyboard
        let keyInput = keyboard.keyInput
        let attachedBefore = keyInput.hardwareKeyboardAttached
        let presented = { keyInput.window?.rootViewController?.presentedViewController != nil }

        // The composer's field has the keyboard; a keyboard reported then leaves it there.
        screen.input.openComposer()
        let composerField = try await waitUntil(timing.stateTimeout) {
            screen.input.composerPane == pane && presented() && keyboard.otherTextInputFocused
        }
        keyboard.setHardwareKeyboardAttached(true)
        try await settle()
        let composerKept = keyboard.otherTextInputFocused && !keyInput.isFirstResponder && screen.input.armedPane == nil
        screen.input.composerPane = nil
        let composerClosed = try await waitUntil(timing.stateTimeout) { !presented() }

        // The same for the jump palette's search field.
        router.isPaletteShown = true
        let paletteField = try await waitUntil(timing.stateTimeout) { presented() && keyboard.otherTextInputFocused }
        keyboard.setHardwareKeyboardAttached(true)
        try await settle()
        let paletteKept = keyboard.otherTextInputFocused && !keyInput.isFirstResponder && screen.input.armedPane == nil
        router.isPaletteShown = false
        let paletteClosed = try await waitUntil(timing.stateTimeout) { !presented() }

        // The app lock covers the focused terminal.
        screen.focusTerminal()
        let focused = try await waitUntil(timing.stateTimeout) { keyInput.isFirstResponder }
        keyboard.setAppLock(covered: true, locked: true)
        let coverUnfocused = try await waitUntil(timing.stateTimeout) {
            !keyInput.isFirstResponder && screen.input.armedPane == nil
        }
        try ensureAllowed()
        screen.focusTerminal()
        keyboard.setHardwareKeyboardAttached(true)
        UIPasteboard.general.string = Self.coveredPasteMarker
        keyInput.paste(nil)
        keyInput.insertText("x")
        UIPasteboard.general.string = Self.pasteboardSentinel
        (keyInput.superview as? TerminalKeyInputHostView)?.copy(nil)
        try await settle()
        let coverRefused = !keyInput.isFirstResponder && screen.input.armedPane == nil
            && screen.input.pendingPaste == nil && screen.input.composerPane == nil
        let coverCopied = UIPasteboard.general.string != Self.pasteboardSentinel
        keyboard.setAppLock(covered: false, locked: false)
        let lifted = try await waitUntil(timing.stateTimeout) { keyInput.isFirstResponder }

        screen.unfocusTerminal()
        keyboard.setHardwareKeyboardAttached(attachedBefore)
        let disarmed = try await waitUntil(timing.stateTimeout) {
            screen.input.armedPane == nil && !keyInput.isFirstResponder
        }
        let composer = composerField && composerKept && composerClosed
        let palette = paletteField && paletteKept && paletteClosed
        return StepResult(
            ok: composer && palette && focused && coverUnfocused && coverRefused && !coverCopied && lifted && disarmed,
            details: "pane=\(pane.pane) composer_field=\(Self.yesNo(composerField)) composer_kept=\(Self.yesNo(composerKept))"
                + " palette_field=\(Self.yesNo(paletteField)) palette_kept=\(Self.yesNo(paletteKept))"
                + " closed=\(Self.yesNo(composerClosed && paletteClosed)) cover_unfocused=\(Self.yesNo(focused && coverUnfocused))"
                + " cover_refused=\(Self.yesNo(coverRefused)) cover_copied=\(Self.yesNo(coverCopied))"
                + " lifted=\(Self.yesNo(lifted)) disarmed=\(Self.yesNo(disarmed))"
        )
    }
}
#endif
