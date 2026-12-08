//! The typed message allowlist (DESIGN §4.3).
//!
//! Every PDU the main session sends goes through one [`MuxWriter`]. Its three capabilities share
//! the same session and serial counter:
//!
//! - [`ReadConn`] ([`MuxWriter::read`]) sends [`ReadPdu`]s at any time;
//! - [`InputConn`] ([`MuxWriter::input`]) sends [`InputPdu`]s and needs an [`InputGrant`];
//! - [`ActionConn`] ([`MuxWriter::action`]) sends exactly one [`ActionPdu`] and consumes the
//!   [`ActionGrant`] it was opened with.
//!
//! `SetClientId` goes out only through the input or action capability, so only under a grant
//! (§4.3). `SetFocusedPane` goes out only through a [`SideWriter`], the writer of the
//! short-lived side session, which sends nothing else but `GetCodecVersion`.
//!
//! Grants have no public constructor: only this crate creates them, when the embedder arms input
//! or takes an action (`MuxClient::arm_input`, `send_input_once`, `action`), so code outside the
//! crate cannot express an input or action PDU send. The PDUs that are never allowed
//! (`SetPalette`, `WindowTitleChanged`, `SetWindowWorkspace`, `MovePaneToNewTab`,
//! `EraseScrollbackRequest`, `ActivatePaneDirection`, `AdjustPaneSize`,
//! `SearchScrollbackRequest`, …) have no variant in any of the three enums. `SendMouseEvent` is
//! wheel-only (§4.3, §7.3): [`InputPdu::Wheel`] holds a [`WheelEvent`], which can only be one
//! wheel notch up or down, so no click, drag, release or motion is expressible.
//!
//! `SetPaneZoomed` and `Resize` go out only as resize to phone (§10.6), under one action grant:
//! [`ActionConn::send_phone_zoom`] zooms a pane (`zoomed: true`) and returns a
//! [`PhoneResizeGrant`] for that tab and pane, which [`MuxWriter::phone_resize`] consumes for
//! exactly one `Resize` of that same pane. The only other form is the restore,
//! [`ActionPdu::Unzoom`], whose [`PaneUnzoom`] can only encode `zoomed: false`. No variant of
//! the three enums takes a raw `codec::Resize` or `codec::SetPaneZoomed`.
//!
//! Read PDUs go out at any time:
//!
//! ```
//! use iwez_mux::allowlist::{InputPdu, MuxWriter, ReadPdu};
//! use iwez_mux::codec::WriteToPane;
//!
//! let mut writer = MuxWriter::new(None);
//! // An input PDU can be built, but only an `InputConn` accepts it.
//! let _typed = InputPdu::WriteToPane(WriteToPane { pane_id: 1, data: b"ls\n".to_vec() });
//! assert_eq!(writer.read().send(ReadPdu::Ping).unwrap(), iwez_mux::FIRST_SERIAL);
//! assert!(!writer.take_output().is_empty());
//! ```
//!
//! An input PDU cannot be sent through the read capability:
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::{InputPdu, MuxWriter, ReadPdu};
//! use iwez_mux::codec::WriteToPane;
//!
//! let mut writer = MuxWriter::new(None);
//! let typed = InputPdu::WriteToPane(WriteToPane { pane_id: 1, data: b"ls\n".to_vec() });
//! writer.read().send(typed).unwrap();
//! ```
//!
//! and the input capability needs a grant, which code outside this crate cannot create:
//!
//! ```compile_fail,E0423
//! use iwez_mux::allowlist::{InputGrant, InputPdu, MuxWriter};
//! use iwez_mux::codec::WriteToPane;
//!
//! let mut writer = MuxWriter::new(None);
//! let typed = InputPdu::WriteToPane(WriteToPane { pane_id: 1, data: b"ls\n".to_vec() });
//! let grant = InputGrant(());
//! writer.input(&grant).send(typed).unwrap();
//! ```
//!
//! An action goes out through the action capability, which consumes its grant:
//!
//! ```
//! use iwez_mux::allowlist::{ActionGrant, ActionPdu, MuxWriter};
//! use iwez_mux::codec::KillPane;
//!
//! fn close(writer: &mut MuxWriter, grant: ActionGrant) -> anyhow::Result<u64> {
//!     writer.action(grant).send(ActionPdu::KillPane(KillPane { pane_id: 1 }))
//! }
//! ```
//!
//! An action grant cannot be created outside this crate:
//!
//! ```compile_fail,E0423
//! use iwez_mux::allowlist::{ActionGrant, ActionPdu, MuxWriter};
//! use iwez_mux::codec::KillPane;
//!
//! let mut writer = MuxWriter::new(None);
//! let grant = ActionGrant(());
//! writer.action(grant).send(ActionPdu::KillPane(KillPane { pane_id: 1 })).unwrap();
//! ```
//!
//! an action PDU cannot be sent through the read capability:
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::{ActionPdu, MuxWriter};
//! use iwez_mux::codec::KillPane;
//!
//! let mut writer = MuxWriter::new(None);
//! writer.read().send(ActionPdu::KillPane(KillPane { pane_id: 1 })).unwrap();
//! ```
//!
//! nor through the input capability, even while input is armed:
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::{ActionPdu, InputGrant, MuxWriter};
//! use iwez_mux::codec::KillPane;
//!
//! fn close(writer: &mut MuxWriter, armed: &InputGrant) -> anyhow::Result<u64> {
//!     writer.input(armed).send(ActionPdu::KillPane(KillPane { pane_id: 1 }))
//! }
//! ```
//!
//! and one grant sends exactly one message: a second send through the same capability,
//!
//! ```compile_fail,E0382
//! use iwez_mux::allowlist::{ActionGrant, ActionPdu, MuxWriter};
//! use iwez_mux::codec::KillPane;
//!
//! fn close_two(writer: &mut MuxWriter, grant: ActionGrant) {
//!     let conn = writer.action(grant);
//!     conn.send(ActionPdu::KillPane(KillPane { pane_id: 1 })).unwrap();
//!     conn.send(ActionPdu::KillPane(KillPane { pane_id: 2 })).unwrap();
//! }
//! ```
//!
//! or a second capability from the same grant, does not compile:
//!
//! ```compile_fail,E0382
//! use iwez_mux::allowlist::{ActionGrant, ActionPdu, MuxWriter};
//! use iwez_mux::codec::KillPane;
//!
//! fn close_two(writer: &mut MuxWriter, grant: ActionGrant) {
//!     writer.action(grant).send(ActionPdu::KillPane(KillPane { pane_id: 1 })).unwrap();
//!     writer.action(grant).send(ActionPdu::KillPane(KillPane { pane_id: 2 })).unwrap();
//! }
//! ```
//!
//! A wheel notch is the only mouse event: an arbitrary `SendMouseEvent` cannot go through the
//! input capability,
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::{InputGrant, MuxWriter};
//! use iwez_mux::codec::SendMouseEvent;
//!
//! fn click(writer: &mut MuxWriter, armed: &InputGrant, event: SendMouseEvent) -> anyhow::Result<u64> {
//!     writer.input(armed).send(event)
//! }
//! ```
//!
//! nor inside the wheel variant,
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::{InputGrant, InputPdu, MuxWriter};
//! use iwez_mux::codec::SendMouseEvent;
//!
//! fn click(writer: &mut MuxWriter, armed: &InputGrant, event: SendMouseEvent) -> anyhow::Result<u64> {
//!     writer.input(armed).send(InputPdu::Wheel(event))
//! }
//! ```
//!
//! nor through the read or action capabilities,
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::MuxWriter;
//! use iwez_mux::codec::SendMouseEvent;
//!
//! fn click(writer: &mut MuxWriter, event: SendMouseEvent) -> anyhow::Result<u64> {
//!     writer.read().send(event)
//! }
//! ```
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::{ActionGrant, MuxWriter};
//! use iwez_mux::codec::SendMouseEvent;
//!
//! fn click(writer: &mut MuxWriter, grant: ActionGrant, event: SendMouseEvent) -> anyhow::Result<u64> {
//!     writer.action(grant).send(event)
//! }
//! ```
//!
//! A [`WheelEvent`] has no conversion from a `MouseEvent`, such as a left click,
//!
//! ```compile_fail,E0277
//! use iwez_mux::allowlist::WheelEvent;
//! use iwez_mux::codec::SendMouseEvent;
//!
//! fn wrap(click: SendMouseEvent) -> WheelEvent {
//!     WheelEvent::from(click.event)
//! }
//! ```
//!
//! and no field code outside this module can set:
//!
//! ```compile_fail,E0451
//! use iwez_mux::allowlist::WheelEvent;
//! use iwez_mux::{KeyMods, WheelDirection};
//!
//! let notch = WheelEvent {
//!     pane_id: 1,
//!     direction: WheelDirection::Up,
//!     column: 0,
//!     row: 0,
//!     mods: KeyMods::default(),
//! };
//! ```
//!
//! Only a notch up or down over a cell, with modifiers, can be built:
//!
//! ```
//! use iwez_mux::allowlist::{InputPdu, WheelEvent};
//! use iwez_mux::{KeyMods, WheelDirection};
//!
//! let _notch = InputPdu::Wheel(WheelEvent::new(1, WheelDirection::Up, 10, 3, KeyMods::default()));
//! ```
//!
//! `SetClientId` goes out only through the input or action capability, so only under a grant:
//!
//! ```
//! use iwez_mux::allowlist::{ActionGrant, ActionPdu, InputGrant, MuxWriter};
//! use iwez_mux::codec::{KillPane, SetClientId};
//!
//! fn register_then_type(writer: &mut MuxWriter, armed: &InputGrant, id: SetClientId) {
//!     writer.input(armed).send_client_id(id).unwrap();
//! }
//!
//! fn register_then_close(writer: &mut MuxWriter, grant: ActionGrant, id: SetClientId) {
//!     let mut conn = writer.action(grant);
//!     conn.send_client_id(id).unwrap();
//!     conn.send(ActionPdu::KillPane(KillPane { pane_id: 1 })).unwrap();
//! }
//! ```
//!
//! The writer itself and the read capability cannot send it:
//!
//! ```compile_fail,E0599
//! use iwez_mux::allowlist::MuxWriter;
//! use iwez_mux::codec::SetClientId;
//!
//! fn register(writer: &mut MuxWriter, id: SetClientId) -> anyhow::Result<u64> {
//!     writer.send_client_id(id)
//! }
//! ```
//!
//! ```compile_fail,E0599
//! use iwez_mux::allowlist::MuxWriter;
//! use iwez_mux::codec::SetClientId;
//!
//! fn register(writer: &mut MuxWriter, id: SetClientId) -> anyhow::Result<u64> {
//!     writer.read().send_client_id(id)
//! }
//! ```
//!
//! and it is not an input PDU either, so a grant's capability cannot repeat it:
//!
//! ```compile_fail,E0599
//! use iwez_mux::allowlist::InputPdu;
//! use iwez_mux::codec::SetClientId;
//!
//! fn register(id: SetClientId) -> InputPdu {
//!     InputPdu::SetClientId(id)
//! }
//! ```
//!
//! `SetFocusedPane` is not an action of the main session:
//!
//! ```compile_fail,E0599
//! use iwez_mux::allowlist::ActionPdu;
//! use iwez_mux::codec::SetFocusedPane;
//!
//! let _focus = ActionPdu::SetFocusedPane(SetFocusedPane { pane_id: 1 });
//! ```
//!
//! and the side session's writer has no read, input or action capability:
//!
//! ```compile_fail,E0599
//! use iwez_mux::allowlist::{ReadPdu, SideWriter};
//!
//! let mut side = SideWriter::new(None);
//! side.read().send(ReadPdu::ListPanes).unwrap();
//! ```
//!
//! ```compile_fail,E0599
//! use iwez_mux::allowlist::{ActionGrant, ActionPdu, SideWriter};
//! use iwez_mux::codec::KillPane;
//!
//! fn close(side: &mut SideWriter, grant: ActionGrant) -> anyhow::Result<u64> {
//!     side.action(grant).send(ActionPdu::KillPane(KillPane { pane_id: 1 }))
//! }
//! ```
//!
//! Resize to phone zooms under an action grant, then resizes under the grant the zoom returned:
//!
//! ```
//! use iwez_mux::allowlist::{ActionGrant, ActionPdu, MuxWriter, PaneUnzoom};
//! use wezterm_term::TerminalSize;
//!
//! fn to_phone(writer: &mut MuxWriter, grant: ActionGrant, size: TerminalSize) {
//!     let (_zoom_serial, resize) = writer.action(grant).send_phone_zoom(2, 3).unwrap();
//!     // Once the mux has answered the zoom:
//!     writer.phone_resize(resize, size).unwrap();
//! }
//!
//! fn restore(writer: &mut MuxWriter, grant: ActionGrant) -> anyhow::Result<u64> {
//!     writer.action(grant).send(ActionPdu::Unzoom(PaneUnzoom::new(2, 3)))
//! }
//! ```
//!
//! A [`PhoneResizeGrant`] cannot be created outside this crate,
//!
//! ```compile_fail,E0451
//! use iwez_mux::allowlist::{MuxWriter, PhoneResizeGrant};
//! use wezterm_term::TerminalSize;
//!
//! fn resize(writer: &mut MuxWriter, size: TerminalSize) -> anyhow::Result<u64> {
//!     writer.phone_resize(PhoneResizeGrant { tab_id: 2, pane_id: 3 }, size)
//! }
//! ```
//!
//! one grant sends one `Resize`,
//!
//! ```compile_fail,E0382
//! use iwez_mux::allowlist::{MuxWriter, PhoneResizeGrant};
//! use wezterm_term::TerminalSize;
//!
//! fn resize_twice(writer: &mut MuxWriter, grant: PhoneResizeGrant, size: TerminalSize) {
//!     writer.phone_resize(grant, size).unwrap();
//!     writer.phone_resize(grant, size).unwrap();
//! }
//! ```
//!
//! the zoom needs an action grant (the read capability has no zoom),
//!
//! ```compile_fail,E0599
//! use iwez_mux::allowlist::MuxWriter;
//!
//! fn zoom(writer: &mut MuxWriter) {
//!     writer.read().send_phone_zoom(2, 3).unwrap();
//! }
//! ```
//!
//! and a raw `Resize` or `SetPaneZoomed` goes through no capability: not read,
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::MuxWriter;
//! use iwez_mux::codec::Resize;
//!
//! fn resize(writer: &mut MuxWriter, resize: Resize) -> anyhow::Result<u64> {
//!     writer.read().send(resize)
//! }
//! ```
//!
//! not input,
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::{InputGrant, MuxWriter};
//! use iwez_mux::codec::SetPaneZoomed;
//!
//! fn zoom(writer: &mut MuxWriter, armed: &InputGrant, zoom: SetPaneZoomed) -> anyhow::Result<u64> {
//!     writer.input(armed).send(zoom)
//! }
//! ```
//!
//! not action,
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::{ActionGrant, MuxWriter};
//! use iwez_mux::codec::Resize;
//!
//! fn resize(writer: &mut MuxWriter, grant: ActionGrant, resize: Resize) -> anyhow::Result<u64> {
//!     writer.action(grant).send(resize)
//! }
//! ```
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::{ActionGrant, MuxWriter};
//! use iwez_mux::codec::SetPaneZoomed;
//!
//! fn zoom(writer: &mut MuxWriter, grant: ActionGrant, zoom: SetPaneZoomed) -> anyhow::Result<u64> {
//!     writer.action(grant).send(zoom)
//! }
//! ```
//!
//! and no variant wraps one:
//!
//! ```compile_fail,E0599
//! use iwez_mux::allowlist::ActionPdu;
//! use iwez_mux::codec::Resize;
//!
//! fn wrap(resize: Resize) -> ActionPdu {
//!     ActionPdu::Resize(resize)
//! }
//! ```
//!
//! ```compile_fail,E0308
//! use iwez_mux::allowlist::ActionPdu;
//! use iwez_mux::codec::SetPaneZoomed;
//!
//! fn wrap(zoom: SetPaneZoomed) -> ActionPdu {
//!     ActionPdu::Unzoom(zoom)
//! }
//! ```
//!
//! ```compile_fail,E0599
//! use iwez_mux::allowlist::InputPdu;
//! use iwez_mux::codec::SetPaneZoomed;
//!
//! fn wrap(zoom: SetPaneZoomed) -> InputPdu {
//!     InputPdu::SetPaneZoomed(zoom)
//! }
//! ```

