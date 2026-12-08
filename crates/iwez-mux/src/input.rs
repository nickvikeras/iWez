//! Input (DESIGN §6.6) and action (§7.10) requests, and the PDUs they become (§4.3).
//!
//! Every request maps to exactly the message WezTerm's own client sends for it: keys, pastes and
//! writes as `wezterm-client`'s `ClientPane` sends them, a wheel notch as the GUI's
//! `SendMouseEvent` for a wheel over a pane that grabbed the mouse, actions as the matching
//! `wezterm cli` command builds them.

use crate::allowlist::{ActionPdu, InputPdu, PaneUnzoom, WheelEvent};
use config::keyassignment::SpawnTabDomain;
use mux::tab::{SplitDirection as MuxSplitDirection, SplitRequest, SplitSize};
use termwiz::input::{KeyCode, KeyEvent, Modifiers};
use wezterm_term::TerminalSize;

/// A key the mux encodes for the pane with the pane's own keyboard modes (`SendKeyDown`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyName {
    Char(char),
    Enter,
    Tab,
    Backspace,
    Escape,
    Delete,
    Insert,
    Home,
    End,
    PageUp,
    PageDown,
    Up,
    Down,
    Left,
    Right,
    /// F1 to F24. [`crate::MuxClient`] refuses any other number: the mux's key encoder panics
    /// on F0 (termwiz `KeyCode::encode`), which would take down every pane of the host (§4.3).
    Function(u8),
}

impl KeyName {
    fn key_code(self) -> KeyCode {
        match self {
            KeyName::Char(c) => KeyCode::Char(c),
            KeyName::Enter => KeyCode::Enter,
            KeyName::Tab => KeyCode::Tab,
            KeyName::Backspace => KeyCode::Backspace,
            KeyName::Escape => KeyCode::Escape,
            KeyName::Delete => KeyCode::Delete,
            KeyName::Insert => KeyCode::Insert,
            KeyName::Home => KeyCode::Home,
            KeyName::End => KeyCode::End,
            KeyName::PageUp => KeyCode::PageUp,
            KeyName::PageDown => KeyCode::PageDown,
            KeyName::Up => KeyCode::UpArrow,
            KeyName::Down => KeyCode::DownArrow,
            KeyName::Left => KeyCode::LeftArrow,
            KeyName::Right => KeyCode::RightArrow,
            KeyName::Function(n) => KeyCode::Function(n),
        }
    }
}

/// Modifiers held with a key; `sup` is the mux's SUPER.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct KeyMods {
    pub shift: bool,
    pub ctrl: bool,
    pub alt: bool,
    pub sup: bool,
}

impl KeyMods {
    pub(crate) fn modifiers(self) -> Modifiers {
        let mut m = Modifiers::NONE;
        for (held, bit) in [
            (self.shift, Modifiers::SHIFT),
            (self.ctrl, Modifiers::CTRL),
            (self.alt, Modifiers::ALT),
            (self.sup, Modifiers::SUPER),
        ] {
            if held {
                m |= bit;
            }
        }
        m
    }
}

/// Which way one wheel notch turns (§7.3).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WheelDirection {
    Up,
    Down,
}

/// One input message for a pane (§4.3 input PDUs).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InputRequest {
    /// `SendKeyDown`: the mux encodes the key for the pane.
    Key { key: KeyName, mods: KeyMods },
    /// `SendPaste`: the mux applies bracketed paste when the pane asked for it.
    Paste(String),
    /// `WriteToPane`: bytes written to the pane's pty as they are.
    Write(Vec<u8>),
    /// `SendMouseEvent` of one wheel notch over the cell at `column`, `row` (`row` 0 is the top
    /// of the live viewport), the only mouse event the allowlist can express (§4.3, §7.3). The
    /// client accepts it only for an armed pane whose latest render push had `mouse_grabbed`.
    Wheel {
        direction: WheelDirection,
        column: u16,
        row: u16,
        mods: KeyMods,
    },
}

impl InputRequest {
    pub(crate) fn is_wheel(&self) -> bool {
        matches!(self, InputRequest::Wheel { .. })
    }

    /// False for a key the mux must never receive: a function key outside F1–F24.
    pub(crate) fn is_sendable(&self) -> bool {
        match self {
            InputRequest::Key {
                key: KeyName::Function(n),
                ..
            } => (1..=24).contains(n),
            _ => true,
        }
    }

