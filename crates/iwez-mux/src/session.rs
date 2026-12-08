//! One mux session: handshake gate, resync, subscriptions and frames (DESIGN §4.3, §4.4, §4.7),
//! inline image data on request (§5), plus the input and actions the embedder queued (§4.3,
//! §6.6, §7.10).

use crate::allowlist::{ActionConn, ActionGrant, MuxWriter, PhoneResizeGrant, ReadPdu};
use crate::frames::ImageCellReply;
use crate::images::{image_from_reply, image_id, ImageIndex, ImageOrigin, MAX_IMAGE_FETCHES};
use crate::input::{phone_size, ActionMessage};
use crate::model::build_model;
use crate::open_url::{self, UrlToOpen, OPEN_URL_VAR};
use crate::reader::{Inbox, Incoming, PushData, PushSlot, ReaderEnd, QUEUE_CAP};
use crate::rows::{encode_row, hash_row, palette, LinkTable};
use crate::{
    ActionOutcome, ActionRequest, Core, DropMode, FrameMemory, MuxClient, QueuedInput, SessionEnd,
    CODEC_VERSION,
};
use codec::{
    GetCodecVersionResponse, GetLinesResponse, ListPanesResponse, Pdu, SerializedImageCell,
    SerializedLines,
};
use iwez_proto as p;
use mux::renderable::{RenderableDimensions, StableCursorPosition};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use termwiz::surface::{CursorShape, CursorVisibility};
use tokio::io::{AsyncWrite, AsyncWriteExt};
use wezterm_term::{Alert, Line, TerminalSize};

/// Tab order and the active tab are never pushed (§4.4).
const LIST_REFRESH: Duration = Duration::from_secs(10);
/// Minimum gap between a failed request and its retry.
const RETRY_AFTER: Duration = Duration::from_secs(2);
const PING_INTERVAL: Duration = Duration::from_secs(15);
/// A session ends when its `Ping` gets no `Pong` within this (§4.6).
pub const PING_TIMEOUT: Duration = Duration::from_secs(10);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);
const INGEST_PERIOD: Duration = Duration::from_secs(1);
/// How long a FULL frame waits for the pane's `SetPalette` before going out without it.
const PALETTE_WAIT: Duration = Duration::from_secs(2);
const IDLE_TICK: Duration = Duration::from_secs(1);
/// Longest flush interval, for a `max_hz` of zero or less.
const MAX_INTERVAL: Duration = Duration::from_secs(10);
/// The failure of an action whose session ended before the mux answered it.
const SESSION_ENDED: &str = "session ended";
/// How long the `Resize` of a resize to phone is held after the zoom's reply, restarted by
/// every `TabResized` push of the tab (§10.6). A desktop GUI showing the tab answers the zoom's
/// re-layout with its own `Resize` of the zoomed pane to the full tab size; sent before it, the
/// phone's size is overwritten (in a spike run, the GUI's 149x61 arrived after
/// the phone's 60x30).
///
/// This is a fixed margin measured against a GUI on the mux's own host, not an observation of
/// the GUI's `Resize`: a `Resize` of a zoomed pane emits no `TabResized`, so the session cannot
/// see it. A slower desktop client (for example one attached through an SSH domain) may still
/// overwrite the phone size after the `Resize`; the [`PHONE_RESIZE_RECHECK`] list shows that
/// within about a second, and the periodic resync otherwise.
const PHONE_RESIZE_QUIET: Duration = Duration::from_millis(500);
/// The longest the `Resize` of a resize to phone is held after the zoom's reply, however often
/// the tab's `TabResized` restarts [`PHONE_RESIZE_QUIET`]; then it goes out (§10.6).
const PHONE_RESIZE_SETTLE_MAX: Duration = Duration::from_secs(3);
/// How long after a resize to phone's result the session lists the panes once more, so an
/// overwrite of the phone size by a desktop client slower than [`PHONE_RESIZE_QUIET`] reaches
/// the model (§10.6); that overwrite emits no push either.
const PHONE_RESIZE_RECHECK: Duration = Duration::from_secs(1);
/// The failure of a resize to phone whose pane was restored before its `Resize` went out.
const RESTORED_BEFORE_RESIZE: &str = "restored before the resize went out";

/// What the client asked for; the session derives its subscription state from it.
#[derive(Debug, Clone, Copy)]
pub(crate) struct SubSpec {
    pub lod: p::Lod,
    pub max_hz: f32,
    /// Changes when the pane is subscribed anew (after an unsubscribe, or for the first time):
    /// the session then restarts the subscription even if it never saw the pane unsubscribed.
    pub generation: u64,
}

fn interval_for(max_hz: f32) -> Duration {
    if max_hz.is_nan() || max_hz <= 0.0 {
        return MAX_INTERVAL;
    }
    Duration::from_secs_f64((1.0 / max_hz as f64).min(MAX_INTERVAL.as_secs_f64()))
}

/// The geometry that decides `layout_epoch` (§5).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Layout {
    pub cols: usize,
    pub rows: usize,
    pub top: i64,
    pub scrollback_top: i64,
}

impl Layout {
    pub fn of(d: &RenderableDimensions) -> Layout {
        Layout {
            cols: d.cols,
            rows: d.viewport_rows,
            top: d.physical_top as i64,
            scrollback_top: d.scrollback_top as i64,
        }
    }

    /// Cached rows of `older` are invalid under `self`: the width or the number of viewport
    /// rows changed, or `physical_top`/`scrollback_top` jumped backwards (stable rows were
    /// renumbered, e.g. the scrollback was erased or the mux restarted). Growing tops are
    /// continuous: the same stable rows keep their content.
    pub fn discontinuous_from(&self, older: &Layout) -> bool {
        self.cols != older.cols
            || self.rows != older.rows
            || self.top < older.top
            || self.scrollback_top < older.scrollback_top
    }

    fn viewport(&self) -> std::ops::Range<i64> {
        self.top..self.top + self.rows as i64
    }
}

enum Pending {
    Codec,
    List,
    Changes { pane: u64 },
    Lines { pane: u64 },
    Scrollback { pane: u64 },
    /// The data of image `id`, which `pane` asked for (§5).
    Image { pane: u64, id: u64 },
    Ping,
    Probe { id: u64, sent: Instant },
    ClientId,
    Input { pane: u64 },
    Action { id: u64 },
    /// The zoom of resize-to-phone action `id` (§10.6): on its `UnitResponse`, `grant` waits
    /// ([`PhoneResizeWait`]) to send the `Resize` of `pane` in `tab_id` to `size`, unless a
    /// restore of that pane went out after the zoom (`restored`): the mux has unzoomed it again,
    /// and the action fails with the grant dropped unused.
    PhoneZoom {
        id: u64,
        tab_id: u64,
        pane: u64,
        grant: PhoneResizeGrant,
        size: TerminalSize,
        restored: bool,
    },
    /// The `Resize` of resize-to-phone action `id`, sent after `pane`'s zoom succeeded.
    PhoneResize { id: u64, pane: u64 },
    /// The unzoom of restore action `id` (§10.6, [`crate::ActionRequest::RestorePaneSize`]).
    PhoneRestore { id: u64 },
}

/// A resize to phone whose zoom the mux answered, holding its `Resize` (§10.6): it goes out
/// once no `TabResized` of `tab_id` arrived for [`PHONE_RESIZE_QUIET`] and every such push has
/// been answered by a `ListPanes`, and at the latest [`PHONE_RESIZE_SETTLE_MAX`] after the zoom's
/// reply. The wait fails, sending nothing, when a restore of `pane` goes out or a list sent after
/// the zoom's reply no longer shows `pane` as `tab_id`'s zoomed pane: a `Resize` of an unzoomed
/// pane rewrites the tab's split sizes, which no unzoom undoes.
struct PhoneResizeWait {
    id: u64,
    tab_id: u64,
    pane: u64,
    grant: PhoneResizeGrant,
    size: TerminalSize,
    zoom_answered_at: Instant,
    /// The later of the zoom's reply and the tab's latest `TabResized` push.
    quiet_from: Instant,
    /// A `ListPanes` went out after the zoom's reply, so every list reply from then on shows the
    /// tab as the zoom left it or later.
    listed_after_reply: bool,
    /// A `TabResized` of `tab_id` arrived after the zoom's reply, and no `ListPanes` went out
    /// after it.
    change_unlisted: bool,
    /// The `ListPanes` in flight went out after such a `TabResized`.
    change_in_flight_list: bool,
}

impl PhoneResizeWait {
    fn due(&self) -> Instant {
        (self.quiet_from + PHONE_RESIZE_QUIET).min(self.settle_limit())
    }

    fn settle_limit(&self) -> Instant {
        self.zoom_answered_at + PHONE_RESIZE_SETTLE_MAX
    }

    /// A `TabResized` of the tab has not yet been answered by a `ListPanes`.
    fn change_unanswered(&self) -> bool {
        self.change_unlisted || self.change_in_flight_list
    }

    /// The `Resize` may go out: the hold is over and every `TabResized` since the zoom's reply
    /// has been answered by a list that kept the wait, or the settle limit is reached.
    fn ready(&self, now: Instant) -> bool {
        now >= self.due() && (!self.change_unanswered() || now >= self.settle_limit())
    }

    /// When [`PhoneResizeWait::ready`] can next turn true without a list reply.
    fn wake_at(&self, now: Instant) -> Instant {
        if now < self.due() {
            self.due()
        } else {
            self.settle_limit()
        }
    }
}

impl Pending {
    fn what(&self) -> String {
        match self {
            Pending::Codec => "GetCodecVersion".into(),
            Pending::List => "ListPanes".into(),
            Pending::Changes { pane } => format!("GetPaneRenderChanges for pane {pane}"),
            Pending::Lines { pane } => format!("GetLines for pane {pane}"),
            Pending::Scrollback { pane } => format!("scrollback GetLines for pane {pane}"),
            Pending::Image { pane, id } => format!("GetImageCell of image {id:016x} for pane {pane}"),
            Pending::Ping => "Ping".into(),
            Pending::Probe { id, .. } => format!("probe {id}"),
            Pending::ClientId => "SetClientId".into(),
            Pending::Input { pane } => format!("input to pane {pane}"),
            Pending::Action { id } | Pending::PhoneRestore { id } => format!("action {id}"),
            Pending::PhoneZoom { id, pane, .. } => format!("zoom of pane {pane} (action {id})"),
            Pending::PhoneResize { id, pane } => format!("resize of pane {pane} (action {id})"),
        }
    }
}

/// `ClientId::epoch`: unix seconds taken once and kept for the process's lifetime, as WezTerm's
/// own clients set it (mux/src/client.rs:10-14).
static PROCESS_EPOCH: LazyLock<u64> = LazyLock::new(|| {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
});
/// `ClientId::id`: one per `SetClientId` this process sends.
static NEXT_CLIENT_ID: AtomicUsize = AtomicUsize::new(0);

fn client_id_error(e: anyhow::Error) -> SessionEnd {
    SessionEnd::Protocol(format!("encoding SetClientId: {e:#}"))
}

/// A pane's place and size in the latest `ListPanes` (§10.6 resize to phone).
struct ListedLayout {
    tab_id: u64,
    is_active: bool,
    is_zoomed: bool,
    size: TerminalSize,
}

/// What the session knows about a pane's screen.
#[derive(Default)]
struct PaneState {
    dims: Option<RenderableDimensions>,
    cursor: Option<StableCursorPosition>,
    mouse_grabbed: bool,
    /// `input_serial` of the latest push, until a frame carries it.
    input_serial: u64,
    /// Viewport lines with the wire sequence number of the frame that carried them, and their
    /// image cells.
    lines: BTreeMap<i64, (u64, Line, Vec<SerializedImageCell>)>,
    palette: Option<p::Palette>,
    changes_requested: bool,
    fetching: bool,
    retry_after: Option<Instant>,
}

/// Stores a line and its image cells unless a newer message already delivered that row.
fn insert_line(
    lines: &mut BTreeMap<i64, (u64, Line, Vec<SerializedImageCell>)>,
    row: i64,
    seq: u64,
    line: Line,
    images: Vec<SerializedImageCell>,
) {
    match lines.get(&row) {
        Some((existing, ..)) if *existing > seq => {}
        _ => {
            lines.insert(row, (seq, line, images));
        }
    }
}

/// The lines of a reply or push, each with the image cells `extract_data` took off its cells.
fn lines_with_images(lines: SerializedLines) -> Vec<(i64, Line, Vec<SerializedImageCell>)> {
    let (lines, images) = lines.extract_data();
    let mut by_row: HashMap<i64, Vec<SerializedImageCell>> = HashMap::new();
    for image in images {
        by_row.entry(image.line_idx as i64).or_default().push(image);
    }
    lines
        .into_iter()
        .map(|(row, line)| {
            let row = row as i64;
            (row, line, by_row.remove(&row).unwrap_or_default())
        })
        .collect()
}

/// The mux's cell size in pixels, as WezTerm divides the pane's pixel size (image paddings are
/// measured in it); `None` when the pane reports no pixel size.
fn cell_pixels(dims: Option<&RenderableDimensions>) -> Option<(f32, f32)> {
    let d = dims?;
    let w = d.pixel_width.checked_div(d.cols)?;
    let h = d.pixel_height.checked_div(d.viewport_rows)?;
    (w > 0 && h > 0).then_some((w as f32, h as f32))
}

/// Encodes `line` (stable row `row` of `pane`) and remembers the cell that showed each of its
/// images, so a request for one can fetch it (§5).
#[allow(clippy::too_many_arguments)]
fn encode_line(
    pane: u64,
    row: i64,
    line: &Line,
    images: &[SerializedImageCell],
    cell_pixels: Option<(f32, f32)>,
    text_only: bool,
    links: &mut LinkTable,
    image_index: &mut ImageIndex,
) -> p::Row {
    if !text_only {
        for image in images {
            image_index.seen(
                image_id(&image.data_hash),
                ImageOrigin {
                    pane,
                    row,
                    col: image.cell_idx,
                    hash: image.data_hash,
                },
            );
        }
    }
    encode_row(row, line, images, cell_pixels, text_only, links)
}

/// Drops cached lines outside the viewport, except rows the subscription has yet to send: they
/// may have scrolled above the viewport since they arrived, and the mux never sends them again.
fn trim_lines(ps: &mut PaneState, sub: Option<&SubState>) {
    let Some(d) = &ps.dims else { return };
    let vp = Layout::of(d).viewport();
    ps.lines
        .retain(|row, _| vp.contains(row) || sub.is_some_and(|s| s.dirty.contains(row)));
}

/// Adds `row` to `ranges`, extending the last range when `row` directly follows it.
fn invalidate_row(ranges: &mut Vec<p::RowRange>, row: i64) {
    match ranges.last_mut() {
        Some(last) if last.end == row => last.end += 1,
        _ => ranges.push(p::RowRange {
            start: row,
            end: row + 1,
        }),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct HeaderKey {
    layout: Layout,
    cursor_x: u16,
    cursor_row: i64,
    cursor_visible: bool,
    cursor_shape: u8,
    mode_bits: u8,
    epoch: u32,
}

struct SubState {
    generation: u64,
    lod: p::Lod,
    interval: Duration,
    dirty: BTreeSet<i64>,
    meta_dirty: bool,
    need_full: bool,
    last_flush: Option<Instant>,
    /// Hash of the row content last sent, per viewport row.
    sent: HashMap<i64, u64>,
    last_header: Option<HeaderKey>,
    palette_sent: bool,
    palette_wait_since: Option<Instant>,
    links: LinkTable,
    invalidations: Vec<p::RowRange>,
    /// Scrollback replies that arrived before the subscription's palette went out.
    held_scrollback: VecDeque<p::PaneFrame>,
}

impl SubState {
    fn new(generation: u64, lod: p::Lod, interval: Duration) -> SubState {
        SubState {
            generation,
            lod,
            interval,
            dirty: BTreeSet::new(),
            meta_dirty: true,
            need_full: true,
            last_flush: None,
            sent: HashMap::new(),
            last_header: None,
            palette_sent: false,
            palette_wait_since: None,
            links: LinkTable::default(),
            invalidations: Vec::new(),
            held_scrollback: VecDeque::new(),
        }
    }

    fn has_work(&self) -> bool {
        self.need_full
            || self.meta_dirty
            || !self.dirty.is_empty()
            || !self.invalidations.is_empty()
    }

    fn force_full(&mut self) {
        self.need_full = true;
        self.sent.clear();
    }
}

fn cursor_shape(shape: CursorShape) -> u8 {
    match shape {
        CursorShape::Default => 0,
        CursorShape::BlinkingBlock => 1,
        CursorShape::SteadyBlock => 2,
        CursorShape::BlinkingUnderline => 3,
        CursorShape::SteadyUnderline => 4,
        CursorShape::BlinkingBar => 5,
        CursorShape::SteadyBar => 6,
    }
}

fn unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as u64)
}

/// `InputSerial` keeps its millisecond value private; read it back through its serde form.
fn input_serial_value(serial: &codec::InputSerial) -> u64 {
    let mut buf = Vec::with_capacity(10);
    if serde::Serialize::serialize(serial, &mut varbincode::Serializer::new(&mut buf)).is_err() {
        return 0;
    }
    let mut r = &buf[..];
    serde::Deserialize::deserialize(&mut varbincode::Deserializer::new(&mut r)).unwrap_or(0)
}