use crate::input::{KeyMods, WheelDirection};
use crate::{PduTrace, FIRST_SERIAL};
use codec::Pdu;
use std::ops::Range;
use std::time::{SystemTime, UNIX_EPOCH};

/// PDUs that only read mux state (§4.3).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReadPdu {
    GetCodecVersion,
    ListPanes,
    GetLines {
        pane_id: u64,
        lines: Vec<Range<i64>>,
    },
    GetPaneRenderChanges {
        pane_id: u64,
    },
    GetPaneRenderableDimensions {
        pane_id: u64,
    },
    /// The data of the image with SHA-256 `data_hash` on cell `cell_idx` of stable row
    /// `line_idx` (§5 inline images).
    GetImageCell {
        pane_id: u64,
        line_idx: i64,
        cell_idx: usize,
        data_hash: [u8; 32],
    },
    Ping,
}

/// PDUs that type into a pane (§4.3, §6.6). Sendable only with an [`InputGrant`].
#[derive(Debug)]
pub enum InputPdu {
    SendKeyDown(codec::SendKeyDown),
    SendPaste(codec::SendPaste),
    WriteToPane(codec::WriteToPane),
    /// `SendMouseEvent`, wheel-only (§4.3, §7.3).
    Wheel(WheelEvent),
}