    /// The PDU `ClientPane` sends for this input (wezterm-client/src/pane/clientpane.rs
    /// `key_down`, `send_paste`, `writer`, `mouse_event`): a key carries `InputSerial::now()`.
    pub(crate) fn into_pdu(self, pane: u64) -> InputPdu {
        let pane_id = pane as usize;
        match self {
            InputRequest::Key { key, mods } => InputPdu::SendKeyDown(codec::SendKeyDown {
                pane_id,
                event: KeyEvent {
                    key: key.key_code(),
                    modifiers: mods.modifiers(),
                },
                input_serial: codec::InputSerial::now(),
            }),
            InputRequest::Paste(data) => InputPdu::SendPaste(codec::SendPaste { pane_id, data }),
            InputRequest::Write(data) => InputPdu::WriteToPane(codec::WriteToPane { pane_id, data }),
            InputRequest::Wheel {
                direction,
                column,
                row,
                mods,
            } => InputPdu::Wheel(WheelEvent::new(pane, direction, column, row, mods)),
        }
    }
}

/// Where a split puts the new pane: `split-pane --right` or `split-pane --bottom`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SplitDirection {
    Right,
    Down,
}

/// One §7.10 action: one action PDU sent with its own `ActionGrant`, or, for
/// [`ActionRequest::ResizeToPhone`], a zoom whose reply lets one `Resize` follow (§10.6).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActionRequest {
    /// `wezterm cli spawn --window-id <window_id> --cwd <cwd>`.
    SpawnTab {
        window_id: u64,
        /// The target window's workspace; the mux ignores it for an existing window.
        workspace: String,
        cwd: Option<String>,
        cols: u16,
        rows: u16,
    },
    /// `wezterm cli spawn --new-window --workspace <workspace> --cwd <cwd>`.
    SpawnWorkspace {
        workspace: String,
        cwd: Option<String>,
        cols: u16,
        rows: u16,
    },
    /// `wezterm cli split-pane --pane-id <pane> --right|--bottom`.
    SplitPane {
        pane: u64,
        direction: SplitDirection,
    },
    /// `wezterm cli kill-pane --pane-id <pane>`.
    KillPane { pane: u64 },
    /// `wezterm cli set-tab-title --tab-id <tab_id> <title>`.
    RenameTab { tab_id: u64, title: String },
    /// `wezterm cli rename-workspace --workspace <old> <new>`.
    RenameWorkspace { old: String, new: String },
    /// Resize to phone (§10.6): zoom `pane` in `tab_id` (`SetPaneZoomed`, `zoomed: true`), then,
    /// once the mux answered it and the tab has been quiet for 500 ms (at most 3 s after the
    /// reply), `Resize` that pane to `cols`×`rows`; the result follows a `ListPanes` that shows
    /// the size, and one more `ListPanes` goes out about 1 s later. The zoom must target the
    /// tab's active pane (the mux would make any other pane active), so the session refuses it,
    /// sending nothing, unless its latest `ListPanes` shows `pane` in `tab_id` as the tab's
    /// active pane with no zoomed pane in the tab, and `cols` and `rows` are non-zero. The held
    /// `Resize` is dropped unsent, and the action fails, when a
    /// [`ActionRequest::RestorePaneSize`] of the pane goes out first or a `ListPanes` shows the
    /// pane no longer zoomed. The app asks first, naming the E6 risk (some programs duplicate
    /// their scrollback on a resize).
    ResizeToPhone {
        tab_id: u64,
        pane: u64,
        cols: u16,
        rows: u16,
    },
    /// Restore after [`ActionRequest::ResizeToPhone`] (§10.6):
    /// `wezterm cli zoom-pane --pane-id <pane> --unzoom` (`SetPaneZoomed`, `zoomed: false`). The
    /// mux unzooms the tab only if `pane` is its zoomed pane, restoring the tab's size and
    /// re-applying it to every pane; otherwise it does nothing. A resize to phone of the pane
    /// whose `Resize` has not gone out fails without it.
    RestorePaneSize { tab_id: u64, pane: u64 },
}

/// What an [`ActionRequest`] sends first.
#[derive(Debug)]
pub(crate) enum ActionMessage {
    /// The request's one action PDU.
    Pdu(ActionPdu),
    /// The zoom of a resize to phone (§10.6); its `Resize` follows the zoom's reply.
    PhoneZoom {
        tab_id: u64,
        pane: u64,
        cols: u16,
        rows: u16,
    },
}

/// The mux's successful reply to an action.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActionOutcome {
    /// `SpawnResponse`: `SpawnV2` and `SplitPane`.
    Spawned { pane: u64, tab: u64, window: u64 },
    /// `UnitResponse`.
    Done,
}