fn map_end(end: ReaderEnd) -> SessionEnd {
    match end {
        ReaderEnd::Eof(why) => SessionEnd::Eof(why),
        ReaderEnd::FellBehind(why) => SessionEnd::FellBehind(why),
        ReaderEnd::Protocol(why) => SessionEnd::Protocol(why),
    }
}

type Step<T = ()> = Result<T, SessionEnd>;

pub(crate) struct Session<'c> {
    client: &'c MuxClient,
    inbox: Arc<Inbox>,
    w: MuxWriter,
    pending: HashMap<u64, Pending>,
    codec_serial: u64,
    handshake_done: bool,
    /// Messages that arrived before the codec check passed; nothing is published before it.
    stash: Vec<(u64, Incoming)>,
    panes: HashMap<u64, PaneState>,
    subs: HashMap<u64, SubState>,
    subs_version: Option<u64>,
    titles: HashMap<u64, String>,
    /// Each pane's tab, focus, zoom and size in the latest `ListPanes`: the precondition and
    /// the cell pixel size of a resize to phone (§10.6).
    listed_panes: HashMap<u64, ListedLayout>,
    /// Resizes to phone waiting for their tab to settle after the zoom (§10.6).
    phone_waits: Vec<PhoneResizeWait>,
    lists_done: u64,
    need_list: bool,
    /// Resize-to-phone and restore actions the mux carried out, whose `Done` waits for a
    /// `ListPanes` sent after their reply: the mux emits no `TabResized` for a resize of a zoomed
    /// pane, so only a fresh list shows the new size, and the embedder sees it no later than the
    /// result (§10.6).
    done_after_next_list: Vec<u64>,
    /// The same, once the `ListPanes` that answers them is in flight.
    done_after_inflight_list: Vec<u64>,
    /// A resize to phone's `Resize` was answered; the `ListPanes` that carries its result
    /// schedules [`Session::phone_recheck_at`].
    recheck_after_next_list: bool,
    /// The same, once that `ListPanes` is in flight.
    recheck_after_inflight_list: bool,
    /// When the session lists the panes once more after a resize to phone's result
    /// ([`PHONE_RESIZE_RECHECK`]).
    phone_recheck_at: Option<Instant>,
    list_inflight: bool,
    last_list: Instant,
    list_retry_after: Instant,
    ping_sent: Option<Instant>,
    last_ping: Instant,
    started: Instant,
    ingest_at: Instant,
    ingest_bytes: u64,
    ingest_pdus: u64,
    now: Instant,
    /// `SetClientId` went out on this session (§4.3: once, before its first input or action).
    client_id_sent: bool,
    /// The client's liveness-hold state at the session's last check ([`MuxClient::liveness_held`]).
    liveness_seen: u64,
    /// The last time the session saw a liveness hold: the Ping deadline counts from no earlier.
    liveness_held_at: Instant,
    /// Images whose `GetImageCell` is in flight ([`MAX_IMAGE_FETCHES`] at most).
    image_fetches: HashSet<u64>,
    /// The client's `bytes_read` at the session's last check.
    bytes_read_seen: u64,
}

impl<'c> Session<'c> {
    pub fn new(client: &'c MuxClient, inbox: Arc<Inbox>) -> Session<'c> {
        let now = Instant::now();
        Session {
            client,
            inbox,
            w: MuxWriter::new(client.trace.clone()),
            pending: HashMap::new(),
            codec_serial: 0,
            handshake_done: false,
            stash: Vec::new(),
            panes: HashMap::new(),
            subs: HashMap::new(),
            subs_version: None,
            titles: HashMap::new(),
            lists_done: 0,
            need_list: false,
            done_after_next_list: Vec::new(),
            done_after_inflight_list: Vec::new(),
            recheck_after_next_list: false,
            recheck_after_inflight_list: false,
            phone_recheck_at: None,
            phone_waits: Vec::new(),
            list_inflight: false,
            last_list: now,
            list_retry_after: now,
            ping_sent: None,
            last_ping: now,
            started: now,
            ingest_at: now,
            ingest_bytes: 0,
            ingest_pdus: 0,
            now,
            client_id_sent: false,
            listed_panes: HashMap::new(),
            liveness_seen: client.liveness.lock().changes,
            liveness_held_at: now,
            image_fetches: HashSet::new(),
            bytes_read_seen: client.stats.bytes_read.load(Ordering::Relaxed),
        }
    }

    pub async fn run<W: AsyncWrite + Unpin>(mut self, mut writer: W) -> SessionEnd {
        // GetCodecVersion first; ListPanes is pipelined but its reply is held until the codec
        // check passes (§4.3).
        if let Err(end) = self.start() {
            return end;
        }
        let mut items = Vec::new();
        let mut deadline = Instant::now();
        loop {
            if let Err(end) = self.write_out(&mut writer).await {
                return end;
            }
            if self.client.control.lock().close {
                return SessionEnd::Closed;
            }
            tokio::select! {
                _ = self.inbox.ready.notified() => {}
                _ = self.client.control_changed.notified() => {}
                _ = tokio::time::sleep_until(deadline.into()) => {}
            }
            deadline = match self.step(&mut items) {
                Ok(d) => d,
                Err(SessionEnd::Eof(_)) if self.client.control.lock().close => {
                    return SessionEnd::Closed
                }
                Err(end) => return end,
            };
        }
    }

    async fn write_out<W: AsyncWrite + Unpin>(&mut self, writer: &mut W) -> Step {
        let out = self.w.pending_output();
        if out.is_empty() {
            return Ok(());
        }
        let n = out.len();
        let write = async {
            writer.write_all(out).await?;
            writer.flush().await
        };
        tokio::pin!(write);
        // A liveness hold keeps a stalled write going; the stall counts again from its end.
        let mut stall_from = tokio::time::Instant::now();
        loop {
            match tokio::time::timeout_at(stall_from + WRITE_TIMEOUT, &mut write).await {
                Ok(Ok(())) => break,
                Ok(Err(e)) => return Err(SessionEnd::Eof(format!("writing to mux: {e}"))),
                Err(_) if self.client.liveness_held(&mut self.liveness_seen) => {
                    stall_from = tokio::time::Instant::now();
                    self.liveness_held_at = self.liveness_held_at.max(Instant::now());
                }
                Err(_) => {
                    return Err(SessionEnd::Eof(format!(
                        "writing to mux: no progress in {WRITE_TIMEOUT:?}"
                    )))
                }
            }
        }
        self.client
            .stats
            .bytes_out
            .fetch_add(n as u64, Ordering::Relaxed);
        self.w.clear_output();
        Ok(())
    }

    fn send(&mut self, pdu: ReadPdu, why: Pending) -> Step<u64> {
        let serial = self
            .w
            .read()
            .send(pdu)
            .map_err(|e| SessionEnd::Protocol(format!("encoding a request: {e:#}")))?;
        self.pending.insert(serial, why);
        Ok(serial)
    }

    /// The `SetClientId` to send, if this session has not sent it: the first input or action
    /// grant of a session sends it once, through that grant's capability, right before its own
    /// PDU, never at the handshake (§4.3).
    fn unsent_client_id(&self) -> Option<codec::SetClientId> {
        if self.client_id_sent {
            return None;
        }
        Some(codec::SetClientId {
            client_id: mux::client::ClientId {
                hostname: self.client.client_hostname.clone(),
                username: self.client.client_username.clone(),
                pid: std::process::id(),
                epoch: *PROCESS_EPOCH,
                id: NEXT_CLIENT_ID.fetch_add(1, Ordering::Relaxed),
                ssh_auth_sock: None,
            },
            is_proxy: false,
        })
    }

    /// One queued input request, under the grant it was queued with. A wheel whose pane released
    /// the mouse since it was queued is dropped unsent (§7.3): on the alternate screen the mux
    /// would turn it into arrow keys (on the primary screen it does nothing).
    fn send_input(&mut self, q: QueuedInput) -> Step {
        if q.req.is_wheel() && !self.panes.get(&q.pane).is_some_and(|ps| ps.mouse_grabbed) {
            return Ok(());
        }
        let client_id = self.unsent_client_id();
        let mut conn = self.w.input(&q.grant);
        if let Some(client_id) = client_id {
            let serial = conn.send_client_id(client_id).map_err(client_id_error)?;
            self.pending.insert(serial, Pending::ClientId);
            self.client_id_sent = true;
        }
        let serial = conn
            .send(q.req.into_pdu(q.pane))
            .map_err(|e| SessionEnd::Protocol(format!("encoding input: {e:#}")))?;
        self.pending.insert(serial, Pending::Input { pane: q.pane });
        Ok(())
    }

    /// One action; its grant is consumed by this one message (§7.10). A resize to phone that
    /// fails its precondition ([`Session::checked_phone_size`]) is refused unsent, before
    /// `SetClientId`. A restore cancels the resizes to phone of its pane that have not sent their
    /// `Resize` ([`Session::cancel_phone_resizes`]).
    fn send_action(&mut self, id: u64, req: ActionRequest, grant: ActionGrant) -> Step {
        let restored = match req {
            ActionRequest::RestorePaneSize { tab_id, pane } => Some((tab_id, pane)),
            _ => None,
        };
        let sent = match req.into_message() {
            ActionMessage::Pdu(pdu) => {
                let why = if restored.is_some() {
                    Pending::PhoneRestore { id }
                } else {
                    Pending::Action { id }
                };
                self.action_conn(grant)?.send(pdu).map(|serial| (serial, why))
            }
            ActionMessage::PhoneZoom {
                tab_id,
                pane,
                cols,
                rows,
            } => {
                let size = match self.checked_phone_size(tab_id, pane, cols, rows) {
                    Ok(size) => size,
                    Err(reason) => {
                        self.with_core(|c| c.outbox.action_result(id, Err(reason)));
                        return Ok(());
                    }
                };
                self.action_conn(grant)?
                    .send_phone_zoom(tab_id, pane)
                    .map(|(serial, grant)| {
                        let why = Pending::PhoneZoom {
                            id,
                            tab_id,
                            pane,
                            grant,
                            size,
                            restored: false,
                        };
                        (serial, why)
                    })
            }
        };
        match sent {
            Ok((serial, why)) => {
                self.pending.insert(serial, why);
                if let Some((tab_id, pane)) = restored {
                    self.cancel_phone_resizes(tab_id, pane);
                }
                Ok(())
            }
            Err(e) => {
                let reason = format!("encoding action {id}: {e:#}");
                self.with_core(|c| c.outbox.action_result(id, Err(reason.clone())));
                Err(SessionEnd::Protocol(reason))
            }
        }
    }

    /// The restore of `pane` in `tab_id` went out: a `Resize` of the pane sent after it would
    /// reach an unzoomed pane. Its held resizes to phone fail with their grants dropped unused,
    /// and a zoom still unanswered fails on its reply (§10.6). The mux ignores the unzoom unless
    /// `pane` is the tab's zoomed pane, so resizes of other panes are left alone.
    fn cancel_phone_resizes(&mut self, tab_id: u64, pane: u64) {
        for why in self.pending.values_mut() {
            if let Pending::PhoneZoom {
                tab_id: t,
                pane: p,
                restored,
                ..
            } = why
            {
                if (*t, *p) == (tab_id, pane) {
                    *restored = true;
                }
            }
        }
        let (cancelled, kept): (Vec<_>, Vec<_>) = std::mem::take(&mut self.phone_waits)
            .into_iter()
            .partition(|w| (w.tab_id, w.pane) == (tab_id, pane));
        self.phone_waits = kept;
        if !cancelled.is_empty() {
            self.with_core(|c| {
                for w in cancelled {
                    let reason = format!("{RESTORED_BEFORE_RESIZE}; pane {pane} was not resized");
                    c.outbox.action_result(w.id, Err(reason));
                }
            });
        }
    }

    /// The action capability of `grant`, with `SetClientId` sent through it first if this
    /// session has not sent it (§4.3).
    fn action_conn(&mut self, grant: ActionGrant) -> Step<ActionConn<'_>> {
        let client_id = self.unsent_client_id();
        let mut conn = self.w.action(grant);
        if let Some(client_id) = client_id {
            let serial = conn.send_client_id(client_id).map_err(client_id_error)?;
            self.pending.insert(serial, Pending::ClientId);
            self.client_id_sent = true;
        }
        Ok(conn)
    }

    /// The `Resize` size of a resize to phone of `pane` in `tab_id` (§10.6), or why it is
    /// refused: the zoom must target the tab's active pane (the mux makes the zoomed pane
    /// active), in a tab with no zoomed pane, as the latest `ListPanes` shows it, and the size
    /// must be non-zero.
    fn checked_phone_size(
        &self,
        tab_id: u64,
        pane: u64,
        cols: u16,
        rows: u16,
    ) -> Result<TerminalSize, String> {
        if cols == 0 || rows == 0 {
            return Err(format!("resize to phone needs a non-zero size, not {cols}x{rows}"));
        }
        let Some(listed) = self.listed_panes.get(&pane) else {
            return Err(format!("pane {pane} is not listed by the mux"));
        };
        if listed.tab_id != tab_id {
            return Err(format!("pane {pane} is in tab {}, not tab {tab_id}", listed.tab_id));
        }
        if !listed.is_active {
            return Err(format!("pane {pane} is not the active pane of tab {tab_id}"));
        }
        if self
            .listed_panes
            .values()
            .any(|l| l.tab_id == tab_id && l.is_zoomed)
        {
            return Err(format!("tab {tab_id} already has a zoomed pane"));
        }
        Ok(phone_size(cols, rows, &listed.size))
    }

    /// The `Resize` of a resize to phone, once its tab settled after the zoom (§10.6).
    fn send_phone_resize(
        &mut self,
        id: u64,
        pane: u64,
        grant: PhoneResizeGrant,
        size: TerminalSize,
    ) -> Step {
        match self.w.phone_resize(grant, size) {
            Ok(serial) => {
                self.pending.insert(serial, Pending::PhoneResize { id, pane });
                Ok(())
            }
            Err(e) => {
                let reason = format!("encoding the resize of action {id}: {e:#}");
                // After the zoom: the pane stays zoomed.
                let result = stays_zoomed(&reason, pane);
                self.with_core(|c| c.outbox.action_result(id, Err(result)));
                Err(SessionEnd::Protocol(reason))
            }
        }
    }

    fn start(&mut self) -> Step {
        self.codec_serial = self.send(ReadPdu::GetCodecVersion, Pending::Codec)?;
        self.send(ReadPdu::ListPanes, Pending::List)?;
        self.list_inflight = true;
        Ok(())
    }

    fn with_core<R>(&self, f: impl FnOnce(&mut Core) -> R) -> R {
        let r = f(&mut self.client.core.lock());
        self.client.events_changed();
        r
    }

    fn warn(&self, message: String) {
        self.with_core(|c| c.outbox.warning(message));
    }

    /// Processes everything received, applies the embedder's requests and does timed work.
    /// Returns the next deadline.
    fn step(&mut self, items: &mut Vec<(u64, Incoming)>) -> Step<Instant> {
        self.now = Instant::now();
        items.clear();
        let ended = self.inbox.drain(items, self.handshake_done);
        if self.handshake_done {
            for (seq, item) in items.drain(..) {
                self.handle(seq, item)?;
            }
        } else {
            self.before_handshake(items)?;
        }
        if let Some(end) = ended {
            return Err(map_end(end));
        }
        self.apply_control()?;
        self.tick()
    }

    fn is_codec_reply(&self, item: &Incoming) -> bool {
        match item {
            Incoming::Pdu(d) => d.serial == self.codec_serial,
            Incoming::Skipped { serial, .. } | Incoming::Image { serial, .. } => {
                *serial == self.codec_serial
            }
            Incoming::Push { .. } => false,
        }
    }

    fn before_handshake(&mut self, items: &mut Vec<(u64, Incoming)>) -> Step {
        let mut codec_reply = None;
        for (seq, item) in items.drain(..) {
            if codec_reply.is_none() && self.is_codec_reply(&item) {
                codec_reply = Some((seq, item));
            } else {
                self.stash.push((seq, item));
            }
        }
        if self.stash.len() > QUEUE_CAP {
            self.client
                .stats
                .fell_behind
                .fetch_add(1, Ordering::Relaxed);
            return Err(SessionEnd::FellBehind(format!(
                "{} messages arrived before the codec reply",
                self.stash.len()
            )));
        }
        let Some((seq, reply)) = codec_reply else {
            return Ok(());
        };
        self.handle(seq, reply)?;
        // The gate passed: everything held back, plus the pushes left coalescing in the inbox,
        // is processed in wire order.
        let mut held = std::mem::take(&mut self.stash);
        self.inbox.drain(&mut held, true);
        held.sort_unstable_by_key(|(seq, _)| *seq);
        for (seq, item) in held {
            self.handle(seq, item)?;
        }
        Ok(())
    }

