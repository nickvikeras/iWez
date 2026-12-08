import IWezInput
import IWezModel
import Observation

/// A terminal screen on display, as an exercise drives it: the same calls the screen's views make
/// when the user taps, types, pastes or copies (§6.6, §7.3).
@MainActor
protocol ExerciseScreen: AnyObject {
    /// The screen's identity while it is on display.
    var id: ObjectIdentifier { get }
    /// The pane the screen shows.
    var pane: PaneRef { get }
    var input: TerminalInputController { get }
    /// The pane's rows have arrived (live or restored).
    var hasFrame: Bool { get }

    /// A tap on the content: the key-input view becomes first responder.
    func focusTerminal()
    /// The key-input view resigns first responder (the ⌨︎ button, the screen going away).
    func unfocusTerminal()
    /// The soft keyboard's `insertText`.
    func insertText(_ text: String)
    /// The soft keyboard's `deleteBackward`.
    func deleteBackward()
    /// A hardware key press as the key-input view handles it; false when the press sends nothing.
    func press(_ key: HardwareKeyPress) -> Bool
    /// What the key-input view does before it sends a hardware key press (§6.6: the first press
    /// arms input).
    func hardwareKeyWillSend()
    /// Paste (Cmd+V, the Edit menu) of `text` from the pasteboard.
    func paste(_ text: String)
    func setCopySheetShown(_ shown: Bool)
    /// The copy sheet's model: its "Copy visible" and "Copy last N lines" buttons call it.
    var copySheet: CopySheetModel { get }
    /// The cells the pane gets at 1:1 once the resize zooms it alone into the screen's content
    /// area, as the pane menu's Resize to phone reads them (§10.6); nil before layout.
    var phoneFitSize: TerminalSize? { get }
    /// Shows `pane` on this screen, as a page, a tab strip tap or a palette jump does
    /// (`TerminalSession.go(to:)`); the screen reports the pane it left to
    /// `ActionController.leftPane(_:now:)` (§10.6).
    func go(to pane: PaneRef)
}

/// The terminal screens on display, reported by each screen as it appears and disappears. Only an
/// exercise installs one (`IWezRootView`: the scene that runs the exercise, and every workspace
/// window opened while it runs, `ExerciseRunner.runningScreens`), so screens report nothing
/// otherwise.
@MainActor
@Observable
final class ExerciseScreens {
    @ObservationIgnored private var shown: [ObjectIdentifier: any ExerciseScreen] = [:]

    func appeared(_ screen: any ExerciseScreen) {
        shown[screen.id] = screen
    }

    func disappeared(_ id: ObjectIdentifier) {
        shown[id] = nil
    }

    /// A screen on display showing `pane`.
    func screen(showing pane: PaneRef) -> (any ExerciseScreen)? {
        shown.values.first { $0.pane == pane }
    }

    /// Every screen on display, in no particular order (one per window showing a terminal).
    var all: [any ExerciseScreen] {
        Array(shown.values)
    }
}