/// The `TerminalSize` `wezterm cli spawn` sends is `config.initial_size(0, None)`
/// (wezterm/src/cli/spawn_command.rs:97). With no cell pixel size, `initial_size` assumes 8×16
/// pixel cells and sets `dpi` to its argument (config/src/config.rs:1524-1531). The phone cannot
/// read the host's config, so `cols`/`rows` come from the caller (§7.10 Size: the target window's
/// active tab, or the host's largest tab for a new window) and only the pixel fields follow
/// that rule.
fn spawn_size(cols: u16, rows: u16) -> TerminalSize {
    let (cols, rows) = (cols as usize, rows as usize);
    TerminalSize {
        rows,
        cols,
        pixel_width: 8 * cols,
        pixel_height: 16 * rows,
        dpi: 0,
    }
}

/// The `TerminalSize` of a resize to phone (§10.6): `cols`×`rows` cells, with the pane's `dpi`
/// and its cell pixel size (`current` is its size in the latest `ListPanes`), or the 8×16 pixel
/// cells of [`spawn_size`] when the pane reports no whole-pixel cell size.
pub(crate) fn phone_size(cols: u16, rows: u16, current: &TerminalSize) -> TerminalSize {
    let cell_width = current.pixel_width.checked_div(current.cols).unwrap_or(0);
    let cell_height = current.pixel_height.checked_div(current.rows).unwrap_or(0);
    let (cell_width, cell_height) = if cell_width > 0 && cell_height > 0 {
        (cell_width, cell_height)
    } else {
        (8, 16)
    };
    let (cols, rows) = (cols as usize, rows as usize);
    TerminalSize {
        rows,
        cols,
        pixel_width: cell_width * cols,
        pixel_height: cell_height * rows,
        dpi: current.dpi,
    }
}

impl ActionRequest {
    /// What the request sends first. An action PDU is built field for field as its
    /// `wezterm cli` command builds it
    /// (wezterm/src/cli/{spawn_command,split_pane,kill_pane,set_tab_title,rename_workspace,
    /// zoom_pane}.rs). No `--domain-name` and no program are given, so `domain` is
    /// `DefaultDomain` for a spawn (`CurrentPaneDomain` for a split, as `split-pane` always
    /// sends) and `command` is `None`.
    pub(crate) fn into_message(self) -> ActionMessage {
        let pdu = match self {
            // With `window_id: Some`, the server spawns into that window at its active tab's
            // size and ignores `workspace` and `size`: `Mux::spawn_tab_or_window` only uses
            // `workspace_for_new_window` (and the requested size) when it creates a window
            // (mux/src/lib.rs:1334-1353). The window's own workspace is sent anyway, which is
            // what the command sends when that workspace is the configured default.
            ActionRequest::SpawnTab {
                window_id,
                workspace,
                cwd,
                cols,
                rows,
            } => ActionPdu::SpawnV2(codec::SpawnV2 {
                domain: SpawnTabDomain::DefaultDomain,
                window_id: Some(window_id as usize),
                command: None,
                command_dir: cwd,
                size: spawn_size(cols, rows),
                workspace,
            }),
            ActionRequest::SpawnWorkspace {
                workspace,
                cwd,
                cols,
                rows,
            } => ActionPdu::SpawnV2(codec::SpawnV2 {
                domain: SpawnTabDomain::DefaultDomain,
                window_id: None,
                command: None,
                command_dir: cwd,
                size: spawn_size(cols, rows),
                workspace,
            }),
            ActionRequest::SplitPane { pane, direction } => {
                ActionPdu::SplitPane(codec::SplitPane {
                    pane_id: pane as usize,
                    split_request: SplitRequest {
                        direction: match direction {
                            SplitDirection::Right => MuxSplitDirection::Horizontal,
                            SplitDirection::Down => MuxSplitDirection::Vertical,
                        },
                        target_is_second: true,
                        size: SplitSize::Percent(50),
                        top_level: false,
                    },
                    command: None,
                    command_dir: None,
                    domain: SpawnTabDomain::CurrentPaneDomain,
                    move_pane_id: None,
                })
            }
            ActionRequest::KillPane { pane } => ActionPdu::KillPane(codec::KillPane {
                pane_id: pane as usize,
            }),
            ActionRequest::RenameTab { tab_id, title } => {
                ActionPdu::TabTitleChanged(codec::TabTitleChanged {
                    tab_id: tab_id as usize,
                    title,
                })
            }
            ActionRequest::RenameWorkspace { old, new } => {
                ActionPdu::RenameWorkspace(codec::RenameWorkspace {
                    old_workspace: old,
                    new_workspace: new,
                })
            }
            ActionRequest::RestorePaneSize { tab_id, pane } => {
                ActionPdu::Unzoom(PaneUnzoom::new(tab_id, pane))
            }
            ActionRequest::ResizeToPhone {
                tab_id,
                pane,
                cols,
                rows,
            } => {
                return ActionMessage::PhoneZoom {
                    tab_id,
                    pane,
                    cols,
                    rows,
                }
            }
        };
        ActionMessage::Pdu(pdu)
    }
}