    fn handle(&mut self, seq: u64, item: Incoming) -> Step {
        match item {
            Incoming::Pdu(d) if d.serial != 0 => match self.pending.remove(&d.serial) {
                Some(why) => self.on_response(seq, why, d.pdu),
                // Not ours, e.g. a reply that `wezterm cli proxy` forwards (G2).
                None => Ok(()),
            },
            Incoming::Pdu(d) => {
                self.on_push(d.pdu);
                Ok(())
            }
            Incoming::Skipped { serial, ident } => match self.pending.remove(&serial) {
                // Too large to hold, or not decodable: its id can never be fetched.
                Some(Pending::Image { pane, id }) => {
                    self.with_core(|c| c.images.refuse(id));
                    self.fail(
                        Pending::Image { pane, id },
                        format!("oversized or undecodable reply (ident {ident})"),
                    )
                }
                Some(why) => self.fail(why, format!("undecodable reply (ident {ident})")),
                None => Ok(()),
            },
            Incoming::Push { pane, slot } => {
                self.on_render(seq, pane, slot);
                Ok(())
            }
            Incoming::Image { serial, reply } => match self.pending.remove(&serial) {
                Some(Pending::Image { pane, id }) => {
                    self.on_image(pane, id, *reply);
                    Ok(())
                }
                Some(why) => self.fail(why, "unexpected reply GetImageCellResponse".into()),
                None => Ok(()),
            },
        }
    }

    fn on_response(&mut self, seq: u64, why: Pending, pdu: Pdu) -> Step {
        if let Pdu::ErrorResponse(e) = &pdu {
            return self.fail(why, e.reason.clone());
        }
        match (why, pdu) {
            (Pending::Codec, Pdu::GetCodecVersionResponse(v)) => self.on_codec(v),
            (Pending::List, Pdu::ListPanesResponse(r)) => {
                self.on_list(r);
                Ok(())
            }
            (Pending::Lines { pane }, Pdu::GetLinesResponse(r)) => {
                self.on_lines(seq, pane, r);
                Ok(())
            }
            (Pending::Scrollback { pane }, Pdu::GetLinesResponse(r)) => {
                self.on_scrollback(pane, r);
                Ok(())
            }
            (Pending::Changes { pane }, Pdu::LivenessResponse(l)) => {
                if !l.is_alive {
                    self.need_list = true;
                }
                let ps = self.panes.entry(pane).or_default();
                if ps.dims.is_none() {
                    // Nothing was pushed for it; ask again later.
                    ps.changes_requested = false;
                    ps.retry_after = Some(self.now + RETRY_AFTER);
                }
                Ok(())
            }
            (Pending::Ping, Pdu::Pong(_)) => {
                self.ping_sent = None;
                Ok(())
            }
            (Pending::Probe { id, sent }, Pdu::Pong(_)) => {
                let rtt_ms = self.now.saturating_duration_since(sent).as_secs_f64() * 1e3;
                self.with_core(|c| c.outbox.probe_reply(id, rtt_ms));
                Ok(())
            }
            // Input replies carry nothing; the pane's changes arrive as pushes.
            (Pending::ClientId | Pending::Input { .. }, Pdu::UnitResponse(_)) => Ok(()),
            (Pending::Action { id }, Pdu::SpawnResponse(r)) => {
                let outcome = ActionOutcome::Spawned {
                    pane: r.pane_id as u64,
                    tab: r.tab_id as u64,
                    window: r.window_id as u64,
                };
                self.with_core(|c| c.outbox.action_result(id, Ok(outcome)));
                Ok(())
            }
            (Pending::Action { id }, Pdu::UnitResponse(_)) => {
                self.with_core(|c| c.outbox.action_result(id, Ok(ActionOutcome::Done)));
                Ok(())
            }
            (Pending::PhoneResize { id, .. }, Pdu::UnitResponse(_)) => {
                self.done_after_next_list.push(id);
                self.recheck_after_next_list = true;
                self.need_list = true;
                Ok(())
            }
            (Pending::PhoneRestore { id }, Pdu::UnitResponse(_)) => {
                self.done_after_next_list.push(id);
                self.need_list = true;
                Ok(())
            }
            // Restored after the zoom went out: the grant is dropped unused.
            (
                Pending::PhoneZoom {
                    id,
                    pane,
                    restored: true,
                    ..
                },
                Pdu::UnitResponse(_),
            ) => {
                let reason = format!("{RESTORED_BEFORE_RESIZE}; pane {pane} was not resized");
                self.with_core(|c| c.outbox.action_result(id, Err(reason)));
                Ok(())
            }
            (
                Pending::PhoneZoom {
                    id,
                    tab_id,
                    pane,
                    grant,
                    size,
                    restored: false,
                },
                Pdu::UnitResponse(_),
            ) => {
                self.phone_waits.push(PhoneResizeWait {
                    id,
                    tab_id,
                    pane,
                    grant,
                    size,
                    zoom_answered_at: self.now,
                    quiet_from: self.now,
                    listed_after_reply: false,
                    change_unlisted: false,
                    change_in_flight_list: false,
                });
                Ok(())
            }
            (why, other) => self.fail(why, format!("unexpected reply {}", other.pdu_name())),
        }
    }

    /// A request got an error reply or an undecodable one: clear its flags and carry on.
    fn fail(&mut self, why: Pending, reason: String) -> Step {
        let what = why.what();
        match why {
            Pending::Codec => return Err(SessionEnd::Protocol(format!("{what} failed: {reason}"))),
            Pending::List => {
                self.list_inflight = false;
                // Their results wait for the retry.
                let waiting = std::mem::take(&mut self.done_after_inflight_list);
                self.done_after_next_list.extend(waiting);
                let recheck = std::mem::take(&mut self.recheck_after_inflight_list);
                self.recheck_after_next_list |= recheck;
                for wait in &mut self.phone_waits {
                    wait.change_unlisted |= std::mem::take(&mut wait.change_in_flight_list);
                }
                self.need_list = true;
                self.list_retry_after = self.now + RETRY_AFTER;
            }
            Pending::Changes { pane } => {
                let ps = self.panes.entry(pane).or_default();
                ps.changes_requested = false;
                ps.retry_after = Some(self.now + RETRY_AFTER);
                self.need_list = true;
            }
            Pending::Lines { pane } => {
                let ps = self.panes.entry(pane).or_default();
                ps.fetching = false;
                ps.retry_after = Some(self.now + RETRY_AFTER);
            }
            Pending::Scrollback { .. } => {}
            // The client asks again for an image it still needs; no warning per image.
            Pending::Image { pane, id } => {
                self.image_fetches.remove(&id);
                let image = p::Image {
                    id,
                    content: p::ImageContent::Unavailable(format!("{what} failed: {reason}")),
                };
                self.with_core(|c| {
                    c.images.fetched(id);
                    c.outbox.image(pane, image)
                });
                return Ok(());
            }
            Pending::Ping => self.ping_sent = None,
            Pending::Probe { id, sent } => {
                // The mux answered, just not with a Pong: the round trip is still real.
                let rtt_ms = self.now.saturating_duration_since(sent).as_secs_f64() * 1e3;
                self.with_core(|c| c.outbox.probe_reply(id, rtt_ms));
            }
            // A warning, e.g. for input to a pane that has gone.
            Pending::ClientId | Pending::Input { .. } => {}
            Pending::Action { id } | Pending::PhoneRestore { id } => {
                // The result carries the reason; no warning besides it.
                self.with_core(|c| c.outbox.action_result(id, Err(reason)));
                return Ok(());
            }
            // The zoom failed: its resize grant is dropped unused, so no `Resize` follows.
            Pending::PhoneZoom { id, .. } => {
                self.with_core(|c| c.outbox.action_result(id, Err(reason)));
                return Ok(());
            }
            Pending::PhoneResize { id, pane } => {
                let reason = stays_zoomed(&reason, pane);
                self.with_core(|c| c.outbox.action_result(id, Err(reason)));
                return Ok(());
            }
        }
        self.warn(format!("{what} failed: {reason}"));
        Ok(())
    }

    fn on_codec(&mut self, v: GetCodecVersionResponse) -> Step {
        if v.codec_vers != CODEC_VERSION {
            return Err(SessionEnd::CodecMismatch {
                server_version: v.codec_vers.min(u32::MAX as usize) as u32,
            });
        }
        self.handshake_done = true;
        self.ingest_at = self.now;
        self.ingest_bytes = self.client.stats.bytes_in.load(Ordering::Relaxed);
        self.ingest_pdus = self.client.stats.pdus_in.load(Ordering::Relaxed);
        self.last_ping = self.now;
        self.inbox.take_pane_bytes();
        let event = crate::Event::Handshake {
            codec: v.codec_vers as u32,
            version: v.version_string,
        };
        // Live before the handshake is published, so an embedder reacting to it can type at
        // once; nothing queued is sent before `apply_control` runs after this.
        self.client.control.lock().live = true;
        self.with_core(|c| c.outbox.handshake(event));
        Ok(())
    }

    fn on_list(&mut self, r: ListPanesResponse) {
        self.list_inflight = false;
        let first = self.lists_done == 0;
        self.lists_done += 1;
        let (model, listed) = build_model(&r);
        let known: HashSet<u64> = listed.iter().map(|l| l.pane_id).collect();
        let max_id = known.iter().copied().max();
        let now = self.now;
        let subscribed: Vec<u64> = self.client.control.lock().subs.keys().copied().collect();
        let (gone, restarted) = self.with_core(|core| {
            let Core {
                outbox, activity, ..
            } = core;
            // §4.7: a mux restart shows as the highest pane id going down between sessions. A
            // closed newest pane looks the same, so a listed pane the client knew whose
            // physical_top did not go backwards (stable rows never do within one pane's life)
            // shows that it is still the same mux.
            let restarted = first
                && match (core.known_panes.iter().copied().max(), max_id) {
                    (Some(old), Some(new)) => {
                        new < old
                            && !listed
                                .iter()
                                .any(|l| activity.continues(l.pane_id, l.physical_top))
                    }
                    (Some(_), None) => true,
                    (None, _) => false,
                };
            if restarted {
                activity.drop_all(outbox);
                for mem in core.frames.values_mut() {
                    mem.epoch = mem.epoch.wrapping_add(1);
                    mem.layout = None;
                }
            }
            // Gone: panes listed before, and subscribed panes this client never listed (e.g.
            // restored from a snapshot) that this list lacks.
            let mut gone: Vec<u64> = core.known_panes.difference(&known).copied().collect();
            gone.extend(
                subscribed
                    .iter()
                    .copied()
                    .filter(|p| !known.contains(p) && !core.known_panes.contains(p)),
            );
            for &pane in &gone {
                outbox.pane_gone(pane);
                activity.forget(pane);
                core.frames.remove(&pane);
            }
            for l in &listed {
                activity.observe(l.pane_id, l.cursor_row, l.physical_top, now, outbox);
            }
            core.known_panes = known;
            if first || model != core.model {
                core.model_generation += 1;
                core.model = model.clone();
                outbox.model(core.model_generation, model);
            }
            (gone, restarted)
        });
        self.listed_panes.clear();
        for l in listed {
            self.listed_panes.insert(
                l.pane_id,
                ListedLayout {
                    tab_id: l.tab_id,
                    is_active: l.is_active,
                    is_zoomed: l.is_zoomed,
                    size: l.size,
                },
            );
            self.titles.insert(l.pane_id, l.title);
        }
        if !gone.is_empty() {
            let mut control = self.client.control.lock();
            for pane in &gone {
                if control.subs.remove(pane).is_some() {
                    control.subs_version += 1;
                }
                control.mouse_grabbed.remove(pane);
            }
            drop(control);
            for pane in &gone {
                self.subs.remove(pane);
                self.panes.remove(pane);
                self.titles.remove(pane);
            }
            self.update_watched();
        }
        if restarted {
            for sub in self.subs.values_mut() {
                sub.force_full();
            }
        }
        // The model above carries the sizes these actions set (§10.6).
        let done = std::mem::take(&mut self.done_after_inflight_list);
        if std::mem::take(&mut self.recheck_after_inflight_list) {
            self.phone_recheck_at = Some(self.now + PHONE_RESIZE_RECHECK);
        }
        let unzoomed = self.unzoomed_phone_waits();
        if !done.is_empty() || !unzoomed.is_empty() {
            self.with_core(|c| {
                for id in done {
                    c.outbox.action_result(id, Ok(ActionOutcome::Done));
                }
                for w in unzoomed {
                    let reason = format!(
                        "pane {} is no longer the zoomed pane of tab {}; it was not resized",
                        w.pane, w.tab_id
                    );
                    c.outbox.action_result(w.id, Err(reason));
                }
            });
        }
    }

    /// Takes the held resizes to phone whose pane the list just applied, sent after their zoom's
    /// reply, no longer shows as its tab's zoomed pane (§10.6): the desktop unzoomed the tab (the
    /// zoom toggle, a split, a pane switch, a closed pane). Their grants are dropped unused. The
    /// `TabResized` pushes of the others' tabs up to that list are answered.
    fn unzoomed_phone_waits(&mut self) -> Vec<PhoneResizeWait> {
        let listed = &self.listed_panes;
        let (unzoomed, kept): (Vec<_>, Vec<_>) = std::mem::take(&mut self.phone_waits)
            .into_iter()
            .partition(|w| {
                w.listed_after_reply
                    && !listed
                        .get(&w.pane)
                        .is_some_and(|l| l.tab_id == w.tab_id && l.is_zoomed)
            });
        self.phone_waits = kept;
        for wait in &mut self.phone_waits {
            wait.change_in_flight_list = false;
        }
        unzoomed
    }

    fn on_lines(&mut self, seq: u64, pane: u64, r: GetLinesResponse) {
        let lines = lines_with_images(r.lines);
        let ps = self.panes.entry(pane).or_default();
        ps.fetching = false;
        let mut rows = Vec::with_capacity(lines.len());
        for (row, line, images) in lines {
            insert_line(&mut ps.lines, row, seq, line, images);
            rows.push(row);
        }
        if let Some(sub) = self.subs.get_mut(&pane) {
            sub.dirty.extend(rows);
        }
        trim_lines(ps, self.subs.get(&pane));
    }

    /// A `GetImageCell` reply: the image goes to the embedder (§5).
    fn on_image(&mut self, pane: u64, id: u64, reply: ImageCellReply) {
        self.image_fetches.remove(&id);
        let (image, refuse) = image_from_reply(id, reply.data);
        self.with_core(|c| {
            c.images.fetched(id);
            if refuse {
                c.images.refuse(id);
            }
            c.outbox.image(pane, image)
        });
    }

    /// Sends `GetImageCell` for requested images whose cell is known, up to
    /// [`MAX_IMAGE_FETCHES`] in flight.
    fn fetch_images(&mut self) -> Step {
        let free = MAX_IMAGE_FETCHES.saturating_sub(self.image_fetches.len());
        if free == 0 {
            return Ok(());
        }
        let fetches = &self.image_fetches;
        let ready = self
            .client
            .core
            .lock()
            .images
            .take_ready(free, |id| fetches.contains(&id));
        for (pane, id, origin) in ready {
            self.send(
                ReadPdu::GetImageCell {
                    pane_id: origin.pane,
                    line_idx: origin.row,
                    cell_idx: origin.col,
                    data_hash: origin.hash,
                },
                Pending::Image { pane, id },
            )?;
            self.image_fetches.insert(id);
        }
        Ok(())
    }

    fn on_scrollback(&mut self, pane: u64, r: GetLinesResponse) {
        let Some(sub) = self.subs.get_mut(&pane) else {
            return;
        };
        let text_only = sub.lod == p::Lod::Thumb;
        let mut lines = lines_with_images(r.lines);
        lines.sort_by_key(|(row, ..)| *row);
        let ps = self.panes.entry(pane).or_default();
        let pixels = cell_pixels(ps.dims.as_ref());
        let mut core = self.client.core.lock();
        let rows: Vec<p::Row> = lines
            .iter()
            .map(|(row, line, images)| {
                encode_line(pane, *row, line, images, pixels, text_only, &mut sub.links, &mut core.images)
            })
            .collect();
        let links = sub.links.take_unsent();
        let flags = p::FRAME_SCROLLBACK | if text_only { p::FRAME_TEXT_ONLY } else { 0 };
        let Core { outbox, frames, .. } = &mut *core;
        let mem = frames.entry(pane).or_default();
        mem.seq = mem.seq.wrapping_add(1);
        let frame = build_frame(pane, ps, mem, flags, vec![], rows);
        outbox.links(pane, links);
        if sub.palette_sent {
            outbox.scrollback(frame);
        } else {
            sub.held_scrollback.push_back(frame);
            if sub.held_scrollback.len() > crate::outbox::SCROLLBACK_PER_PANE {
                sub.held_scrollback.pop_front();
                outbox.warning(format!(
                    "pane {pane}: scrollback reply dropped while waiting for the palette"
                ));
            }
        }
        drop(core);
        self.client.events_changed();
    }

