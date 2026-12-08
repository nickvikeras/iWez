import Foundation

// Input (DESIGN §6.6) and action (§7.10) values shared by IWezInput, IWezUI and the app's core
// bridge. The bridge maps each one 1:1 to the iwez-core UniFFI value of the same meaning.

/// A key the mux encodes for the pane (`SendKeyDown`, §6.6): the server applies the pane's own
/// keyboard modes (DECCKM, kitty/CSI-u), so the app never encodes escape sequences for these.
public enum TerminalKeyName: Sendable, Hashable, Codable {
    /// Exactly one Unicode scalar, as typed (for example `"a"`, `"A"`, `"é"`, `"|"`).
    case character(String)
    case enter
    case tab
    case backspace
    case escape
    case delete
    case insert
    case home
    case end
    case pageUp
    case pageDown
    case up
    case down
    case left
    case right
    /// F1…F24.
    case function(UInt8)
}

/// Modifiers sent with a key. `option` is Meta/Alt (§6.6: Option acts as Meta); `command` is the
/// mux's SUPER and is never produced by the app's own key handling (Cmd chords are app commands,
/// §7.6), but custom mappings may still name it.
public struct TerminalKeyModifiers: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = TerminalKeyModifiers(rawValue: 1 << 0)
    public static let control = TerminalKeyModifiers(rawValue: 1 << 1)
    public static let option = TerminalKeyModifiers(rawValue: 1 << 2)
    public static let command = TerminalKeyModifiers(rawValue: 1 << 3)
}

/// One input message for a pane (§4.3 input PDUs).
public enum InputItem: Sendable, Hashable {
    /// `SendKeyDown`.
    case key(TerminalKeyName, TerminalKeyModifiers)
    /// `SendPaste` (bracketed on the server when the pane asks for it).
    case paste(String)
    /// `WriteToPane`: raw bytes, used only by custom key mappings (§6.6).
    case write(Data)
    /// `SendMouseEvent`: one wheel notch at `column`, `row` of the live viewport (0 = top row).
    /// The core sends it only while input is armed for the pane and the pane grabs the mouse
    /// (`MOUSE_GRABBED`, §7.3); a one-shot grant never carries it.
    case wheel(WheelDirection, column: UInt16, row: UInt16, modifiers: TerminalKeyModifiers)
}

/// The direction of one wheel notch (§7.3).
public enum WheelDirection: Sendable, Hashable {
    case up
    case down
}

public enum SplitDirection: Sendable, Hashable, Codable {
    /// `wezterm cli split-pane --right`.
    case right
    /// `wezterm cli split-pane --bottom`.
    case down
}

/// One §7.10 action: exactly one action message, sent with its own `ActionGrant`.
public enum PaneAction: Sendable, Hashable {
    /// `SpawnV2` into an existing window (`wezterm cli spawn --window-id … --cwd …`).
    /// `cwd` is an absolute path on the host (not a `file://` URL); `cols`/`rows` follow the
    /// §7.10 size rule and are never the phone's own size.
    case spawnTab(windowID: UInt64, workspace: String, cwd: String?, cols: UInt16, rows: UInt16)
    /// `SpawnV2` with a new window (`wezterm cli spawn --new-window --workspace … --cwd …`).
    /// `workspace` already carries the host's workspace prefix (§7.10).
    case spawnWorkspace(workspace: String, cwd: String?, cols: UInt16, rows: UInt16)
    /// `SplitPane` (`wezterm cli split-pane --right|--bottom`).
    case split(pane: UInt64, direction: SplitDirection)
    /// `KillPane` (`wezterm cli kill-pane`). Closing a tab is one of these per pane.
    case killPane(pane: UInt64)
    /// `TabTitleChanged` (`wezterm cli set-tab-title`).
    case renameTab(tabID: UInt64, title: String)
    /// `RenameWorkspace` (`wezterm cli rename-workspace`); both names are raw mux names.
    case renameWorkspace(old: String, new: String)
    /// `SetFocusedPane` (`wezterm cli activate-pane`) on its own short-lived mux session (§4.3).
    case showOnDesktop(pane: UInt64)
    /// Resize to phone (§10.6), one grant for two messages: `SetPaneZoomed` (zoomed) on `pane`,
    /// the active pane of tab `tabID` (`wezterm cli zoom-pane --zoom`), then, after its reply,
    /// `Resize` of that pane to `cols`×`rows`. The core sends nothing unless its latest `ListPanes`
    /// shows `pane` as that tab's active pane with no pane of the tab zoomed. A failure after the
    /// zoom says the pane stays zoomed.
    case resizeToPhone(tabID: UInt64, pane: UInt64, cols: UInt16, rows: UInt16)
    /// The restore of a resize to phone (§10.6): `SetPaneZoomed` (unzoomed) on `pane` in tab
    /// `tabID` (`wezterm cli zoom-pane --unzoom`). The mux unzooms the tab only if `pane` is its
    /// zoomed pane, restoring the tab's size; otherwise it does nothing.
    case restorePaneSize(tabID: UInt64, pane: UInt64)
}

/// The mux's reply to one action. `id` is the value `perform` returned.
public struct ActionResult: Sendable, Hashable {
    public var id: UInt64
    public var ok: Bool
    /// The mux's `ErrorResponse` reason, or why the core could not send the message.
    public var message: String?
    /// Set for `SpawnV2` and `SplitPane` replies (`SpawnResponse`).
    public var paneID: UInt64?
    public var tabID: UInt64?
    public var windowID: UInt64?

    public init(id: UInt64, ok: Bool, message: String?, paneID: UInt64?, tabID: UInt64?, windowID: UInt64?) {
        self.id = id
        self.ok = ok
        self.message = message
        self.paneID = paneID
        self.tabID = tabID
        self.windowID = windowID
    }
}