/// One wheel notch over a pane's cell: the only `SendMouseEvent` the allowlist can express
/// (§4.3). Its fields are private and [`WheelEvent::new`] is its only constructor, so it is
/// always a `Press` of `WheelUp(1)` or `WheelDown(1)`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WheelEvent {
    pane_id: usize,
    direction: WheelDirection,
    column: u16,
    row: u16,
    mods: KeyMods,
}

impl WheelEvent {
    /// One notch `direction` over `column`, `row` of `pane`'s live viewport (row 0 at the top).
    pub fn new(
        pane: u64,
        direction: WheelDirection,
        column: u16,
        row: u16,
        mods: KeyMods,
    ) -> WheelEvent {
        WheelEvent {
            pane_id: pane as usize,
            direction,
            column,
            row,
            mods,
        }
    }

    /// The message the GUI sends for one wheel notch over a pane that grabbed the mouse
    /// (wezterm-gui `mouse_event_terminal`): a `Press` of `WheelUp(1)`/`WheelDown(1)` at the
    /// cell, with no pixel offset.
    fn into_codec(self) -> codec::SendMouseEvent {
        use wezterm_term::input::{MouseButton, MouseEvent, MouseEventKind};
        codec::SendMouseEvent {
            pane_id: self.pane_id,
            event: MouseEvent {
                kind: MouseEventKind::Press,
                x: usize::from(self.column),
                y: i64::from(self.row),
                x_pixel_offset: 0,
                y_pixel_offset: 0,
                button: match self.direction {
                    WheelDirection::Up => MouseButton::WheelUp(1),
                    WheelDirection::Down => MouseButton::WheelDown(1),
                },
                modifiers: self.mods.modifiers(),
            },
        }
    }
}