    /// Unsolicited PDUs (serial 0) other than render pushes.
    fn on_push(&mut self, pdu: Pdu) {
        let now = self.now;
        match pdu {
            Pdu::SetPalette(sp) => {
                let pane = sp.pane_id as u64;
                let pal = palette(&sp.palette);
                self.panes.entry(pane).or_default().palette = Some(pal.clone());
                if self.subs.get(&pane).is_some_and(|s| s.palette_sent) {
                    self.with_core(|c| c.outbox.palette(pane, pal));
                }
            }
            Pdu::NotifyAlert(n) => {
                let pane = n.pane_id as u64;
                let ts = unix_ms();
                let client_hostname = &self.client.client_hostname;
                self.with_core(|core| {
                    let Core {
                        activity, outbox, ..
                    } = core;
                    match n.alert {
                        Alert::Bell => activity.bell(pane, ts, now, outbox),
                        Alert::ToastNotification { title, body, .. } => {
                            activity.notification(pane, title, body, ts, now, outbox)
                        }
                        Alert::Progress(progress) => {
                            let progress = match progress {
                                wezterm_term::Progress::None => p::Progress::None,
                                wezterm_term::Progress::Percentage(v) => p::Progress::Percent(v),
                                wezterm_term::Progress::Error(v) => p::Progress::Error(v),
                                wezterm_term::Progress::Indeterminate => p::Progress::Indeterminate,
                            };
                            activity.progress(pane, progress, ts, now, outbox)
                        }
                        Alert::SetUserVar { name, value } if name == OPEN_URL_VAR => {
                            // Anything but an https URL for this client is ignored silently.
                            if let Some(UrlToOpen {
                                url,
                                callback_ports,
                            }) = open_url::decide(&value, client_hostname)
                            {
                                outbox.open_url(p::OpenUrl {
                                    pane,
                                    ts_ms: ts,
                                    url,
                                    callback_ports,
                                });
                            }
                        }
                        _ => {}
                    }
                });
            }
            Pdu::TabResized(t) => {
                self.need_list = true;
                let tab_id = t.tab_id as u64;
                for wait in self.phone_waits.iter_mut().filter(|w| w.tab_id == tab_id) {
                    wait.quiet_from = now;
                    wait.change_unlisted = true;
                }
            }
            Pdu::TabAddedToWindow(_)
            | Pdu::PaneRemoved(_)
            | Pdu::TabTitleChanged(_)
            | Pdu::WindowWorkspaceChanged(_)
            | Pdu::RenameWorkspace(_)
            | Pdu::PaneFocused(_) => self.need_list = true,
            _ => {}
        }
    }

    fn on_render(&mut self, seq: u64, pane: u64, slot: PushSlot) {
        let now = self.now;
        let PushSlot {
            data,
            coalesced,
            max_cursor_row,
            max_top,
            lost_dirty,
        } = slot;
        let (cursor, dims, mouse_grabbed, title, dirty_lines) = match &data {
            PushData::Full(r) => (
                r.cursor_position,
                r.dimensions,
                r.mouse_grabbed,
                &r.title,
                &r.dirty_lines,
            ),
            PushData::Head(h) => (
                h.cursor_position,
                h.dimensions,
                h.mouse_grabbed,
                &h.title,
                &h.dirty_lines,
            ),
        };
        let title_changed = self.titles.get(&pane) != Some(title);
        let title = title.clone();
        let mut invalidations: Vec<p::RowRange> = dirty_lines
            .iter()
            .map(|r| p::RowRange {
                start: r.start as i64,
                end: r.end as i64,
            })
            .collect();
        invalidations.extend(lost_dirty.into_iter().map(|r| p::RowRange {
            start: r.start,
            end: r.end,
        }));
        // The wheel gate (§7.3) reads each pane's latest `mouse_grabbed` from the control state.
        // It is updated before this push's events are queued, so an embedder reacting to them
        // sees the same state; the lock is taken only when the state changes.
        let grab_published = self
            .panes
            .get(&pane)
            .is_some_and(|ps| ps.dims.is_some() && ps.mouse_grabbed == mouse_grabbed);
        if !grab_published {
            let mut c = self.client.control.lock();
            if mouse_grabbed {
                c.mouse_grabbed.insert(pane);
            } else {
                c.mouse_grabbed.remove(&pane);
            }
        }
        let unknown = self.lists_done > 0;
        self.with_core(|core| {
            let Core {
                activity,
                outbox,
                known_panes,
                ..
            } = core;
            activity.observe(pane, max_cursor_row, max_top, now, outbox);
            if title_changed {
                outbox.title(pane, title.clone());
            }
            unknown && !known_panes.contains(&pane)
        })
        .then(|| self.need_list = true);
        if title_changed {
            self.titles.insert(pane, title);
        }

        let ps = self.panes.entry(pane).or_default();
        let layout = Layout::of(&dims);
        if ps
            .dims
            .is_some_and(|old| layout.discontinuous_from(&Layout::of(&old)))
        {
            ps.lines.clear();
            if let Some(sub) = self.subs.get_mut(&pane) {
                // Rows of the old numbering mean nothing now (a new epoch and a FULL frame).
                sub.dirty.clear();
            }
        }
        ps.dims = Some(dims);
        ps.cursor = Some(cursor);
        ps.mouse_grabbed = mouse_grabbed;
        let mut rows = Vec::new();
        let head_only = match data {
            PushData::Full(r) => {
                if let Some(s) = &r.input_serial {
                    ps.input_serial = input_serial_value(s);
                }
                if coalesced {
                    // Rows carried by the replaced pushes are unknown: every older row is stale.
                    ps.lines.clear();
                }
                for (row, line, images) in lines_with_images(r.bonus_lines) {
                    insert_line(&mut ps.lines, row, seq, line, images);
                    rows.push(row);
                }
                false
            }
            PushData::Head(_) => {
                ps.lines.clear();
                true
            }
        };
        if let Some(sub) = self.subs.get_mut(&pane) {
            sub.meta_dirty = true;
            sub.dirty.extend(rows);
            sub.invalidations.extend(invalidations);
            if head_only || coalesced {
                sub.force_full();
            }
        }
        trim_lines(ps, self.subs.get(&pane));
    }

    fn update_watched(&self) {
        self.client.filter.lock().watched = self.subs.keys().copied().collect();
    }

    fn apply_control(&mut self) -> Step {
        if !self.handshake_done {
            return Ok(());
        }
        let (specs, scrollback, probes, resync, input, actions) = {
            let mut c = self.client.control.lock();
            let specs = (self.subs_version != Some(c.subs_version)).then(|| {
                self.subs_version = Some(c.subs_version);
                c.subs.clone()
            });
            c.input_overflowed = false;
            (
                specs,
                std::mem::take(&mut c.scrollback),
                std::mem::take(&mut c.probes),
                std::mem::take(&mut c.resync),
                std::mem::take(&mut c.input),
                std::mem::take(&mut c.actions),
            )
        };
        // Input first, in call order; the grants drain with it.
        for q in input {
            self.send_input(q)?;
        }
        let mut actions = actions.into_iter();
        while let Some((id, req, grant)) = actions.next() {
            if let Err(end) = self.send_action(id, req, grant) {
                self.with_core(|c| {
                    for (id, ..) in actions {
                        c.outbox.action_result(id, Err(SESSION_ENDED.to_owned()));
                    }
                });
                return Err(end);
            }
        }
        let decode_all = self.client.filter.lock().mode == DropMode::DecodeAll;
        if let Some(specs) = specs {
            for (&pane, spec) in &specs {
                let interval = interval_for(spec.max_hz);
                match self.subs.get_mut(&pane) {
                    Some(sub) if sub.generation == spec.generation => {
                        if sub.lod != spec.lod {
                            sub.lod = spec.lod;
                            sub.force_full();
                        }
                        sub.interval = interval;
                    }
                    _ => {
                        let new = SubState::new(spec.generation, spec.lod, interval);
                        if self.subs.insert(pane, new).is_some() {
                            // A restarted subscription: nothing of the old one goes out.
                            self.with_core(|c| c.outbox.purge_subscription(pane));
                        }
                    }
                }
            }
            let removed: Vec<u64> = self
                .subs
                .keys()
                .filter(|p| !specs.contains_key(p))
                .copied()
                .collect();
            for pane in removed {
                self.subs.remove(&pane);
                self.with_core(|c| c.outbox.purge_subscription(pane));
                if !decode_all {
                    // Its pushes are no longer decoded in full: the cache would go stale.
                    if let Some(ps) = self.panes.get_mut(&pane) {
                        ps.lines.clear();
                    }
                }
            }
            self.update_watched();
        }
        if resync {
            self.need_list = true;
        }
        for id in probes {
            self.send(ReadPdu::Ping, Pending::Probe { id, sent: self.now })?;
        }
        for (pane, before_row, count) in scrollback {
            self.request_scrollback(pane, before_row, count)?;
        }
        Ok(())
    }

    fn request_scrollback(&mut self, pane: u64, before_row: i64, count: u16) -> Step {
        if !self.subs.contains_key(&pane) {
            self.warn(format!(
                "scrollback for pane {pane} ignored: not subscribed"
            ));
            return Ok(());
        }
        let mut start = before_row.saturating_sub(count as i64);
        if let Some(d) = self.panes.get(&pane).and_then(|ps| ps.dims) {
            start = start.max(d.scrollback_top as i64);
        }
        if start >= before_row {
            // Nothing above the top of the scrollback: answer with an empty reply.
            self.on_scrollback(
                pane,
                GetLinesResponse {
                    pane_id: pane as usize,
                    lines: Default::default(),
                },
            );
            return Ok(());
        }
        self.send(
            ReadPdu::GetLines {
                pane_id: pane,
                lines: vec![start..before_row],
            },
            Pending::Scrollback { pane },
        )?;
        Ok(())
    }

    /// Requests what a subscription needs for a FULL frame: a first push, or missing rows.
    fn fetch_viewport(&mut self, pane: u64) -> Step {
        let now = self.now;
        let ps = self.panes.entry(pane).or_default();
        if ps.retry_after.is_some_and(|t| t > now) {
            return Ok(());
        }
        let Some(d) = ps.dims else {
            if !ps.changes_requested {
                // A never-pushed pane: the reply push carries the whole viewport (a new
                // session's per-pane snapshot starts empty), followed by its palette.
                ps.changes_requested = true;
                self.send(
                    ReadPdu::GetPaneRenderChanges { pane_id: pane },
                    Pending::Changes { pane },
                )?;
            }
            return Ok(());
        };
        if ps.fetching {
            return Ok(());
        }
        let mut missing = Layout::of(&d)
            .viewport()
            .filter(|r| !ps.lines.contains_key(r));
        let Some(first) = missing.next() else {
            return Ok(());
        };
        let last = missing.next_back().unwrap_or(first);
        ps.fetching = true;
        self.send(
            ReadPdu::GetLines {
                pane_id: pane,
                lines: vec![first..last + 1],
            },
            Pending::Lines { pane },
        )?;
        Ok(())
    }

    fn tick(&mut self) -> Step<Instant> {
        let now = self.now;
        let mut next = now + IDLE_TICK;
        if !self.handshake_done {
            let limit = self.started + HANDSHAKE_TIMEOUT;
            if now >= limit {
                return Err(SessionEnd::Eof(format!(
                    "no GetCodecVersion reply within {HANDSHAKE_TIMEOUT:?}"
                )));
            }
            return Ok(next.min(limit));
        }

        // Resizes to phone whose tab has settled after the zoom (§10.6).
        let (due, waiting): (Vec<_>, Vec<_>) = std::mem::take(&mut self.phone_waits)
            .into_iter()
            .partition(|w| w.ready(now));
        self.phone_waits = waiting;
        for wait in &self.phone_waits {
            next = next.min(wait.wake_at(now));
        }
        let mut due = due.into_iter();
        while let Some(w) = due.next() {
            if let Err(end) = self.send_phone_resize(w.id, w.pane, w.grant, w.size) {
                // Still waiting when the session ends: they fail with the session.
                self.phone_waits.extend(due);
                return Err(end);
            }
        }

        let panes: Vec<u64> = self.subs.keys().copied().collect();
        for pane in panes {
            let sub = &self.subs[&pane];
            if !sub.has_work() {
                continue;
            }
            let due = sub.last_flush.map_or(now, |t| t + sub.interval);
            if due > now {
                next = next.min(due);
                continue;
            }
            self.flush_sub(pane)?;
        }
        self.fetch_images()?;

        let activity_next = self.with_core(|core| {
            let Core {
                activity, outbox, ..
            } = core;
            activity.tick(now, outbox)
        });
        if let Some(t) = activity_next {
            next = next.min(t);
        }

        if now >= self.ingest_at + INGEST_PERIOD {
            self.sample_ingest();
        }
        next = next.min(self.ingest_at + INGEST_PERIOD);

        // One more list after a resize to phone's result (§10.6), a read like any other.
        if let Some(at) = self.phone_recheck_at {
            if now >= at {
                self.phone_recheck_at = None;
                self.need_list = true;
            } else {
                next = next.min(at);
            }
        }
        if !self.list_inflight {
            let refresh_due = self.last_list + LIST_REFRESH;
            if now >= self.list_retry_after && (self.need_list || now >= refresh_due) {
                self.send(ReadPdu::ListPanes, Pending::List)?;
                self.list_inflight = true;
                let answered = std::mem::take(&mut self.done_after_next_list);
                self.done_after_inflight_list.extend(answered);
                let recheck = std::mem::take(&mut self.recheck_after_next_list);
                self.recheck_after_inflight_list = recheck;
                for wait in &mut self.phone_waits {
                    wait.listed_after_reply = true;
                    wait.change_in_flight_list = std::mem::take(&mut wait.change_unlisted);
                }
                self.need_list = false;
                self.last_list = now;
            } else {
                next = next.min(if self.need_list {
                    self.list_retry_after
                } else {
                    refresh_due
                });
            }
        }

        // A liveness hold (other traffic queued ahead of the mux stream) keeps the Ping deadline
        // off; once the hold ends, the deadline counts from the last check that saw it.
        if self.client.liveness_held(&mut self.liveness_seen) {
            self.liveness_held_at = now;
        }
        // An image reply (up to `MAX_IMAGE_BYTES`, §5.1) queued ahead of the Pong can take longer
        // than the Ping timeout on a slow link: while one is in flight, bytes still arriving since
        // the last check restart the deadline like a hold.
        let bytes_read = self.client.stats.bytes_read.load(Ordering::Relaxed);
        if bytes_read != self.bytes_read_seen && !self.image_fetches.is_empty() {
            self.liveness_held_at = now;
        }
        self.bytes_read_seen = bytes_read;
        match self.ping_sent {
            Some(sent) => {
                let limit = sent.max(self.liveness_held_at) + PING_TIMEOUT;
                if now >= limit {
                    return Err(SessionEnd::Eof(format!(
                        "mux did not answer a ping within {PING_TIMEOUT:?}"
                    )));
                }
                next = next.min(limit);
            }
            None if now >= self.last_ping + PING_INTERVAL => {
                self.send(ReadPdu::Ping, Pending::Ping)?;
                self.ping_sent = Some(now);
                self.last_ping = now;
            }
            None => next = next.min(self.last_ping + PING_INTERVAL),
        }
        Ok(next.max(now))
    }

    fn sample_ingest(&mut self) {
        let now = self.now;
        let secs = now.duration_since(self.ingest_at).as_secs_f64().max(1e-3);
        let stats = &self.client.stats;
        let bytes = stats.bytes_in.load(Ordering::Relaxed);
        let pdus = stats.pdus_in.load(Ordering::Relaxed);
        let mut per_pane: Vec<(u64, u64)> = self.inbox.take_pane_bytes().into_iter().collect();
        per_pane.sort_unstable_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
        let sample = p::IngestSample {
            bytes_per_s: bytes.saturating_sub(self.ingest_bytes) as f64 / secs,
            messages_per_s: pdus.saturating_sub(self.ingest_pdus) as f64 / secs,
            top_panes: per_pane
                .into_iter()
                .take(5)
                .map(|(pane, b)| p::IngestPane {
                    pane,
                    bytes_per_s: b as f64 / secs,
                })
                .collect(),
        };
        (self.ingest_at, self.ingest_bytes, self.ingest_pdus) = (now, bytes, pdus);
        let skips = self.inbox.take_skips();
        self.with_core(|c| {
            c.outbox.ingest(sample);
            for (ident, n) in skips {
                c.outbox
                    .warning(format!("skipped {n} undecodable frames (ident {ident})"));
            }
        });
    }

