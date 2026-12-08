import IWezModel

/// What a touch on one pane's content does to the terminal screen's focus (DESIGN §7.7, §10.5).
///
/// With real splits every split takes touches, but input, the key row, Cmd+C / Edit › Copy and
/// the other commands act on the focused split (`TerminalSession.current`). A tap or the start of a
/// selection in another split focuses that split first, so the commands act on the split the user
/// touched: Cmd+C copies the selection just made there. Focus is local only (`session.go(to:)`),
/// never `SetFocusedPane` (§7.10).
enum TerminalSplitFocus {
    enum Interaction: Sendable, Equatable {
        /// A single tap on the content.
        case tap
        /// A long-press, a selection handle drag or a tap on the selection: a selection, or the edit
        /// menu with Select Visible, is in use in the pane.
        case selection
    }

    enum Response: Sendable, Equatable {
        /// Show `pane` as the screen's focused pane, locally.
        case focus(PaneRef)
        /// Raise the soft keyboard for the focused pane (§6.6).
        case raiseKeyboard
        case none
    }

    /// The response to `interaction` in `pane` while `current` is focused; `isInputLive` is whether
    /// the focused pane takes input. A selection never raises the keyboard.
    static func response(to interaction: Interaction, in pane: PaneRef, current: PaneRef, isInputLive: Bool) -> Response {
        if pane != current { return .focus(pane) }
        switch interaction {
        case .tap:
            return isInputLive ? .raiseKeyboard : .none
        case .selection:
            return .none
        }
    }
}