/// PDUs that change the desktop's mux (§4.3, §7.10). Sendable only with an [`ActionGrant`].
#[derive(Debug)]
pub enum ActionPdu {
    SpawnV2(codec::SpawnV2),
    SplitPane(codec::SplitPane),
    KillPane(codec::KillPane),
    TabTitleChanged(codec::TabTitleChanged),
    RenameWorkspace(codec::RenameWorkspace),
    /// `SetPaneZoomed` with `zoomed: false`: the restore of a resize to phone (§10.6).
    Unzoom(PaneUnzoom),
}

/// `wezterm cli zoom-pane --pane-id <pane> --unzoom` for a pane of a tab: the only
/// `SetPaneZoomed` an [`ActionPdu`] can hold (§10.6). Its fields are private, so it cannot say
/// `zoomed: true`. The mux unzooms the tab only if that pane is its zoomed pane.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PaneUnzoom {
    tab_id: usize,
    pane_id: usize,
}

impl PaneUnzoom {
    pub fn new(tab: u64, pane: u64) -> PaneUnzoom {
        PaneUnzoom {
            tab_id: tab as usize,
            pane_id: pane as usize,
        }
    }
}

/// Permission for the one `Resize` of a resize to phone (§10.6): only
/// [`ActionConn::send_phone_zoom`] creates it, for the tab and pane it zoomed, and
/// [`MuxWriter::phone_resize`] consumes it. No constructor is public.
#[derive(Debug)]
pub struct PhoneResizeGrant {
    tab_id: usize,
    pane_id: usize,
}