    fn flush_sub(&mut self, pane: u64) -> Step {
        let now = self.now;
        let ready = self
            .panes
            .get(&pane)
            .and_then(|ps| Some((ps.dims?, ps.cursor?)));
        let Some((dims, _)) = ready else {
            return self.fetch_viewport(pane);
        };
        let layout = Layout::of(&dims);
        let vp = layout.viewport();
        // Every frame needs the whole viewport, not only FULL ones: rows can go missing without
        // a new epoch. Leaving the alternate screen, whose stable rows start at 0, looks like a
        // continuous jump forward to the primary screen's rows, which the mux does not resend.
        let incomplete = vp.clone().any(|r| !self.panes[&pane].lines.contains_key(&r));
        if incomplete {
            self.fetch_viewport(pane)?;
        }

        let Session {
            panes,
            subs,
            client,
            ..
        } = self;
        let ps = panes.get_mut(&pane).expect("checked above");
        let sub = subs.get_mut(&pane).expect("flush_sub for a subscription");
        let mut core = client.core.lock();
        let Core {
            outbox,
            frames,
            images: image_index,
            ..
        } = &mut *core;
        let mem = frames.entry(pane).or_default();
        if mem
            .layout
            .is_some_and(|old| layout.discontinuous_from(&old))
        {
            mem.epoch = mem.epoch.wrapping_add(1);
            sub.force_full();
        }
        mem.layout = Some(layout);

        if sub.need_full && incomplete {
            return Ok(());
        }
        if sub.need_full && !sub.palette_sent {
            match &ps.palette {
                Some(pal) => outbox.palette(pane, pal.clone()),
                None => {
                    let since = *sub.palette_wait_since.get_or_insert(now);
                    if now < since + PALETTE_WAIT {
                        return Ok(());
                    }
                    outbox.warning(format!(
                        "pane {pane}: no palette from the mux; frames use default colors"
                    ));
                }
            }
            sub.palette_sent = true;
            while let Some(frame) = sub.held_scrollback.pop_front() {
                outbox.scrollback(frame);
            }
        }

        let full = sub.need_full;
        let text_only = sub.lod == p::Lod::Thumb;
        // Dirty rows above the viewport scrolled out before this flush and the mux never sends
        // them again: they go out too, and those whose content the session lost (coalesced or
        // head-only pushes) are invalidated, so the client never keeps an older version.
        let mut want: Vec<i64> = Vec::new();
        for &r in sub.dirty.range(layout.scrollback_top.min(vp.start)..vp.start) {
            if ps.lines.contains_key(&r) {
                want.push(r);
            } else {
                invalidate_row(&mut sub.invalidations, r);
            }
        }
        if full {
            want.extend(vp.clone());
        } else {
            want.extend(sub.dirty.range(vp.clone()));
        }
        let mut rows = Vec::with_capacity(want.len());
        let pixels = cell_pixels(ps.dims.as_ref());
        for r in want {
            let Some((_, line, images)) = ps.lines.get(&r) else {
                continue;
            };
            let row = encode_line(pane, r, line, images, pixels, text_only, &mut sub.links, image_index);
            let h = hash_row(&row);
            if !full && sub.sent.get(&r) == Some(&h) {
                // Unchanged content, e.g. the cursor row the mux resends with every push.
                continue;
            }
            sub.sent.insert(r, h);
            rows.push(row);
        }
        sub.sent.retain(|r, _| vp.contains(r));
        let links = sub.links.take_unsent();
        let mut invalidations = std::mem::take(&mut sub.invalidations);
        if sub.last_header.is_none() && layout.scrollback_top < vp.start {
            // The subscription's first frame. The client may still hold rows above the viewport
            // from an earlier subscription or session, which can have changed unseen since (a
            // FULL frame keeps them, DESIGN §5): none of them is valid any more.
            invalidations.insert(
                0,
                p::RowRange {
                    start: layout.scrollback_top,
                    end: vp.start,
                },
            );
        }
        sub.need_full = false;
        sub.meta_dirty = false;
        sub.dirty.clear();

        let flags =
            if full { p::FRAME_FULL } else { 0 } | if text_only { p::FRAME_TEXT_ONLY } else { 0 };
        let probe = build_frame(pane, ps, mem, flags, vec![], vec![]);
        let header = HeaderKey {
            layout,
            cursor_x: probe.cursor_x,
            cursor_row: probe.cursor_row,
            cursor_visible: probe.cursor_visible,
            cursor_shape: probe.cursor_shape,
            mode_bits: probe.mode_bits,
            epoch: probe.layout_epoch,
        };
        if rows.is_empty()
            && !full
            && invalidations.is_empty()
            && ps.input_serial == 0
            && sub.last_header == Some(header)
        {
            return Ok(());
        }
        outbox.links(pane, links);
        mem.seq = mem.seq.wrapping_add(1);
        let frame = p::PaneFrame {
            seq: mem.seq,
            invalidations,
            rows_data: rows,
            ..probe
        };
        ps.input_serial = 0;
        sub.last_header = Some(header);
        sub.last_flush = Some(now);
        outbox.frame(frame);
        drop(core);
        client.events_changed();
        Ok(())
    }
}

/// However the session ends (returned or dropped): input and actions stop being accepted
/// ([`crate::Control::live`]), queued input is discarded, the panes' `mouse_grabbed` states are
/// forgotten (the next session learns them from its own pushes), every action the mux carried
/// out whose result waited for a `ListPanes` reports `Done`, and every action that has not been
/// answered, sent or still queued, fails with [`SESSION_ENDED`], in id order. A resize to phone
/// whose zoom went out adds that its pane stays zoomed (§10.6): the mux may have zoomed it, and
/// only a restore unzooms it; the mux ignores that restore if the pane is not zoomed.
impl Drop for Session<'_> {
    fn drop(&mut self) {
        let queued = {
            let mut c = self.client.control.lock();
            c.live = false;
            c.input.clear();
            c.mouse_grabbed.clear();
            c.input_overflowed = false;
            std::mem::take(&mut c.actions)
        };
        // (action id, the pane a resize to phone may have left zoomed)
        let mut ended: Vec<(u64, Option<u64>)> = self
            .pending
            .values()
            .filter_map(|p| match p {
                Pending::Action { id } | Pending::PhoneRestore { id } => Some((*id, None)),
                Pending::PhoneZoom { id, pane, .. } | Pending::PhoneResize { id, pane } => {
                    Some((*id, Some(*pane)))
                }
                _ => None,
            })
            .collect();
        // Carried out by the mux, only their list is missing.
        let mut done: Vec<u64> = self.done_after_inflight_list.drain(..).collect();
        done.append(&mut self.done_after_next_list);
        done.sort_unstable();
        ended.extend(self.phone_waits.iter().map(|w| (w.id, Some(w.pane))));
        ended.sort_unstable_by_key(|(id, _)| *id);
        ended.extend(queued.into_iter().map(|(id, ..)| (id, None)));
        if !ended.is_empty() || !done.is_empty() {
            self.with_core(|c| {
                for id in done {
                    c.outbox.action_result(id, Ok(ActionOutcome::Done));
                }
                for (id, zoomed) in ended {
                    let reason = match zoomed {
                        Some(pane) => stays_zoomed(SESSION_ENDED, pane),
                        None => SESSION_ENDED.to_owned(),
                    };
                    c.outbox.action_result(id, Err(reason));
                }
            });
        }
    }
}

/// The failure of a resize to phone after its zoom went out: the pane may stay zoomed, and the
/// embedder keeps offering the restore when the text says "stays zoomed" (§10.6).
fn stays_zoomed(reason: &str, pane: u64) -> String {
    format!("{reason} (pane {pane} stays zoomed; restoring its size unzooms it)")
}

