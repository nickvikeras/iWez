/// When the terminal takes first responder by itself for a hardware keyboard (DESIGN §6.6: input
/// arms when "a hardware keyboard is attached and the terminal is focused", with the first key
/// press). It takes focus only while the user cannot be typing anywhere else: a presentation over
/// the screen (a sheet, an alert, the jump palette) or another text field that is first responder
/// (the iPad sidebar's host setup, say) keeps the keyboard, so keys meant for them never reach the
/// pane. The terminal's own presentations (the paste question, the composer, the copy sheet, the
/// Reader, the workspace overview, saved commands, the image paste) give it focus back as they
/// close. Under the app lock's cover (§6.3) it never takes focus, whatever asks; it asks again
/// when the cover lifts.
struct HardwareKeyboardAutoFocus: Equatable {
    /// What asks the terminal to take focus.
    enum Occasion: Equatable {
        /// The terminal's key-input view came into a window.
        case terminalAppeared
        /// The system reported a hardware keyboard.
        case keyboardAttached
        /// A presentation of the terminal screen's own closed. It may still be on screen while it
        /// animates away, so it does not count as a presentation over the screen.
        case ownPresentationClosed
        /// The app lock's cover over the screen went away (§6.3).
        case appLockLifted
    }

    var hardwareKeyboardAttached: Bool
    /// The key-input view is in a window, so it can become first responder.
    var terminalInWindow: Bool
    /// The key-input view is already first responder.
    var terminalFocused: Bool
    /// A view controller is presented over the window's root and is not already closing.
    var presentationShown: Bool
    /// A text input other than the terminal's key-input view is first responder in the window.
    var otherTextInputFocused: Bool
    /// The app lock covers the screen (§6.3): Cmd+C and Cmd+V would act on a locked app.
    var coveredByAppLock: Bool

    func takesFocus(on occasion: Occasion) -> Bool {
        guard !coveredByAppLock, hardwareKeyboardAttached, terminalInWindow, !terminalFocused, !otherTextInputFocused else {
            return false
        }
        return occasion == .ownPresentationClosed || !presentationShown
    }
}