/// Proof that input is armed for the session (§6.6), or a one-shot grant for a few requests.
/// No constructor is public.
#[derive(Debug)]
pub struct InputGrant(());

impl InputGrant {
    pub(crate) fn new() -> InputGrant {
        InputGrant(())
    }
}

/// Permission for exactly one action message (§7.10). No constructor is public; sending
/// consumes it.
#[derive(Debug)]
pub struct ActionGrant(());

impl ActionGrant {
    pub(crate) fn new() -> ActionGrant {
        ActionGrant(())
    }
}

/// Encodes PDUs with increasing serials into an output buffer and traces each one as
/// `<unix_ms> serial=<n> pdu=<Name> class=<read|input|action>`, plus the writer's suffix.
pub struct MuxWriter {
    out: Vec<u8>,
    next_serial: u64,
    trace: Option<PduTrace>,
    /// Appended to every trace line: empty on the main session, [`SIDE_TRACE_SUFFIX`] in a
    /// [`SideWriter`].
    trace_suffix: &'static str,
}

/// Trace suffix of the short-lived `SetFocusedPane` session (§4.3).
const SIDE_TRACE_SUFFIX: &str = " session=side";

impl MuxWriter {
    /// Serials start at [`FIRST_SERIAL`] (direct-e2e.md G2: `wezterm cli proxy` forwards its
    /// own serial-1 reply).
    pub fn new(trace: Option<PduTrace>) -> MuxWriter {
        MuxWriter::with_trace_suffix(trace, "")
    }

