import IWezModel

/// When the terminal screen resizes its pane to the phone without asking (§10.6, Settings' "Resize
/// to phone automatically"): once per showing of a pane, after the pane has stayed on screen for
/// `dwell` with everything the resize needs known. The scene is in front and not under the app
/// lock's cover, neither the jump palette nor the workspace overview covers the screen, the soft
/// keyboard is down (the pane is fitted to the screen without it), the host is live with the pane
/// in its model, the screen knows the cells the pane gets alone at 1:1, the pane shows alone (not
/// as one of an iPad's real splits, §7.7), and it has no phone-size record (a restore of an earlier
/// resize still settling). The dwell keeps panes the user only pages past at their size.
/// `ActionController.resizeToPhoneAutomatically` then sends the resize, or leaves a pane it does
/// not offer the resize, or one that already fits the width, as it is.
///
/// After that one decision nothing more is sent for the pane while it stays on screen: a desktop
/// that unzooms it, or the user's own restore, stays as it is. A new showing starts when the screen
/// shows another pane, and when the app went to the background, which restores every phone-sized
/// pane (`PhoneSizeStore.restoreAllCount`). Leaving the pane restores it as it restores a confirmed
/// resize (`ActionController.leftPane`).
///
/// The screen calls `observe` with every change of the conditions, in order, and `decide` once the
/// same conditions have held for `dwell`.
struct AutoPhoneResize {
    struct Conditions: Equatable {
        /// The pane on screen.
        var pane: PaneRef
        /// `PhoneSizeStore.restoreAllCount`: how many times the app's going to the background
        /// restored every phone-sized pane.
        var restoreAllCount: UInt64
        /// The setting is on (`ActionController.isAutoPhoneResizeOn`).
        var isOn = false
        /// The scene is active (the app lock's cover makes it inactive).
        var isForeground = false
        /// The jump palette or the workspace overview covers the screen.
        var isCovered = false
        /// The soft keyboard is up.
        var isSoftKeyboardUp = false
        /// The host is live and its model holds the pane.
        var isLive = false
        /// The pane has a `PhoneSizeStore` record.
        var hasRecord = false
        /// The pane shows alone: false while an iPad window can show its tab as real splits.
        var showsAlone = false
        /// The cells the pane gets alone in the content area at 1:1; nil before layout.
        var fit: TerminalSize?

        /// Everything the resize needs is known.
        var isReady: Bool {
            isOn && isForeground && !isCovered && !isSoftKeyboardUp && isLive && !hasRecord && showsAlone && fit != nil
        }
    }

    /// How long a pane stays on screen, with its conditions unchanged and ready, before it is resized.
    static let dwell: Duration = .seconds(1)

    private struct Showing: Equatable {
        var pane: PaneRef
        var restoreAllCount: UInt64

        init(_ conditions: Conditions) {
            pane = conditions.pane
            restoreAllCount = conditions.restoreAllCount
        }
    }

    /// The current showing.
    private var showing: Showing?
    /// The current showing's one decision was made.
    private var decided = false

    /// The conditions changed: another pane, or another `restoreAllCount`, than the last call's
    /// starts a new showing.
    mutating func observe(_ conditions: Conditions) {
        let current = Showing(conditions)
        guard current != showing else { return }
        showing = current
        decided = false
    }

    /// The current showing's one decision, for `conditions` that held for `dwell`: the size to
    /// resize the pane to, or nil when the conditions are not ready, belong to another showing, or
    /// the decision was made.
    mutating func decide(_ conditions: Conditions) -> TerminalSize? {
        guard Showing(conditions) == showing, !decided, conditions.isReady, let fit = conditions.fit else { return nil }
        decided = true
        return fit
    }
}