fn build_frame(
    pane: u64,
    ps: &PaneState,
    mem: &FrameMemory,
    flags: u8,
    invalidations: Vec<p::RowRange>,
    rows: Vec<p::Row>,
) -> p::PaneFrame {
    let dims = ps.dims.unwrap_or_default();
    let cursor = ps.cursor.unwrap_or_default();
    let mut mode_bits = 0;
    if ps.mouse_grabbed {
        mode_bits |= p::MODE_MOUSE_GRABBED;
    }
    if dims.reverse_video {
        mode_bits |= p::MODE_REVERSE_VIDEO;
    }
    p::PaneFrame {
        pane,
        seq: mem.seq,
        flags,
        cols: dims.cols.min(u16::MAX as usize) as u16,
        rows: dims.viewport_rows.min(u16::MAX as usize) as u16,
        top: dims.physical_top as i64,
        cursor_x: cursor.x.min(u16::MAX as usize) as u16,
        cursor_row: cursor.y as i64,
        cursor_visible: cursor.visibility == CursorVisibility::Visible,
        cursor_shape: cursor_shape(cursor.shape),
        mode_bits,
        layout_epoch: mem.epoch,
        scrollback_top: dims.scrollback_top as i64,
        input_serial: ps.input_serial,
        invalidations,
        rows_data: rows,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::tests::{entry, list};
    use crate::{ClientConfig, Event};
    use codec::{DecodedPdu, GetPaneRenderChangesResponse, LivenessResponse, SetPalette};
    use wezterm_term::color::ColorPalette;

    fn pdu(serial: u64, pdu: Pdu) -> Incoming {
        Incoming::Pdu(Box::new(DecodedPdu { serial, pdu }))
    }

    fn codec_reply(codec_vers: usize) -> Pdu {
        Pdu::GetCodecVersionResponse(GetCodecVersionResponse {
            codec_vers,
            version_string: "20260101-test".into(),
            executable_path: "/x".into(),
            config_file_path: None,
        })
    }

    fn events(client: &MuxClient) -> Vec<Event> {
        std::iter::from_fn(|| client.try_next_event()).collect()
    }

    fn frames(events: &[Event]) -> Vec<p::PaneFrame> {
        events
            .iter()
            .filter_map(|e| {
                if let Event::Frame { bytes, .. } = e {
                    Some(p::PaneFrame::decode(bytes).unwrap())
                } else {
                    None
                }
            })
            .collect()
    }

    fn line(text: &str) -> Line {
        Line::from_text(text, &Default::default(), 0, None)
    }

    /// A decoded render push of `pane` with a `rows`-row viewport at `top`.
    fn push(
        pane: usize,
        top: isize,
        rows: usize,
        cols: usize,
        lines: &[(isize, &str)],
        cursor_row: isize,
    ) -> PushSlot {
        let lines: Vec<(isize, Line)> = lines.iter().map(|(r, t)| (*r, line(t))).collect();
        let resp = GetPaneRenderChangesResponse {
            pane_id: pane,
            mouse_grabbed: false,
            cursor_position: StableCursorPosition {
                y: cursor_row,
                visibility: CursorVisibility::Visible,
                ..Default::default()
            },
            dimensions: RenderableDimensions {
                cols,
                viewport_rows: rows,
                physical_top: top,
                ..Default::default()
            },
            dirty_lines: vec![],
            title: "t0".into(),
            working_dir: None,
            bonus_lines: lines.into(),
            input_serial: None,
            seqno: 0,
        };
        PushSlot {
            data: PushData::Full(Box::new(resp)),
            coalesced: false,
            max_cursor_row: cursor_row as i64,
            max_top: top as i64,
            lost_dirty: vec![],
        }
    }

    fn set_palette(pane: usize) -> Pdu {
        Pdu::SetPalette(SetPalette {
            pane_id: pane,
            palette: ColorPalette::default(),
        })
    }

    struct Harness<'c> {
        s: Session<'c>,
        seq: u64,
    }

    impl<'c> Harness<'c> {
        fn new(client: &'c MuxClient) -> Harness<'c> {
            let mut s = Session::new(client, Arc::new(Inbox::new(QUEUE_CAP)));
            s.start().unwrap();
            Harness { s, seq: 0 }
        }

        fn pending(&self, want: fn(&Pending) -> bool) -> Option<u64> {
            self.s
                .pending
                .iter()
                .find(|(_, p)| want(p))
                .map(|(serial, _)| *serial)
        }

        fn feed(&mut self, item: Incoming) -> Step {
            self.seq += 1;
            self.s.handle(self.seq, item)
        }

        /// Codec check passes and the first ListPanes lists `tabs`.
        fn live(client: &'c MuxClient, tabs: Vec<Vec<mux::tab::PaneEntry>>) -> Harness<'c> {
            let mut h = Harness::new(client);
            let list_serial = h.pending(|p| matches!(p, Pending::List)).unwrap();
            let mut items = vec![
                (1, pdu(list_serial, Pdu::ListPanesResponse(list(tabs)))),
                (2, pdu(h.s.codec_serial, codec_reply(CODEC_VERSION))),
            ];
            h.seq = 2;
            h.s.before_handshake(&mut items).unwrap();
            h
        }

        fn advance(&mut self, by: Duration) {
            self.s.now += by;
        }

        fn subscribe(&mut self, client: &MuxClient, pane: u64, lod: p::Lod, max_hz: f32) {
            client.subscribe(pane, lod, max_hz);
            self.s.apply_control().unwrap();
        }
    }

    #[test]
    fn codec_mismatch_publishes_nothing() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::new(&client);
        let list_serial = h.pending(|p| matches!(p, Pending::List)).unwrap();
        let mut items = vec![
            (
                1,
                pdu(
                    list_serial,
                    Pdu::ListPanesResponse(list(vec![vec![entry(0, 0, 0, "w")]])),
                ),
            ),
            (2, pdu(h.s.codec_serial, codec_reply(CODEC_VERSION + 1))),
        ];
        assert_eq!(
            h.s.before_handshake(&mut items),
            Err(SessionEnd::CodecMismatch {
                server_version: CODEC_VERSION as u32 + 1
            })
        );
        assert!(events(&client).is_empty());
    }

    #[test]
    fn first_serial_is_the_codec_request() {
        let client = MuxClient::new(ClientConfig::default());
        let h = Harness::new(&client);
        assert_eq!(h.s.codec_serial, crate::FIRST_SERIAL);
        assert_eq!(
            h.pending(|p| matches!(p, Pending::List)),
            Some(crate::FIRST_SERIAL + 1)
        );
    }

    #[test]
    fn list_held_until_handshake_then_handshake_comes_first() {
        let client = MuxClient::new(ClientConfig::default());
        let _h = Harness::live(&client, vec![vec![entry(0, 0, 3, "w")]]);
        let ev = events(&client);
        assert!(matches!(ev[0], Event::Handshake { codec, .. } if codec as usize == CODEC_VERSION));
        let Event::Model {
            generation: 1,
            workspaces,
        } = &ev[1]
        else {
            panic!("{ev:?}")
        };
        assert_eq!(workspaces[0].tabs[0].panes[0].pane_id, 3);
    }

    #[test]
    fn empty_mux_still_publishes_the_first_model_and_later_only_changes() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![]);
        let ev = events(&client);
        assert_eq!(
            ev[1],
            Event::Model {
                generation: 1,
                workspaces: vec![]
            }
        );

        let serial = h.s.send(ReadPdu::ListPanes, Pending::List).unwrap();
        h.feed(pdu(serial, Pdu::ListPanesResponse(list(vec![]))))
            .unwrap();
        assert!(
            events(&client).is_empty(),
            "unchanged model is not republished"
        );

        let serial = h.s.send(ReadPdu::ListPanes, Pending::List).unwrap();
        h.feed(pdu(
            serial,
            Pdu::ListPanesResponse(list(vec![vec![entry(0, 0, 1, "w")]])),
        ))
        .unwrap();
        assert!(matches!(
            events(&client)[..],
            [Event::Model { generation: 2, .. }]
        ));
    }

    #[test]
    fn removed_panes_are_reported_gone() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(
            &client,
            vec![vec![entry(0, 0, 1, "w"), entry(0, 0, 2, "w")]],
        );
        events(&client);
        let serial = h.s.send(ReadPdu::ListPanes, Pending::List).unwrap();
        h.feed(pdu(
            serial,
            Pdu::ListPanesResponse(list(vec![vec![entry(0, 0, 1, "w")]])),
        ))
        .unwrap();
        let ev = events(&client);
        assert!(ev.contains(&Event::PaneGone { pane: 2 }), "{ev:?}");
    }

    #[test]
    fn topology_pushes_and_unknown_panes_trigger_resync() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        assert!(!h.s.need_list);
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 0, 2, 10, &[], 0),
        })
        .unwrap();
        assert!(!h.s.need_list, "known pane");
        h.feed(Incoming::Push {
            pane: 9,
            slot: push(9, 0, 2, 10, &[], 0),
        })
        .unwrap();
        assert!(h.s.need_list, "unknown pane");
        h.s.need_list = false;
        h.feed(pdu(0, Pdu::TabResized(codec::TabResized { tab_id: 0 })))
            .unwrap();
        assert!(h.s.need_list);
    }

    #[test]
    fn periodic_resync_every_ten_seconds() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![]);
        h.s.list_inflight = false;
        h.s.tick().unwrap();
        assert!(h.pending(|p| matches!(p, Pending::List)).is_none());
        h.advance(LIST_REFRESH);
        h.s.tick().unwrap();
        assert!(h.pending(|p| matches!(p, Pending::List)).is_some());
    }

    #[test]
    fn undecodable_reply_fails_the_pending_request_and_clears_its_flag() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        h.subscribe(&client, 1, p::Lod::Full, 30.0);
        // Pushed head-only earlier: the subscription fetches the viewport with GetLines.
        let mut slot = push(1, 0, 3, 10, &[], 0);
        let PushData::Full(r) = slot.data else {
            unreachable!()
        };
        slot.data = PushData::Head(crate::frames::RenderHead {
            pane_id: 1,
            mouse_grabbed: false,
            cursor_position: r.cursor_position,
            dimensions: r.dimensions,
            dirty_lines: vec![],
            title: "t0".into(),
        });
        h.feed(Incoming::Push { pane: 1, slot }).unwrap();
        h.s.tick().unwrap();
        let serial = h
            .pending(|p| matches!(p, Pending::Lines { pane: 1 }))
            .expect("GetLines sent");
        assert!(h.s.panes[&1].fetching);
        h.feed(Incoming::Skipped { serial, ident: 23 }).unwrap();
        assert!(!h.s.panes[&1].fetching);
        assert!(h.pending(|p| matches!(p, Pending::Lines { .. })).is_none());
        let ev = events(&client);
        assert!(ev.iter().any(|e| matches!(e, Event::Warning(w) if w == "GetLines for pane 1 failed: undecodable reply (ident 23)")), "{ev:?}");
        // The retry waits, then asks again.
        h.s.tick().unwrap();
        assert!(h.pending(|p| matches!(p, Pending::Lines { .. })).is_none());
        h.advance(RETRY_AFTER);
        h.s.tick().unwrap();
        assert!(h.pending(|p| matches!(p, Pending::Lines { .. })).is_some());
    }

    #[test]
    fn undecodable_codec_reply_ends_the_session() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::new(&client);
        let mut items = vec![(
            1,
            Incoming::Skipped {
                serial: h.s.codec_serial,
                ident: 27,
            },
        )];
        assert!(matches!(
            h.s.before_handshake(&mut items),
            Err(SessionEnd::Protocol(_))
        ));
    }

    /// Subscribes pane 1 (3×10 viewport at `top` 0) and delivers its first FULL frame.
    fn subscribed(client: &MuxClient, lod: p::Lod, max_hz: f32) -> Harness<'_> {
        let mut h = Harness::live(client, vec![vec![entry(0, 0, 1, "w")]]);
        h.subscribe(client, 1, lod, max_hz);
        h.s.tick().unwrap();
        let serial = h
            .pending(|p| matches!(p, Pending::Changes { pane: 1 }))
            .expect("never-pushed pane: GetPaneRenderChanges");
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 0, 3, 10, &[(0, "a"), (1, "b"), (2, "c")], 2),
        })
        .unwrap();
        h.feed(pdu(0, set_palette(1))).unwrap();
        h.feed(pdu(
            serial,
            Pdu::LivenessResponse(LivenessResponse {
                pane_id: 1,
                is_alive: true,
            }),
        ))
        .unwrap();
        h.s.tick().unwrap();
        h
    }

    #[test]
    fn first_frame_is_full_after_the_palette() {
        let client = MuxClient::new(ClientConfig::default());
        let _h = subscribed(&client, p::Lod::Full, 30.0);
        let ev = events(&client);
        let palette_at = ev
            .iter()
            .position(|e| matches!(e, Event::Palette { pane: 1, .. }))
            .expect("palette");
        let frame_at = ev
            .iter()
            .position(|e| matches!(e, Event::Frame { pane: 1, .. }))
            .expect("frame");
        assert!(palette_at < frame_at, "{ev:?}");
        let f = &frames(&ev)[0];
        assert_eq!(f.flags, p::FRAME_FULL);
        assert_eq!(
            f.rows_data
                .iter()
                .map(|r| r.text.as_str())
                .collect::<Vec<_>>(),
            ["a", "b", "c"]
        );
        assert_eq!((f.cols, f.rows, f.top, f.cursor_row), (10, 3, 0, 2));
    }

    #[test]
    fn full_frame_waits_for_the_palette() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        h.subscribe(&client, 1, p::Lod::Full, 30.0);
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 0, 1, 10, &[(0, "a")], 0),
        })
        .unwrap();
        h.s.tick().unwrap();
        assert!(frames(&events(&client)).is_empty());
        h.feed(pdu(0, set_palette(1))).unwrap();
        h.s.tick().unwrap();
        let ev = events(&client);
        assert!(
            matches!(ev[..], [Event::Palette { .. }, Event::Frame { .. }]),
            "{ev:?}"
        );
    }

    #[test]
    fn thumbnails_are_text_only() {
        let client = MuxClient::new(ClientConfig::default());
        let _h = subscribed(&client, p::Lod::Thumb, 2.0);
        let f = &frames(&events(&client))[0];
        assert_eq!(f.flags, p::FRAME_FULL | p::FRAME_TEXT_ONLY);
    }

    #[test]
    fn deltas_carry_only_changed_rows() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = subscribed(&client, p::Lod::Full, 1000.0);
        events(&client);
        // The mux always resends the cursor row; unchanged content is deduplicated away.
        h.advance(Duration::from_millis(10));
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 0, 3, 10, &[(2, "c")], 2),
        })
        .unwrap();
        h.s.tick().unwrap();
        assert!(frames(&events(&client)).is_empty());
        h.advance(Duration::from_millis(10));
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 0, 3, 10, &[(1, "B"), (2, "c")], 2),
        })
        .unwrap();
        h.s.tick().unwrap();
        let f = &frames(&events(&client))[0];
        assert_eq!(f.flags, 0);
        assert_eq!(
            f.rows_data
                .iter()
                .map(|r| (r.row, r.text.as_str()))
                .collect::<Vec<_>>(),
            [(1, "B")]
        );
    }

    #[test]
    fn flush_is_leading_edge_then_capped_by_max_hz() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = subscribed(&client, p::Lod::Full, 1.0);
        assert_eq!(frames(&events(&client)).len(), 1, "leading edge: at once");
        let first = h.s.now;
        h.advance(Duration::from_millis(100));
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 0, 3, 10, &[(0, "x")], 2),
        })
        .unwrap();
        let next = h.s.tick().unwrap();
        assert!(frames(&events(&client)).is_empty());
        assert_eq!(next, first + Duration::from_secs(1));
        h.s.now = next;
        h.s.tick().unwrap();
        assert_eq!(frames(&events(&client))[0].rows_data[0].text, "x");
    }

    #[test]
    fn coalesced_pushes_force_a_full_frame_with_refetched_rows() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = subscribed(&client, p::Lod::Full, 1000.0);
        events(&client);
        h.advance(Duration::from_millis(10));
        let mut slot = push(1, 0, 3, 10, &[(2, "z")], 2);
        slot.coalesced = true;
        h.feed(Incoming::Push { pane: 1, slot }).unwrap();
        h.s.tick().unwrap();
        assert!(
            frames(&events(&client)).is_empty(),
            "waits for the rows the lost pushes carried"
        );
        let serial = h
            .pending(|p| matches!(p, Pending::Lines { pane: 1 }))
            .expect("GetLines for missing rows");
        let lines: codec::SerializedLines = vec![(0isize, line("p")), (1, line("q"))].into();
        h.feed(pdu(
            serial,
            Pdu::GetLinesResponse(GetLinesResponse { pane_id: 1, lines }),
        ))
        .unwrap();
        h.s.tick().unwrap();
        let f = &frames(&events(&client))[0];
        assert_eq!(f.flags, p::FRAME_FULL);
        assert_eq!(
            f.rows_data
                .iter()
                .map(|r| r.text.as_str())
                .collect::<Vec<_>>(),
            ["p", "q", "z"]
        );
    }

    #[test]
    fn an_older_reply_never_overwrites_a_newer_push() {
        let mut lines = BTreeMap::new();
        insert_line(&mut lines, 5, 10, line("push"), vec![]);
        insert_line(&mut lines, 5, 7, line("older reply"), vec![]);
        assert_eq!(
            encode_row(5, &lines[&5].1, &[], None, true, &mut LinkTable::default()).text,
            "push"
        );
        insert_line(&mut lines, 5, 11, line("newer"), vec![]);
        assert_eq!(
            encode_row(5, &lines[&5].1, &[], None, true, &mut LinkTable::default()).text,
            "newer"
        );
    }

    #[test]
    fn layout_epoch_bumps_on_resize_and_backward_jumps_only() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = subscribed(&client, p::Lod::Full, 1000.0);
        assert_eq!(frames(&events(&client))[0].layout_epoch, 0);

        // Scrolling (physical_top grows): same epoch, a delta.
        h.advance(Duration::from_millis(10));
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 1, 3, 10, &[(3, "d")], 3),
        })
        .unwrap();
        h.s.tick().unwrap();
        let f = &frames(&events(&client))[0];
        assert_eq!((f.layout_epoch, f.flags, f.top), (0, 0, 1));

        // Resize: a new epoch and a FULL frame.
        h.advance(Duration::from_millis(10));
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 1, 3, 12, &[(1, "b"), (2, "c"), (3, "d")], 3),
        })
        .unwrap();
        h.s.tick().unwrap();
        let f = &frames(&events(&client))[0];
        assert_eq!((f.layout_epoch, f.flags, f.cols), (1, p::FRAME_FULL, 12));

        // physical_top jumps backwards: another epoch.
        h.advance(Duration::from_millis(10));
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 0, 3, 12, &[(0, "0"), (1, "1"), (2, "2")], 2),
        })
        .unwrap();
        h.s.tick().unwrap();
        let f = &frames(&events(&client))[0];
        assert_eq!((f.layout_epoch, f.flags), (2, p::FRAME_FULL));
    }

    #[test]
    fn layout_discontinuity_rules() {
        let base = Layout {
            cols: 80,
            rows: 24,
            top: 100,
            scrollback_top: 0,
        };
        assert!(!Layout {
            top: 5000,
            scrollback_top: 3000,
            ..base
        }
        .discontinuous_from(&base));
        assert!(Layout { cols: 81, ..base }.discontinuous_from(&base));
        assert!(Layout { rows: 23, ..base }.discontinuous_from(&base));
        assert!(Layout { top: 99, ..base }.discontinuous_from(&base));
        let later = Layout {
            scrollback_top: 10,
            ..base
        };
        assert!(base.discontinuous_from(&later));
    }

    #[test]
    fn subscriptions_are_reissued_full_with_palette_on_a_new_session() {
        let client = MuxClient::new(ClientConfig::default());
        drop(subscribed(&client, p::Lod::Full, 30.0));
        events(&client);
        let _h = subscribed(&client, p::Lod::Full, 30.0);
        let ev = events(&client);
        assert!(matches!(ev[0], Event::Handshake { .. }));
        assert!(ev
            .iter()
            .any(|e| matches!(e, Event::Palette { pane: 1, .. })));
        let f = &frames(&ev)[0];
        assert_eq!(f.flags, p::FRAME_FULL);
        assert!(f.seq > 1, "seq continues across sessions");
    }

    #[test]
    fn scrollback_is_clipped_and_answered_as_a_scrollback_frame() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = subscribed(&client, p::Lod::Full, 30.0);
        events(&client);
        h.s.panes
            .get_mut(&1)
            .unwrap()
            .dims
            .as_mut()
            .unwrap()
            .scrollback_top = -2;
        h.s.w.clear_output();
        client.scrollback(1, 0, 50);
        h.s.apply_control().unwrap();
        let serial = h
            .pending(|p| matches!(p, Pending::Scrollback { pane: 1 }))
            .unwrap();
        let request = Pdu::decode(h.s.w.pending_output()).unwrap();
        assert_eq!(request.serial, serial);
        assert_eq!(
            request.pdu,
            Pdu::GetLines(codec::GetLines {
                pane_id: 1,
                lines: vec![-2..0]
            })
        );
        let lines: codec::SerializedLines =
            vec![(-2isize, line("old")), (-1, line("older"))].into();
        h.feed(pdu(
            serial,
            Pdu::GetLinesResponse(GetLinesResponse { pane_id: 1, lines }),
        ))
        .unwrap();
        let f = &frames(&events(&client))[0];
        assert_eq!(f.flags, p::FRAME_SCROLLBACK);
        assert_eq!(
            f.rows_data.iter().map(|r| r.row).collect::<Vec<_>>(),
            [-2, -1]
        );

        // Nothing above the top: an empty reply without asking the mux.
        client.scrollback(1, -2, 10);
        h.s.apply_control().unwrap();
        assert!(h
            .pending(|p| matches!(p, Pending::Scrollback { .. }))
            .is_none());
        let f = &frames(&events(&client))[0];
        assert!(f.flags & p::FRAME_SCROLLBACK != 0 && f.rows_data.is_empty());
    }

    #[test]
    fn titles_from_pushes_are_events_but_not_new_output() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        events(&client);
        for title in ["⠋ build", "⠙ build", "⠹ build"] {
            let mut slot = push(1, 0, 3, 10, &[], 0);
            let PushData::Full(r) = &mut slot.data else {
                unreachable!()
            };
            r.title = title.into();
            h.feed(Incoming::Push { pane: 1, slot }).unwrap();
        }
        let ev = events(&client);
        assert_eq!(
            ev,
            vec![Event::Title {
                pane: 1,
                title: "⠹ build".into()
            }]
        );
    }

    #[test]
    fn alerts_mark_the_pane_and_reach_the_ring() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        events(&client);
        let toast = wezterm_term::Alert::ToastNotification {
            title: None,
            body: "done".into(),
            focus: false,
        };
        h.feed(pdu(
            0,
            Pdu::NotifyAlert(codec::NotifyAlert {
                pane_id: 1,
                alert: toast,
            }),
        ))
        .unwrap();
        let ev = events(&client);
        assert!(
            ev.iter().any(
                |e| matches!(e, Event::Activity(a) if a.notification.as_deref() == Some("done"))
            ),
            "{ev:?}"
        );
        assert!(ev
            .iter()
            .any(|e| matches!(e, Event::Alert(a) if a.pane == 1)));
    }

    #[test]
    fn mux_restart_drops_marks_on_the_next_session() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(
            &client,
            vec![vec![entry(0, 0, 4, "w"), entry(0, 0, 7, "w")]],
        );
        h.feed(pdu(
            0,
            Pdu::NotifyAlert(codec::NotifyAlert {
                pane_id: 4,
                alert: wezterm_term::Alert::Bell,
            }),
        ))
        .unwrap();
        drop(h);
        events(&client);

        // Same mux: highest id unchanged, marks kept.
        drop(Harness::live(
            &client,
            vec![vec![entry(0, 0, 4, "w"), entry(0, 0, 7, "w")]],
        ));
        assert!(!events(&client).contains(&Event::MarksDropped));

        // Restarted mux: ids start over.
        drop(Harness::live(&client, vec![vec![entry(0, 0, 0, "w")]]));
        let ev = events(&client);
        assert!(ev.contains(&Event::MarksDropped), "{ev:?}");
        assert!(ev.contains(&Event::PaneGone { pane: 7 }));
    }

    #[test]
    fn ingest_samples_rates_and_top_panes() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![]);
        events(&client);
        client.stats.bytes_in.fetch_add(3000, Ordering::Relaxed);
        client.stats.pdus_in.fetch_add(30, Ordering::Relaxed);
        for pane in 0..7u64 {
            let bytes = 100 * (pane as usize + 1);
            h.s.inbox
                .put_push(pane, push(pane as usize, 0, 1, 1, &[], 0).data, bytes);
        }
        h.s.inbox.count_skip(58);
        h.s.inbox.count_skip(58);
        h.advance(Duration::from_secs(2));
        h.s.tick().unwrap();
        let ev = events(&client);
        let sample = ev
            .iter()
            .find_map(|e| {
                if let Event::Ingest(s) = e {
                    Some(s)
                } else {
                    None
                }
            })
            .expect("ingest");
        assert_eq!(sample.bytes_per_s, 1500.0);
        assert_eq!(sample.messages_per_s, 15.0);
        assert_eq!(
            sample.top_panes.iter().map(|p| p.pane).collect::<Vec<_>>(),
            [6, 5, 4, 3, 2]
        );
        assert_eq!(sample.top_panes[0].bytes_per_s, 350.0);
        assert!(ev.contains(&Event::Warning(
            "skipped 2 undecodable frames (ident 58)".into()
        )));
    }

    #[test]
    fn ping_timeout_ends_the_session() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![]);
        h.advance(PING_INTERVAL);
        h.s.tick().unwrap();
        assert!(h.pending(|p| matches!(p, Pending::Ping)).is_some());
        h.advance(PING_TIMEOUT);
        assert!(matches!(h.s.tick(), Err(SessionEnd::Eof(_))));
    }

    /// The serials of the `GetImageCell`s in flight, with the image each fetches.
    fn image_fetches(h: &Harness) -> Vec<(u64, u64)> {
        let mut fetches: Vec<(u64, u64)> = h
            .s
            .pending
            .iter()
            .filter_map(|(serial, p)| match p {
                Pending::Image { id, .. } => Some((*serial, *id)),
                _ => None,
            })
            .collect();
        fetches.sort_unstable();
        fetches
    }

    #[test]
    fn an_image_asked_for_again_while_it_is_fetched_is_fetched_once_and_a_refused_one_never() {
        use crate::frames::{ImageDataReply, ImagePayload};
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        events(&client);
        let hash = [5u8; 32];
        let id = image_id(&hash);
        let origin = ImageOrigin {
            pane: 1,
            row: 3,
            col: 0,
            hash,
        };
        client.core.lock().images.seen(id, origin);
        client.request_image(1, id);
        h.s.apply_control().unwrap();
        h.s.tick().unwrap();
        let fetches = image_fetches(&h);
        assert_eq!(fetches.len(), 1);
        let (serial, _) = fetches[0];

        // The app asks again before the reply arrives (its retry interval passed).
        client.request_image(1, id);
        h.s.apply_control().unwrap();
        h.s.tick().unwrap();
        assert_eq!(image_fetches(&h).len(), 1, "no second fetch while one is in flight");
        let reply = ImageCellReply::new(Some(ImageDataReply {
            data: ImagePayload::EncodedFile(vec![1, 2, 3]),
            hash,
        }));
        h.feed(Incoming::Image {
            serial,
            reply: Box::new(reply),
        })
        .unwrap();
        h.s.tick().unwrap();
        assert!(image_fetches(&h).is_empty(), "the reply answered both requests");
        assert!(events(&client).contains(&Event::Image {
            pane: 1,
            image: p::Image {
                id,
                content: p::ImageContent::Encoded(vec![1, 2, 3])
            }
        }));

        // A reply that does not decode (or is too large) refuses the id: no fetch again.
        client.request_image(1, id);
        h.s.apply_control().unwrap();
        h.s.tick().unwrap();
        let (serial, _) = image_fetches(&h)[0];
        h.feed(Incoming::Skipped { serial, ident: 47 }).unwrap();
        events(&client);
        client.request_image(1, id);
        h.s.apply_control().unwrap();
        h.s.tick().unwrap();
        assert!(image_fetches(&h).is_empty());
        assert!(events(&client).iter().any(|e| matches!(
            e,
            Event::Image { pane: 1, image: p::Image { id: got, content: p::ImageContent::Unavailable(_) } }
                if *got == id
        )));
    }

    #[test]
    fn bytes_of_an_image_reply_in_flight_keep_an_unanswered_ping_from_ending_the_session() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![]);
        h.advance(PING_INTERVAL);
        h.s.tick().unwrap();
        assert!(h.pending(|p| matches!(p, Pending::Ping)).is_some());
        let arrive = |n| client.stats.bytes_read.fetch_add(n, Ordering::Relaxed);

        // Without an image in flight, arriving bytes do not stand in for the Pong.
        arrive(1000);
        h.advance(PING_TIMEOUT - Duration::from_secs(1));
        h.s.tick().unwrap();

        h.s.image_fetches.insert(7);
        arrive(64 << 10);
        h.advance(Duration::from_secs(2));
        h.s.tick().expect("an image reply is still arriving");
        h.advance(PING_TIMEOUT - Duration::from_secs(1));
        arrive(64 << 10);
        h.s.tick().expect("more of it arrived");
        // The reply stalls: the deadline counts from the last check that saw bytes.
        h.advance(PING_TIMEOUT - Duration::from_millis(1));
        h.s.tick().expect("not a full Ping timeout since bytes last arrived");
        h.advance(Duration::from_millis(1));
        assert!(matches!(h.s.tick(), Err(SessionEnd::Eof(_))));
    }

    #[test]
    fn a_liveness_hold_keeps_an_unanswered_ping_from_ending_the_session() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![]);
        let hold = client.hold_liveness();
        h.advance(PING_INTERVAL);
        h.s.tick().unwrap();
        assert!(h.pending(|p| matches!(p, Pending::Ping)).is_some());
        h.advance(PING_TIMEOUT * 3);
        h.s.tick().expect("held: the Ping deadline is off");
        drop(hold);
        // The deadline counts from the first check after the hold ended.
        h.advance(Duration::from_secs(1));
        h.s.tick().unwrap();
        h.advance(PING_TIMEOUT - Duration::from_millis(1));
        h.s.tick().expect("not a full Ping timeout since the hold ended");
        h.advance(Duration::from_millis(1));
        assert!(matches!(h.s.tick(), Err(SessionEnd::Eof(_))));
    }

    #[test]
    fn a_liveness_hold_between_two_checks_still_restarts_the_ping_deadline() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![]);
        h.advance(PING_INTERVAL);
        h.s.tick().unwrap();
        h.advance(PING_TIMEOUT - Duration::from_secs(1));
        h.s.tick().unwrap();
        // Taken and released before the session looks again.
        drop(client.hold_liveness());
        h.advance(Duration::from_secs(2));
        h.s.tick().expect("the hold restarted the deadline");
        h.advance(PING_TIMEOUT);
        assert!(matches!(h.s.tick(), Err(SessionEnd::Eof(_))));
    }

    #[tokio::test(start_paused = true)]
    async fn a_liveness_hold_keeps_a_stalled_write_from_ending_the_session() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![]);
        h.s.send(ReadPdu::Ping, Pending::Ping).unwrap();
        // Its peer never reads, so a write makes no progress after the first byte.
        let (mut writer, _peer) = tokio::io::duplex(1);
        let hold = client.hold_liveness();
        let released_after = WRITE_TIMEOUT * 5 / 2;
        let started = tokio::time::Instant::now();
        let release = async {
            tokio::time::sleep(released_after).await;
            drop(hold);
        };
        let write = async {
            let end = h.s.write_out(&mut writer).await;
            (end, started.elapsed())
        };
        let ((end, ended_after), ()) = tokio::join!(write, release);
        assert!(
            matches!(&end, Err(SessionEnd::Eof(why)) if why.contains("no progress")),
            "{end:?}"
        );
        // Not while held; then one full write timeout from a check after the release.
        assert!(
            ended_after >= released_after + WRITE_TIMEOUT
                && ended_after <= released_after + 2 * WRITE_TIMEOUT,
            "ended after {ended_after:?}"
        );
    }

    /// The names of the input PDUs written since the last call.
    fn input_sent(h: &mut Harness) -> Vec<&'static str> {
        let out = h.s.w.take_output();
        let mut cursor = std::io::Cursor::new(&out[..]);
        let mut names = vec![];
        while (cursor.position() as usize) < out.len() {
            let name = Pdu::decode(&mut cursor).unwrap().pdu.pdu_name();
            if matches!(name, "SetClientId" | "SendKeyDown" | "SendMouseEvent") {
                names.push(name);
            }
        }
        names
    }

    #[test]
    fn render_pushes_full_or_head_only_open_and_close_the_wheel_gate_for_their_session() {
        use crate::frames::RenderHead;
        use crate::{InputRequest, KeyMods, WheelDirection};
        let client = MuxClient::new(ClientConfig::default());
        let wheel = || InputRequest::Wheel {
            direction: WheelDirection::Up,
            column: 1,
            row: 1,
            mods: KeyMods::default(),
        };
        let head = |mouse_grabbed: bool| PushSlot {
            data: PushData::Head(RenderHead {
                pane_id: 1,
                mouse_grabbed,
                cursor_position: StableCursorPosition::default(),
                dimensions: RenderableDimensions {
                    cols: 80,
                    viewport_rows: 24,
                    ..Default::default()
                },
                dirty_lines: vec![],
                title: "t0".into(),
            }),
            coalesced: false,
            max_cursor_row: 0,
            max_top: 0,
            lost_dirty: vec![],
        };
        let mut h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        client.arm_input(1);
        assert!(!client.send_input(1, wheel()), "nothing pushed yet");

        let mut grabbed = push(1, 0, 24, 80, &[], 0);
        let PushData::Full(r) = &mut grabbed.data else {
            unreachable!()
        };
        r.mouse_grabbed = true;
        h.feed(Incoming::Push {
            pane: 1,
            slot: grabbed,
        })
        .unwrap();
        assert!(client.send_input(1, wheel()), "a full push grabbed the mouse");

        h.feed(Incoming::Push {
            pane: 1,
            slot: head(false),
        })
        .unwrap();
        assert!(!client.send_input(1, wheel()), "a head-only push released it");
        h.s.apply_control().unwrap();
        assert_eq!(
            input_sent(&mut h),
            Vec::<&str>::new(),
            "the wheel queued while grabbed is dropped unsent, with no SetClientId"
        );
        h.feed(Incoming::Push {
            pane: 1,
            slot: head(true),
        })
        .unwrap();
        assert!(client.send_input(1, wheel()), "a head-only push grabbed it again");
        h.s.apply_control().unwrap();
        assert_eq!(input_sent(&mut h), ["SetClientId", "SendMouseEvent"]);

        drop(h);
        let mut h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        assert!(
            !client.send_input(1, wheel()),
            "a new session knows nothing until the pane pushes"
        );
        h.feed(Incoming::Push {
            pane: 1,
            slot: head(true),
        })
        .unwrap();
        assert!(client.send_input(1, wheel()));
    }

    fn row_texts(f: &p::PaneFrame) -> Vec<(i64, &str)> {
        f.rows_data.iter().map(|r| (r.row, r.text.as_str())).collect()
    }

    fn invalidated(f: &p::PaneFrame, row: i64) -> bool {
        f.invalidations.iter().any(|r| r.contains(row))
    }

    #[test]
    fn rows_that_scroll_above_the_viewport_before_a_flush_are_sent() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = subscribed(&client, p::Lod::Full, 1.0);
        events(&client);
        let first = h.s.now;
        // Row 2 is finished and rows 3 and 4 are written; all three scroll past before the flush.
        h.advance(Duration::from_millis(10));
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 2, 3, 10, &[(2, "c done"), (3, "d"), (4, "e")], 4),
        })
        .unwrap();
        h.advance(Duration::from_millis(10));
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 5, 3, 10, &[(5, "f"), (6, "g"), (7, "h")], 7),
        })
        .unwrap();
        h.s.tick().unwrap();
        assert!(frames(&events(&client)).is_empty(), "not due yet");
        h.s.now = first + Duration::from_secs(1);
        h.s.tick().unwrap();
        let f = &frames(&events(&client))[0];
        assert_eq!(f.flags, 0);
        assert_eq!(
            row_texts(f),
            [
                (2, "c done"),
                (3, "d"),
                (4, "e"),
                (5, "f"),
                (6, "g"),
                (7, "h")
            ]
        );
        assert!(f.invalidations.is_empty(), "{:?}", f.invalidations);
    }

    #[test]
    fn rows_lost_before_a_flush_are_invalidated() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = subscribed(&client, p::Lod::Full, 1.0);
        events(&client);
        let first = h.s.now;
        h.advance(Duration::from_millis(10));
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 2, 3, 10, &[(2, "c done"), (3, "d"), (4, "e")], 4),
        })
        .unwrap();
        // Pushes were coalesced: the session no longer has the content of rows 2..5.
        h.advance(Duration::from_millis(10));
        let mut slot = push(1, 5, 3, 10, &[(7, "h")], 7);
        slot.coalesced = true;
        h.feed(Incoming::Push { pane: 1, slot }).unwrap();
        h.s.now = first + Duration::from_secs(1);
        h.s.tick().unwrap();
        let serial = h
            .pending(|p| matches!(p, Pending::Lines { pane: 1 }))
            .expect("GetLines for the missing viewport rows");
        let lines: codec::SerializedLines = vec![(5isize, line("f")), (6, line("g"))].into();
        h.feed(pdu(
            serial,
            Pdu::GetLinesResponse(GetLinesResponse { pane_id: 1, lines }),
        ))
        .unwrap();
        h.s.tick().unwrap();
        let f = &frames(&events(&client))[0];
        assert_eq!(f.flags, p::FRAME_FULL);
        assert_eq!(row_texts(f), [(5, "f"), (6, "g"), (7, "h")]);
        for row in 2..5 {
            assert!(invalidated(f, row), "row {row}: {:?}", f.invalidations);
        }
    }

    #[test]
    fn a_new_sessions_first_full_frame_invalidates_the_rows_above_its_viewport() {
        let client = MuxClient::new(ClientConfig::default());
        client.subscribe(1, p::Lod::Full, 30.0);
        let mut h = Harness::new(&client);
        let list_serial = h.pending(|p| matches!(p, Pending::List)).unwrap();
        // The mux's first push of a connection lists every scrollback row as dirty; it arrives
        // together with the codec reply, before the session has applied its subscriptions.
        let mut slot = push(1, 5, 3, 10, &[(5, "f"), (6, "g"), (7, "h")], 7);
        let PushData::Full(r) = &mut slot.data else {
            unreachable!()
        };
        r.dirty_lines = vec![0..5];
        let mut items = vec![
            (
                1,
                pdu(
                    list_serial,
                    Pdu::ListPanesResponse(list(vec![vec![entry(0, 0, 1, "w")]])),
                ),
            ),
            (2, Incoming::Push { pane: 1, slot }),
            (3, pdu(0, set_palette(1))),
            (4, pdu(h.s.codec_serial, codec_reply(CODEC_VERSION))),
        ];
        h.seq = 4;
        h.s.before_handshake(&mut items).unwrap();
        h.s.apply_control().unwrap();
        h.s.tick().unwrap();
        let f = &frames(&events(&client))[0];
        assert_eq!(f.flags, p::FRAME_FULL);
        for row in 0..5 {
            assert!(invalidated(f, row), "row {row}: {:?}", f.invalidations);
        }
    }

    #[test]
    fn leaving_the_alternate_screen_sends_the_whole_viewport() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        h.subscribe(&client, 1, p::Lod::Full, 1000.0);
        h.s.tick().unwrap();
        let serial = h
            .pending(|p| matches!(p, Pending::Changes { pane: 1 }))
            .unwrap();
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 200, 3, 10, &[(200, "p0"), (201, "p1"), (202, "$ vim")], 202),
        })
        .unwrap();
        h.feed(pdu(0, set_palette(1))).unwrap();
        h.feed(pdu(
            serial,
            Pdu::LivenessResponse(LivenessResponse {
                pane_id: 1,
                is_alive: true,
            }),
        ))
        .unwrap();
        h.s.tick().unwrap();
        assert_eq!(frames(&events(&client))[0].layout_epoch, 0);

        // vim enters the alternate screen, whose stable rows start again at 0: a new epoch.
        h.advance(Duration::from_millis(10));
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 0, 3, 10, &[(0, "~"), (1, "~"), (2, "vim")], 0),
        })
        .unwrap();
        h.s.tick().unwrap();
        let f = &frames(&events(&client))[0];
        assert_eq!((f.layout_epoch, f.flags), (1, p::FRAME_FULL));

        // vim exits. The mux marks the primary screen's first rows dirty, not its viewport, and
        // pushes only the cursor row.
        h.advance(Duration::from_millis(10));
        let mut slot = push(1, 200, 3, 10, &[(202, "$ vim")], 202);
        let PushData::Full(r) = &mut slot.data else {
            unreachable!()
        };
        r.dirty_lines = vec![0..3];
        h.feed(Incoming::Push { pane: 1, slot }).unwrap();
        h.s.tick().unwrap();
        let mut got: BTreeMap<i64, String> = BTreeMap::new();
        let mut take = |client: &MuxClient| {
            for f in frames(&events(client)) {
                for r in &f.rows_data {
                    got.insert(r.row, r.text.clone());
                }
            }
        };
        take(&client);
        if let Some(serial) = h.pending(|p| matches!(p, Pending::Lines { pane: 1 })) {
            let lines: codec::SerializedLines =
                vec![(200isize, line("p0")), (201, line("p1"))].into();
            h.feed(pdu(
                serial,
                Pdu::GetLinesResponse(GetLinesResponse { pane_id: 1, lines }),
            ))
            .unwrap();
            h.advance(Duration::from_millis(10));
            h.s.tick().unwrap();
            take(&client);
        }
        assert_eq!(
            (200..203)
                .map(|r| got.get(&r).map(String::as_str))
                .collect::<Vec<_>>(),
            [Some("p0"), Some("p1"), Some("$ vim")]
        );
    }

    #[test]
    fn the_first_frames_invalidation_survives_a_newer_full_frame_before_delivery() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        h.subscribe(&client, 1, p::Lod::Full, 1000.0);
        h.s.tick().unwrap();
        let serial = h
            .pending(|p| matches!(p, Pending::Changes { pane: 1 }))
            .unwrap();
        h.feed(Incoming::Push {
            pane: 1,
            slot: push(1, 5, 3, 10, &[(5, "f"), (6, "g"), (7, "h")], 7),
        })
        .unwrap();
        h.feed(pdu(0, set_palette(1))).unwrap();
        h.feed(pdu(
            serial,
            Pdu::LivenessResponse(LivenessResponse {
                pane_id: 1,
                is_alive: true,
            }),
        ))
        .unwrap();
        h.s.tick().unwrap();
        // The consumer has not taken the first FULL frame when a LOD change forces another.
        h.advance(Duration::from_millis(10));
        h.subscribe(&client, 1, p::Lod::Thumb, 1000.0);
        h.s.tick().unwrap();
        let fs = frames(&events(&client));
        assert_eq!(fs.len(), 1, "merged into one undelivered frame");
        assert!(fs[0].flags & p::FRAME_FULL != 0);
        for row in 0..5 {
            assert!(invalidated(&fs[0], row), "row {row}: {:?}", fs[0].invalidations);
        }
    }

    /// A `ListPanes` entry of pane `id` whose `physical_top` is `top`.
    fn entry_at(id: usize, top: isize) -> mux::tab::PaneEntry {
        let mut e = entry(0, 0, id, "w");
        e.physical_top = top;
        e
    }

    #[test]
    fn closing_the_newest_pane_while_away_is_not_a_mux_restart() {
        let client = MuxClient::new(ClientConfig::default());
        drop(Harness::live(
            &client,
            vec![vec![entry_at(4, 120), entry_at(7, 0)]],
        ));
        events(&client);
        // Pane 7, the highest id, closed between sessions; pane 4 kept its rows and grew.
        drop(Harness::live(&client, vec![vec![entry_at(4, 130)]]));
        let ev = events(&client);
        assert!(!ev.contains(&Event::MarksDropped), "{ev:?}");
        assert!(ev.contains(&Event::PaneGone { pane: 7 }), "{ev:?}");
    }

    #[test]
    fn a_lower_highest_id_with_no_pane_that_kept_its_rows_is_a_mux_restart() {
        // Tops of 0 on both sides say nothing about continuity.
        let client = MuxClient::new(ClientConfig::default());
        drop(Harness::live(
            &client,
            vec![vec![entry_at(0, 0), entry_at(1, 0), entry_at(2, 0)]],
        ));
        events(&client);
        drop(Harness::live(&client, vec![vec![entry_at(0, 0), entry_at(1, 0)]]));
        assert!(events(&client).contains(&Event::MarksDropped));

        // A known pane whose top went backwards is a new pane.
        let client = MuxClient::new(ClientConfig::default());
        drop(Harness::live(
            &client,
            vec![vec![entry_at(0, 500), entry_at(1, 0), entry_at(2, 0)]],
        ));
        events(&client);
        drop(Harness::live(&client, vec![vec![entry_at(0, 3), entry_at(1, 0)]]));
        assert!(events(&client).contains(&Event::MarksDropped));
    }

    #[test]
    fn a_subscribed_pane_missing_from_list_panes_is_reported_gone() {
        let client = MuxClient::new(ClientConfig::default());
        // For example restored from a snapshot while the pane closed; never listed by this client.
        client.subscribe(5, p::Lod::Full, 30.0);
        let _h = Harness::live(&client, vec![vec![entry(0, 0, 1, "w")]]);
        let ev = events(&client);
        assert!(ev.contains(&Event::PaneGone { pane: 5 }), "{ev:?}");
        assert!(!client.control.lock().subs.contains_key(&5));
    }

    /// Tab 0 holds pane 1, the tab's active pane; tab 5 holds pane 6.
    fn phone_harness(client: &MuxClient) -> Harness<'_> {
        Harness::live(
            client,
            vec![vec![entry(0, 0, 1, "w")], vec![entry(0, 5, 6, "w")]],
        )
    }

    /// Resize to phone (action 1) of pane 1 in tab 0, with the zoom answered at the returned
    /// time.
    fn phone_zoom_answered(h: &mut Harness) -> Instant {
        let req = ActionRequest::ResizeToPhone {
            tab_id: 0,
            pane: 1,
            cols: 40,
            rows: 30,
        };
        h.s.send_action(1, req, ActionGrant::new()).unwrap();
        let zoom = h.pending(|p| matches!(p, Pending::PhoneZoom { .. })).unwrap();
        h.feed(pdu(zoom, Pdu::UnitResponse(codec::UnitResponse {})))
            .unwrap();
        h.s.now
    }

    /// The `Resize` PDUs written since the last call.
    fn resizes(h: &mut Harness) -> Vec<codec::Resize> {
        let out = h.s.w.take_output();
        let mut cursor = std::io::Cursor::new(&out[..]);
        let mut found = vec![];
        while (cursor.position() as usize) < out.len() {
            if let Pdu::Resize(r) = Pdu::decode(&mut cursor).unwrap().pdu {
                found.push(r);
            }
        }
        found
    }

    fn tab_resized(tab_id: usize) -> Incoming {
        pdu(0, Pdu::TabResized(codec::TabResized { tab_id }))
    }

    #[test]
    fn the_phone_resize_waits_for_the_quiet_period_after_the_zoom_reply() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        let answered = phone_zoom_answered(&mut h);
        assert_eq!(h.s.tick().unwrap(), answered + PHONE_RESIZE_QUIET);
        assert!(resizes(&mut h).is_empty(), "not at the zoom reply");
        h.advance(PHONE_RESIZE_QUIET - Duration::from_millis(1));
        h.s.tick().unwrap();
        assert!(resizes(&mut h).is_empty(), "not before the quiet period");
        h.advance(Duration::from_millis(1));
        h.s.tick().unwrap();
        let sent = resizes(&mut h);
        assert_eq!(sent.len(), 1);
        assert_eq!((sent[0].containing_tab_id, sent[0].pane_id), (0, 1));
        assert_eq!((sent[0].size.cols, sent[0].size.rows), (40, 30));
        h.advance(PHONE_RESIZE_SETTLE_MAX);
        h.s.tick().unwrap();
        assert!(resizes(&mut h).is_empty(), "one Resize per grant");
    }

    #[test]
    fn a_tab_resized_push_of_the_zoomed_tab_restarts_the_quiet_period() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        let answered = phone_zoom_answered(&mut h);
        h.advance(Duration::from_millis(300));
        h.feed(tab_resized(0)).unwrap();
        let pushed = h.s.now;
        assert_eq!(h.s.tick().unwrap(), pushed + PHONE_RESIZE_QUIET);
        // The list the push asked for still shows the pane zoomed.
        answer_list(&mut h, 80, 24, true);
        h.s.now = answered + PHONE_RESIZE_QUIET;
        h.s.tick().unwrap();
        assert!(resizes(&mut h).is_empty(), "held past the zoom's own quiet period");
        h.s.now = pushed + PHONE_RESIZE_QUIET - Duration::from_millis(1);
        h.s.tick().unwrap();
        assert!(resizes(&mut h).is_empty());
        h.s.now = pushed + PHONE_RESIZE_QUIET;
        h.s.tick().unwrap();
        assert_eq!(resizes(&mut h).len(), 1);
    }

    #[test]
    fn a_tab_resized_push_of_another_tab_does_not_hold_the_phone_resize() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        let answered = phone_zoom_answered(&mut h);
        h.advance(Duration::from_millis(300));
        h.feed(tab_resized(5)).unwrap();
        assert_eq!(h.s.tick().unwrap(), answered + PHONE_RESIZE_QUIET);
        h.s.now = answered + PHONE_RESIZE_QUIET;
        h.s.tick().unwrap();
        assert_eq!(resizes(&mut h).len(), 1);
    }

    #[test]
    fn a_tab_that_never_goes_quiet_gets_the_phone_resize_at_the_settle_limit() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        let answered = phone_zoom_answered(&mut h);
        let limit = answered + PHONE_RESIZE_SETTLE_MAX;
        loop {
            h.advance(Duration::from_millis(200));
            h.feed(tab_resized(0)).unwrap();
            let next = h.s.tick().unwrap();
            let sent = resizes(&mut h).len();
            if h.s.now < limit {
                assert_eq!(sent, 0, "at {:?}", h.s.now - answered);
                assert!(next <= limit, "the loop wakes by the limit");
            } else {
                assert_eq!(h.s.now, limit);
                assert_eq!(sent, 1);
                break;
            }
        }
    }

    #[test]
    fn a_phone_resize_still_waiting_fails_when_the_session_ends_and_says_the_pane_stays_zoomed() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        phone_zoom_answered(&mut h);
        h.s.tick().unwrap();
        assert!(resizes(&mut h).is_empty());
        events(&client);
        drop(h);
        assert_eq!(
            events(&client),
            vec![Event::ActionResult {
                id: 1,
                result: Err(
                    "session ended (pane 1 stays zoomed; restoring its size unzooms it)".into()
                ),
            }]
        );
    }

    #[test]
    fn a_session_that_ends_after_the_zoom_or_resize_went_out_says_the_pane_stays_zoomed() {
        let stays = |pane: u64| -> Result<ActionOutcome, String> {
            Err(format!(
                "session ended (pane {pane} stays zoomed; restoring its size unzooms it)"
            ))
        };
        // The zoom is out, unanswered; a rename that never zoomed anything is out too.
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        let req = ActionRequest::ResizeToPhone {
            tab_id: 0,
            pane: 1,
            cols: 40,
            rows: 30,
        };
        h.s.send_action(1, req, ActionGrant::new()).unwrap();
        let rename = ActionRequest::RenameTab {
            tab_id: 5,
            title: "t".into(),
        };
        h.s.send_action(2, rename, ActionGrant::new()).unwrap();
        events(&client);
        drop(h);
        assert_eq!(
            events(&client),
            vec![
                Event::ActionResult {
                    id: 1,
                    result: stays(1),
                },
                Event::ActionResult {
                    id: 2,
                    result: Err(SESSION_ENDED.into()),
                },
            ]
        );

        // The Resize is out, unanswered.
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        phone_zoom_answered(&mut h);
        h.advance(PHONE_RESIZE_QUIET);
        h.s.tick().unwrap();
        assert_eq!(resizes(&mut h).len(), 1);
        events(&client);
        drop(h);
        assert_eq!(
            events(&client),
            vec![Event::ActionResult {
                id: 1,
                result: stays(1),
            }]
        );
    }

    /// The action results in `events`.
    fn results(events: &[Event]) -> Vec<(u64, Result<ActionOutcome, String>)> {
        events
            .iter()
            .filter_map(|e| match e {
                Event::ActionResult { id, result } => Some((*id, result.clone())),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn a_restore_before_the_held_resize_went_out_cancels_it() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        phone_zoom_answered(&mut h);
        events(&client);
        // The mux ignores an unzoom of a pane that is not the tab's zoomed pane.
        let other = ActionRequest::RestorePaneSize { tab_id: 0, pane: 9 };
        h.s.send_action(2, other, ActionGrant::new()).unwrap();
        assert_eq!(results(&events(&client)), vec![], "another pane's restore");
        let restore = ActionRequest::RestorePaneSize { tab_id: 0, pane: 1 };
        h.s.send_action(3, restore, ActionGrant::new()).unwrap();
        assert_eq!(
            results(&events(&client)),
            vec![(
                1,
                Err("restored before the resize went out; pane 1 was not resized".into())
            )]
        );
        h.advance(PHONE_RESIZE_SETTLE_MAX + Duration::from_millis(1));
        h.s.tick().unwrap();
        assert!(resizes(&mut h).is_empty(), "no Resize after the restore");
        assert!(h.s.phone_waits.is_empty());
    }

    #[test]
    fn a_restore_while_the_zoom_is_unanswered_fails_the_resize_at_the_zoom_reply() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        let req = ActionRequest::ResizeToPhone {
            tab_id: 0,
            pane: 1,
            cols: 40,
            rows: 30,
        };
        h.s.send_action(1, req, ActionGrant::new()).unwrap();
        let zoom = h.pending(|p| matches!(p, Pending::PhoneZoom { .. })).unwrap();
        let restore = ActionRequest::RestorePaneSize { tab_id: 0, pane: 1 };
        h.s.send_action(2, restore, ActionGrant::new()).unwrap();
        events(&client);
        h.feed(pdu(zoom, Pdu::UnitResponse(codec::UnitResponse {})))
            .unwrap();
        assert_eq!(
            results(&events(&client)),
            vec![(
                1,
                Err("restored before the resize went out; pane 1 was not resized".into())
            )]
        );
        h.advance(PHONE_RESIZE_SETTLE_MAX + Duration::from_millis(1));
        h.s.tick().unwrap();
        assert!(resizes(&mut h).is_empty(), "no Resize after the restore");
    }

    #[test]
    fn a_list_showing_the_tab_unzoomed_during_the_hold_fails_the_resize_unsent() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        phone_zoom_answered(&mut h);
        events(&client);
        // The desktop unzooms the tab: its TabResized asks for a list.
        h.advance(Duration::from_millis(100));
        h.feed(tab_resized(0)).unwrap();
        h.s.tick().unwrap();
        assert!(h.s.list_inflight);
        answer_list(&mut h, 80, 24, false);
        assert_eq!(
            results(&events(&client)),
            vec![(
                1,
                Err("pane 1 is no longer the zoomed pane of tab 0; it was not resized".into())
            )]
        );
        h.advance(PHONE_RESIZE_SETTLE_MAX);
        h.s.tick().unwrap();
        assert!(resizes(&mut h).is_empty(), "no Resize of an unzoomed pane");
    }

    #[test]
    fn a_list_sent_before_the_zoom_reply_does_not_judge_the_hold() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        let req = ActionRequest::ResizeToPhone {
            tab_id: 0,
            pane: 1,
            cols: 40,
            rows: 30,
        };
        h.s.send_action(1, req, ActionGrant::new()).unwrap();
        let zoom = h.pending(|p| matches!(p, Pending::PhoneZoom { .. })).unwrap();
        h.s.need_list = true;
        h.s.tick().unwrap();
        h.feed(pdu(zoom, Pdu::UnitResponse(codec::UnitResponse {})))
            .unwrap();
        // Sent before the reply: it may show the tab before the zoom.
        answer_list(&mut h, 80, 24, false);
        h.advance(PHONE_RESIZE_QUIET);
        h.s.tick().unwrap();
        assert_eq!(resizes(&mut h).len(), 1);
    }

    #[test]
    fn the_held_resize_waits_for_the_list_that_answers_a_tab_resized() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        phone_zoom_answered(&mut h);
        h.advance(Duration::from_millis(100));
        h.feed(tab_resized(0)).unwrap();
        let pushed = h.s.now;
        h.s.tick().unwrap();
        assert!(h.s.list_inflight);
        h.s.now = pushed + PHONE_RESIZE_QUIET;
        assert!(h.s.tick().unwrap() > h.s.now, "no busy wake while the list is out");
        assert!(resizes(&mut h).is_empty(), "not before the list answers the push");
        answer_list(&mut h, 80, 24, true);
        h.s.tick().unwrap();
        assert_eq!(resizes(&mut h).len(), 1, "the list still shows the pane zoomed");
    }

    /// The `Resize` of action 1 (see [`phone_zoom_answered`]) sent and answered.
    fn phone_resize_answered(h: &mut Harness) {
        phone_zoom_answered(h);
        h.advance(PHONE_RESIZE_QUIET);
        h.s.tick().unwrap();
        assert_eq!(resizes(h).len(), 1);
        let resize = h.pending(|p| matches!(p, Pending::PhoneResize { .. })).unwrap();
        h.feed(pdu(resize, Pdu::UnitResponse(codec::UnitResponse {})))
            .unwrap();
    }

    /// Answers the `ListPanes` in flight with pane 1 of tab 0 at `cols`×`rows`, zoomed or not,
    /// beside tab 5.
    fn answer_list(h: &mut Harness, cols: usize, rows: usize, zoomed: bool) {
        let serial = h.pending(|p| matches!(p, Pending::List)).expect("a ListPanes");
        let mut pane = entry(0, 0, 1, "w");
        pane.size.cols = cols;
        pane.size.rows = rows;
        pane.is_zoomed_pane = zoomed;
        let tabs = vec![vec![pane], vec![entry(0, 5, 6, "w")]];
        h.feed(pdu(serial, Pdu::ListPanesResponse(list(tabs))))
            .unwrap();
    }

    /// Where in `events` a model shows pane 1 at `cols`, and where action `id`'s result is.
    fn model_and_result(events: &[Event], cols: u16, id: u64) -> (Option<usize>, Option<usize>) {
        let model = events.iter().position(|e| {
            matches!(e, Event::Model { workspaces, .. } if workspaces.iter()
                .flat_map(|w| &w.tabs)
                .flat_map(|t| &t.panes)
                .any(|p| p.pane_id == 1 && p.cols == cols))
        });
        let result = events.iter().position(|e| {
            *e == Event::ActionResult {
                id,
                result: Ok(ActionOutcome::Done),
            }
        });
        (model, result)
    }

    #[test]
    fn the_phone_resize_result_follows_a_fresh_list_that_shows_the_new_size() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        phone_resize_answered(&mut h);
        assert_eq!(model_and_result(&events(&client), 40, 1), (None, None));
        h.s.tick().unwrap();
        assert!(h.s.list_inflight, "a ListPanes goes out at once");
        assert_eq!(model_and_result(&events(&client), 40, 1), (None, None));
        answer_list(&mut h, 40, 30, true);
        let (model, result) = model_and_result(&events(&client), 40, 1);
        assert!(model.unwrap() < result.unwrap(), "the model first");
    }

    #[test]
    fn one_more_list_goes_out_a_second_after_the_phone_resize_result() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        phone_resize_answered(&mut h);
        h.s.tick().unwrap();
        answer_list(&mut h, 40, 30, true);
        let result_at = h.s.now;
        assert!(model_and_result(&events(&client), 40, 1).1.is_some());
        assert!(h.s.tick().unwrap() <= result_at + PHONE_RESIZE_RECHECK, "wakes for it");
        assert!(!h.s.list_inflight);
        h.s.now = result_at + PHONE_RESIZE_RECHECK - Duration::from_millis(1);
        h.s.tick().unwrap();
        assert!(!h.s.list_inflight, "not before the re-check");
        h.s.now = result_at + PHONE_RESIZE_RECHECK;
        h.s.tick().unwrap();
        assert!(h.s.list_inflight, "the re-check list");
        answer_list(&mut h, 80, 24, true);
        h.s.now = result_at + 5 * PHONE_RESIZE_RECHECK;
        h.s.tick().unwrap();
        assert!(!h.s.list_inflight, "one re-check only");
    }

    #[test]
    fn a_list_already_in_flight_at_the_resize_reply_does_not_carry_its_result() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        phone_zoom_answered(&mut h);
        h.advance(PHONE_RESIZE_QUIET);
        h.s.need_list = true;
        h.s.tick().unwrap();
        assert!(h.s.list_inflight);
        let resize = h.pending(|p| matches!(p, Pending::PhoneResize { .. })).unwrap();
        h.feed(pdu(resize, Pdu::UnitResponse(codec::UnitResponse {})))
            .unwrap();
        // Sent before the resize reply: it may show the old size.
        answer_list(&mut h, 80, 24, true);
        assert_eq!(model_and_result(&events(&client), 40, 1).1, None);
        h.s.tick().unwrap();
        answer_list(&mut h, 40, 30, true);
        let (model, result) = model_and_result(&events(&client), 40, 1);
        assert!(model.unwrap() < result.unwrap(), "the model first");
    }

    #[test]
    fn the_restore_result_follows_a_fresh_list_that_shows_the_restored_size() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        phone_resize_answered(&mut h);
        h.s.tick().unwrap();
        answer_list(&mut h, 40, 30, true);
        events(&client);
        let restore = ActionRequest::RestorePaneSize { tab_id: 0, pane: 1 };
        h.s.send_action(2, restore, ActionGrant::new()).unwrap();
        let unzoom = h.pending(|p| matches!(p, Pending::PhoneRestore { .. })).unwrap();
        h.feed(pdu(unzoom, Pdu::UnitResponse(codec::UnitResponse {})))
            .unwrap();
        assert_eq!(model_and_result(&events(&client), 80, 2), (None, None));
        h.s.tick().unwrap();
        answer_list(&mut h, 80, 24, false);
        let (model, result) = model_and_result(&events(&client), 80, 2);
        assert!(model.unwrap() < result.unwrap(), "the model first");
    }

    #[test]
    fn a_carried_out_resize_waiting_for_its_list_reports_done_when_the_session_ends() {
        let client = MuxClient::new(ClientConfig::default());
        let mut h = phone_harness(&client);
        phone_resize_answered(&mut h);
        h.s.tick().unwrap();
        events(&client);
        drop(h);
        assert_eq!(
            events(&client),
            vec![Event::ActionResult {
                id: 1,
                result: Ok(ActionOutcome::Done),
            }]
        );
    }
}