    fn with_trace_suffix(trace: Option<PduTrace>, suffix: &'static str) -> MuxWriter {
        MuxWriter {
            out: Vec::with_capacity(4096),
            next_serial: FIRST_SERIAL,
            trace,
            trace_suffix: suffix,
        }
    }

    pub fn read(&mut self) -> ReadConn<'_> {
        ReadConn { writer: self }
    }

    pub fn input<'a>(&'a mut self, _grant: &'a InputGrant) -> InputConn<'a> {
        InputConn { writer: self }
    }

    pub fn action(&mut self, _grant: ActionGrant) -> ActionConn<'_> {
        ActionConn { writer: self }
    }

    /// Encoded bytes not yet written to the stream.
    pub fn pending_output(&self) -> &[u8] {
        &self.out
    }

    pub fn take_output(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.out)
    }

    pub(crate) fn clear_output(&mut self) {
        self.out.clear();
    }

    /// `Resize` of the pane the grant's zoom targeted, to `size` (class=action, §10.6). Send it
    /// only after the mux answered the zoom, so the pane is the tab's zoomed pane and the mux
    /// keeps the tab's split sizes (mux/src/tab.rs `rebuild_splits_sizes_from_contained_panes`
    /// returns early while the tab is zoomed).
    pub fn phone_resize(
        &mut self,
        grant: PhoneResizeGrant,
        size: wezterm_term::TerminalSize,
    ) -> anyhow::Result<u64> {
        let pdu = Pdu::Resize(codec::Resize {
            containing_tab_id: grant.tab_id,
            pane_id: grant.pane_id,
            size,
        });
        self.send(pdu, "action")
    }

    fn send(&mut self, pdu: Pdu, class: &str) -> anyhow::Result<u64> {
        let serial = self.next_serial;
        pdu.encode(&mut self.out, serial)?;
        self.next_serial += 1;
        if let Some(trace) = &self.trace {
            let ms = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_or(0, |d| d.as_millis());
            // A zoom's direction is part of what it does (§10.6): ` zoomed=true|false`.
            let zoomed = match &pdu {
                Pdu::SetPaneZoomed(z) => format!(" zoomed={}", z.zoomed),
                _ => String::new(),
            };
            trace(&format!(
                "{ms} serial={serial} pdu={} class={class}{zoomed}{}",
                pdu.pdu_name(),
                self.trace_suffix
            ));
        }
        Ok(serial)
    }
}

/// Read capability: [`ReadPdu`]s at any time.
pub struct ReadConn<'a> {
    writer: &'a mut MuxWriter,
}

impl ReadConn<'_> {
    /// Encodes the PDU and returns its serial.
    pub fn send(&mut self, pdu: ReadPdu) -> anyhow::Result<u64> {
        let pdu = match pdu {
            ReadPdu::GetCodecVersion => Pdu::GetCodecVersion(codec::GetCodecVersion {}),
            ReadPdu::ListPanes => Pdu::ListPanes(codec::ListPanes {}),
            ReadPdu::GetLines { pane_id, lines } => Pdu::GetLines(codec::GetLines {
                pane_id: pane_id as usize,
                lines: lines
                    .into_iter()
                    .map(|r| r.start as isize..r.end as isize)
                    .collect(),
            }),
            ReadPdu::GetPaneRenderChanges { pane_id } => {
                Pdu::GetPaneRenderChanges(codec::GetPaneRenderChanges {
                    pane_id: pane_id as usize,
                })
            }
            ReadPdu::GetPaneRenderableDimensions { pane_id } => {
                Pdu::GetPaneRenderableDimensions(codec::GetPaneRenderableDimensions {
                    pane_id: pane_id as usize,
                })
            }
            ReadPdu::GetImageCell {
                pane_id,
                line_idx,
                cell_idx,
                data_hash,
            } => Pdu::GetImageCell(codec::GetImageCell {
                pane_id: pane_id as usize,
                line_idx: line_idx as isize,
                cell_idx,
                data_hash,
            }),
            ReadPdu::Ping => Pdu::Ping(codec::Ping {}),
        };
        self.writer.send(pdu, "read")
    }
}

/// Input capability, open while an [`InputGrant`] is borrowed.
pub struct InputConn<'a> {
    writer: &'a mut MuxWriter,
}

impl InputConn<'_> {
    pub fn send(&mut self, pdu: InputPdu) -> anyhow::Result<u64> {
        let pdu = match pdu {
            InputPdu::SendKeyDown(p) => Pdu::SendKeyDown(p),
            InputPdu::SendPaste(p) => Pdu::SendPaste(p),
            InputPdu::WriteToPane(p) => Pdu::WriteToPane(p),
            InputPdu::Wheel(w) => Pdu::SendMouseEvent(w.into_codec()),
        };
        self.writer.send(pdu, "input")
    }

    /// `SetClientId` (class=input), which the main session sends once, right before its first
    /// input or action PDU (§4.3).
    pub fn send_client_id(&mut self, id: codec::SetClientId) -> anyhow::Result<u64> {
        self.writer.send(Pdu::SetClientId(id), "input")
    }
}

/// Action capability for exactly one message.
pub struct ActionConn<'a> {
    writer: &'a mut MuxWriter,
}

impl ActionConn<'_> {
    pub fn send(self, pdu: ActionPdu) -> anyhow::Result<u64> {
        let pdu = match pdu {
            ActionPdu::SpawnV2(p) => Pdu::SpawnV2(p),
            ActionPdu::SplitPane(p) => Pdu::SplitPane(p),
            ActionPdu::KillPane(p) => Pdu::KillPane(p),
            ActionPdu::TabTitleChanged(p) => Pdu::TabTitleChanged(p),
            ActionPdu::RenameWorkspace(p) => Pdu::RenameWorkspace(p),
            ActionPdu::Unzoom(u) => Pdu::SetPaneZoomed(codec::SetPaneZoomed {
                containing_tab_id: u.tab_id,
                pane_id: u.pane_id,
                zoomed: false,
            }),
        };
        self.writer.send(pdu, "action")
    }

    /// This capability's one action as the zoom of a resize to phone (§10.6):
    /// `wezterm cli zoom-pane --pane-id <pane> --zoom` for `pane` of `tab`. Returns the zoom's
    /// serial and the [`PhoneResizeGrant`] for the one `Resize` of that pane that follows the
    /// zoom's reply. The mux makes the zoomed pane the tab's active pane, so the caller zooms
    /// only the tab's active pane.
    pub fn send_phone_zoom(self, tab: u64, pane: u64) -> anyhow::Result<(u64, PhoneResizeGrant)> {
        let grant = PhoneResizeGrant {
            tab_id: tab as usize,
            pane_id: pane as usize,
        };
        let pdu = Pdu::SetPaneZoomed(codec::SetPaneZoomed {
            containing_tab_id: grant.tab_id,
            pane_id: grant.pane_id,
            zoomed: true,
        });
        let serial = self.writer.send(pdu, "action")?;
        Ok((serial, grant))
    }

    /// `SetClientId` (class=input) ahead of this capability's one action, so a session whose
    /// first grant is an action can send it (§4.3: once, right before the first input or
    /// action PDU).
    pub fn send_client_id(&mut self, id: codec::SetClientId) -> anyhow::Result<u64> {
        self.writer.send(Pdu::SetClientId(id), "input")
    }
}

/// Writer of the short-lived `SetFocusedPane` session behind "Show on desktop" (§4.3): it
/// sends `GetCodecVersion`, then `SetFocusedPane` under an [`ActionGrant`], and nothing else
/// (no `SetClientId`, input, other action or read). Serials start at [`FIRST_SERIAL`]; every
/// PDU is traced with ` session=side`.
pub struct SideWriter {
    writer: MuxWriter,
}

impl SideWriter {
    pub fn new(trace: Option<PduTrace>) -> SideWriter {
        SideWriter {
            writer: MuxWriter::with_trace_suffix(trace, SIDE_TRACE_SUFFIX),
        }
    }

    pub fn get_codec_version(&mut self) -> anyhow::Result<u64> {
        self.writer.read().send(ReadPdu::GetCodecVersion)
    }

    /// Consumes `grant` for this one message (§7.10).
    pub fn set_focused_pane(&mut self, _grant: ActionGrant, pane: u64) -> anyhow::Result<u64> {
        let pdu = Pdu::SetFocusedPane(codec::SetFocusedPane {
            pane_id: pane as usize,
        });
        self.writer.send(pdu, "action")
    }

    pub fn take_output(&mut self) -> Vec<u8> {
        self.writer.take_output()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::frames::parse_header;
    use parking_lot::Mutex;
    use std::sync::Arc;

    #[test]
    fn serials_start_at_first_serial_and_every_pdu_is_traced() {
        let lines = Arc::new(Mutex::new(Vec::<String>::new()));
        let sink = Arc::clone(&lines);
        let mut w = MuxWriter::new(Some(Arc::new(move |l: &str| {
            sink.lock().push(l.to_string())
        })));
        assert_eq!(w.read().send(ReadPdu::GetCodecVersion).unwrap(), 100);
        assert_eq!(w.read().send(ReadPdu::ListPanes).unwrap(), 101);
        assert_eq!(
            w.read()
                .send(ReadPdu::GetLines {
                    pane_id: 3,
                    lines: vec![-5..2]
                })
                .unwrap(),
            102
        );
        let out = w.take_output();
        let h = parse_header(&out).unwrap().unwrap();
        assert_eq!((h.serial, h.ident), (100, 26));
        let lines = lines.lock();
        assert_eq!(lines.len(), 3);
        for (line, (serial, name)) in lines.iter().zip([
            (100, "GetCodecVersion"),
            (101, "ListPanes"),
            (102, "GetLines"),
        ]) {
            let mut parts = line.split(' ');
            assert!(parts.next().unwrap().parse::<u128>().is_ok(), "{line}");
            assert_eq!(
                parts.collect::<Vec<_>>(),
                [
                    &format!("serial={serial}")[..],
                    &format!("pdu={name}"),
                    "class=read"
                ]
            );
        }
    }

    #[test]
    fn read_pdus_encode_to_their_codec_messages() {
        let mut w = MuxWriter::new(None);
        w.read()
            .send(ReadPdu::GetLines {
                pane_id: 9,
                lines: vec![-3..4],
            })
            .unwrap();
        let decoded = Pdu::decode(&w.take_output()[..]).unwrap();
        assert_eq!(decoded.serial, FIRST_SERIAL);
        assert_eq!(
            decoded.pdu,
            Pdu::GetLines(codec::GetLines {
                pane_id: 9,
                lines: vec![-3..4]
            })
        );
    }

    #[test]
    fn a_wheel_notch_is_a_wheel_press_at_its_cell_traced_as_input() {
        use termwiz::input::Modifiers;
        use wezterm_term::input::{MouseButton, MouseEvent, MouseEventKind};
        let lines = Arc::new(Mutex::new(Vec::<String>::new()));
        let sink = Arc::clone(&lines);
        let mut w = MuxWriter::new(Some(Arc::new(move |l: &str| {
            sink.lock().push(l.to_string())
        })));
        let grant = InputGrant::new();
        let shift_ctrl = KeyMods {
            shift: true,
            ctrl: true,
            ..KeyMods::default()
        };
        for (direction, button) in [
            (WheelDirection::Up, MouseButton::WheelUp(1)),
            (WheelDirection::Down, MouseButton::WheelDown(1)),
        ] {
            w.input(&grant)
                .send(InputPdu::Wheel(WheelEvent::new(
                    7, direction, 12, 5, shift_ctrl,
                )))
                .unwrap();
            let decoded = Pdu::decode(&w.take_output()[..]).unwrap();
            assert_eq!(
                decoded.pdu,
                Pdu::SendMouseEvent(codec::SendMouseEvent {
                    pane_id: 7,
                    event: MouseEvent {
                        kind: MouseEventKind::Press,
                        x: 12,
                        y: 5,
                        x_pixel_offset: 0,
                        y_pixel_offset: 0,
                        button,
                        modifiers: Modifiers::SHIFT | Modifiers::CTRL,
                    },
                })
            );
        }
        let lines = lines.lock();
        assert_eq!(lines.len(), 2);
        for line in lines.iter() {
            assert!(line.ends_with(" pdu=SendMouseEvent class=input"), "{line}");
        }
    }
}
