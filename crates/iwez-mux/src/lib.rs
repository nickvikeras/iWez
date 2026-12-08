//! iwez-mux: the WezTerm mux session core (DESIGN §4.3, §4.4, §4.7).
//!
//! A [`MuxClient`] is one host's persistent client. Each call to [`MuxClient::run_session`]
//! runs one mux session over any `AsyncRead + AsyncWrite` codec byte stream (an SSH channel on
//! the phone, a unix socket on a host) until it ends, and returns why. Subscriptions, activity
//! marks, the outbox and counters live in the client and survive reconnects.
//!
//! The embedder drains ordered [`Event`]s with [`MuxClient::next_event`]. Every output is
//! bounded (see `outbox`), and the session never waits for the consumer.
//!
//! The crate has no FFI types, no SSH and no runtime singletons. Input and action PDUs need grants
//! (see [`allowlist`]) that only exist while the embedder has armed input for a pane
//! ([`MuxClient::arm_input`], one grant per armed pane), for a one-shot input
//! ([`MuxClient::send_input_once`]) or for one action ([`MuxClient::action`],
//! [`show_on_desktop`]).
// `GetLines` takes a list of stable-row ranges; one range is the usual request.
#![allow(clippy::single_range_in_vec_init)]

mod activity;
pub mod allowlist;
mod frames;
mod images;
mod input;
mod model;
mod open_url;
mod outbox;
mod reader;
mod rows;
mod session;
mod side;

pub use codec;
pub use iwez_proto;
pub use input::{
    ActionOutcome, ActionRequest, InputRequest, KeyMods, KeyName, SplitDirection, WheelDirection,
};
pub use session::PING_TIMEOUT;
pub use side::show_on_desktop;

use activity::Activity;
use allowlist::{ActionGrant, InputGrant};
use outbox::Outbox;
use parking_lot::Mutex;
use reader::{Filter, Inbox, QUEUE_CAP};
use session::{Session, SubSpec};
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::Notify;

/// The codec version this build speaks (§4.3 handshake gate).
pub const CODEC_VERSION: usize = codec::CODEC_VERSION;
/// First request serial (§4.3, direct-e2e.md G2).
pub const FIRST_SERIAL: u64 = 100;

/// How render pushes for panes nobody watches are decoded (§4.4 early drop).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DropMode {
    /// Every push is decoded in full.
    DecodeAll,
    /// Unwatched pushes are decompressed and only their head (`pane_id`, `mouse_grabbed`,
    /// `cursor_position`, `dimensions`, `dirty_lines`, `title`) is deserialized.
    HeadOnly,
}

/// Receives one line per outgoing PDU, without a newline:
/// `<unix_ms> serial=<n> pdu=<PduName> class=<read|input|action>`, followed by ` session=side`
/// on the lines of the short-lived `SetFocusedPane` session ([`show_on_desktop`], §4.3).
pub type PduTrace = Arc<dyn Fn(&str) + Send + Sync>;

#[derive(Clone)]
pub struct ClientConfig {
    pub drop_mode: DropMode,
    pub pdu_trace: Option<PduTrace>,
    /// `SetClientId` hostname (§4.3), e.g. `iWez (iPad)`: the desktop's `wezterm cli
    /// list-clients` shows it once the session has sent input or an action.
    pub client_hostname: String,
    /// `SetClientId` username, e.g. the SSH user.
    pub client_username: String,
}

impl Default for ClientConfig {
    /// Head-only decoding, no trace, and `SetClientId` as hostname `iWez` with an empty username.
    fn default() -> Self {
        ClientConfig {
            drop_mode: DropMode::HeadOnly,
            pdu_trace: None,
            client_hostname: "iWez".to_owned(),
            client_username: String::new(),
        }
    }
}

impl std::fmt::Debug for ClientConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ClientConfig")
            .field("drop_mode", &self.drop_mode)
            .field("pdu_trace", &self.pdu_trace.is_some())
            .field("client_hostname", &self.client_hostname)
            .field("client_username", &self.client_username)
            .finish()
    }
}

/// Why [`MuxClient::run_session`] returned.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionEnd {
    /// [`MuxClient::close`] was called (or the stream ended after it).
    Closed,
    /// The peer closed the stream, an I/O error, or the mux stopped answering pings.
    Eof(String),
    /// The mux speaks another codec version (§4.3). Terminal: retrying cannot help.
    CodecMismatch {
        server_version: u32,
    },
    /// The core could not keep up; the session was closed rather than stop reading (§4.4).
    FellBehind(String),
    Protocol(String),
}

/// Ordered outputs of a [`MuxClient`] (§4.4, §4.7, §4.8).
#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    /// First event of each session, after the codec gate.
    Handshake {
        codec: u32,
        version: String,
    },
    /// Coalesced (latest wins); the first `ListPanes` of every session is always published.
    Model {
        generation: u64,
        workspaces: Vec<iwez_proto::Workspace>,
    },
    /// Live title from pushes, coalesced per pane.
    Title {
        pane: u64,
        title: String,
    },
    /// Mark snapshot, coalesced per pane within 1 s.
    Activity(iwez_proto::PaneActivity),
    /// From a bounded ring; overflow drops the oldest and warns.
    Alert(iwez_proto::Alert),
    /// A pane asked this client to open a URL (§4.9). From a bounded ring; never coalesced,
    /// overflow drops the oldest and warns.
    OpenUrl(iwez_proto::OpenUrl),
    /// Always before that subscription's first FULL frame.
    Palette {
        pane: u64,
        palette: iwez_proto::Palette,
    },
    /// Before the first frame that uses them.
    Links {
        pane: u64,
        links: Vec<iwez_proto::Link>,
    },
    /// The pixels of an image `pane`'s rows place, answering [`MuxClient::request_image`]. From a
    /// bounded ring; overflow drops the oldest and warns.
    Image {
        pane: u64,
        image: iwez_proto::Image,
    },
    /// `PaneFrame` v3 bytes: the latest live frame per subscription (merged with `absorb`), or
    /// a scrollback reply (`FRAME_SCROLLBACK`).
    Frame {
        pane: u64,
        bytes: Vec<u8>,
    },
    PaneGone {
        pane: u64,
    },
    /// Host warnings, e.g. "skipped 3 undecodable frames (ident 58)".
    Warning(String),
    /// Once a second while a session is live.
    Ingest(iwez_proto::IngestSample),
    ProbeReply {
        id: u64,
        rtt_ms: f64,
    },
    /// The mux restarted (its highest pane id went down): all marks were cleared.
    MarksDropped,
    /// The reply to action `id` ([`MuxClient::action`], [`MuxClient::report_action_result`]).
    /// From a bounded ring; never coalesced, overflow drops the oldest and warns.
    ActionResult {
        id: u64,
        result: Result<ActionOutcome, String>,
    },
}

/// Monotonic counters.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StatsSnapshot {
    pub bytes_in: u64,
    pub bytes_out: u64,
    pub pdus_in: u64,
    /// Render pushes decoded in full.
    pub pushes_full: u64,
    /// Render pushes decoded head-only.
    pub pushes_head: u64,
    pub frames_out: u64,
    pub frame_bytes_out: u64,
    /// Frames whose payload did not decode (skipped by length).
    pub skipped_frames: u64,
    /// Sessions closed because the core fell behind.
    pub fell_behind: u64,
}

#[derive(Default, Debug)]
pub(crate) struct Stats {
    pub bytes_in: AtomicU64,
    /// Bytes read from the stream so far, whole frames or not: progress of a long reply.
    pub bytes_read: AtomicU64,
    pub bytes_out: AtomicU64,
    pub pdus_in: AtomicU64,
    pub pushes_full: AtomicU64,
    pub pushes_head: AtomicU64,
    pub frames_out: AtomicU64,
    pub frame_bytes_out: AtomicU64,
    pub skipped_frames: AtomicU64,
    pub fell_behind: AtomicU64,
}

/// Per-pane frame state that outlives sessions and subscriptions, so `layout_epoch` and `seq`
/// never go backwards for a pane the client has shown.
#[derive(Default, Clone, Copy)]
pub(crate) struct FrameMemory {
    pub epoch: u32,
    pub seq: u32,
    pub layout: Option<session::Layout>,
}

/// State shared by the session task and the embedder, and kept across sessions.
#[derive(Default)]
pub(crate) struct Core {
    pub outbox: Outbox,
    pub activity: Activity,
    pub model: Vec<iwez_proto::Workspace>,
    pub model_generation: u64,
    /// Pane ids of the latest `ListPanes`.
    pub known_panes: HashSet<u64>,
    pub frames: HashMap<u64, FrameMemory>,
    /// Which cell showed each image and the images the embedder asked for (§5).
    pub images: images::ImageIndex,
}

/// Requests from the embedder to the live session.
#[derive(Default)]
pub(crate) struct Control {
    pub subs: HashMap<u64, SubSpec>,
    pub subs_version: u64,
    /// Last [`SubSpec::generation`] handed out.
    pub sub_generations: u64,
    pub scrollback: VecDeque<(u64, i64, u16)>,
    pub probes: VecDeque<u64>,
    pub resync: bool,
    pub close: bool,
    /// Set when a session's codec check passed and cleared when it ends: input and actions are
    /// queued only while it is set.
    pub live: bool,
    /// The armed panes and their grants (§6.6, §7.7: one per pane). Kept across sessions.
    pub armed: HashMap<u64, Arc<InputGrant>>,
    /// Panes whose latest render push in the live session had `mouse_grabbed` (§7.3 wheel
    /// gate). Cleared when a session ends.
    pub mouse_grabbed: HashSet<u64>,
    /// Input requests in call order, each with the grant it was queued under.
    pub input: VecDeque<QueuedInput>,
    /// An overflow warning was queued since the session last took the input queue.
    pub input_overflowed: bool,
    /// Actions in call order: id, request and the grant for its one message.
    pub actions: VecDeque<(u64, ActionRequest, ActionGrant)>,
}

impl Control {
    /// Drops `pane`'s grant and the input queued under it that the session has not taken.
    fn disarm(&mut self, pane: u64) {
        if let Some(grant) = self.armed.remove(&pane) {
            self.input.retain(|q| !Arc::ptr_eq(&q.grant, &grant));
        }
    }
}

/// One input request waiting for the session. The grant is the armed one or a one-shot grant
/// shared by the requests of one `send_input_once`; the last of them drops it once sent.
pub(crate) struct QueuedInput {
    pub pane: u64,
    pub req: InputRequest,
    pub grant: Arc<InputGrant>,
}

/// Scrollback requests waiting for the session; the oldest is dropped beyond this.
const MAX_QUEUED_SCROLLBACK: usize = 16;
/// Probes waiting for the session; the oldest is dropped beyond this.
const MAX_QUEUED_PROBES: usize = 16;
/// Input requests waiting for the session; beyond this, input is refused (§6.6).
pub const MAX_QUEUED_INPUT: usize = 1024;
/// Actions waiting for the session; beyond this, an action fails at once.
pub const MAX_QUEUED_ACTIONS: usize = 64;

/// The holds of [`MuxClient::hold_liveness`].
#[derive(Default)]
pub(crate) struct LivenessHolds {
    /// Holds alive now.
    active: usize,
    /// Bumped each time a hold is taken or released, so a session also sees a hold that came
    /// and went between two of its checks.
    changes: u64,
}

/// Holds off the session's liveness deadlines until dropped (see [`MuxClient::hold_liveness`]).
#[must_use = "the hold ends when this guard is dropped"]
pub struct LivenessHold {
    client: Arc<MuxClient>,
}

impl Drop for LivenessHold {
    fn drop(&mut self) {
        let mut holds = self.client.liveness.lock();
        holds.active -= 1;
        holds.changes = holds.changes.wrapping_add(1);
    }
}

/// One host's persistent mux client (`Send + Sync`).
pub struct MuxClient {
    pub(crate) trace: Option<PduTrace>,
    pub(crate) client_hostname: String,
    pub(crate) client_username: String,
    pub(crate) filter: Arc<Mutex<Filter>>,
    pub(crate) stats: Arc<Stats>,
    pub(crate) core: Mutex<Core>,
    pub(crate) control: Mutex<Control>,
    pub(crate) control_changed: Notify,
    event_ready: Notify,
    liveness: Mutex<LivenessHolds>,
    /// The last action id handed out.
    last_action_id: AtomicU64,
}

impl MuxClient {
    pub fn new(cfg: ClientConfig) -> Arc<MuxClient> {
        Arc::new(MuxClient {
            trace: cfg.pdu_trace,
            client_hostname: cfg.client_hostname,
            client_username: cfg.client_username,
            filter: Arc::new(Mutex::new(Filter {
                mode: cfg.drop_mode,
                watched: HashSet::new(),
            })),
            stats: Arc::new(Stats::default()),
            core: Mutex::new(Core::default()),
            control: Mutex::new(Control::default()),
            control_changed: Notify::new(),
            event_ready: Notify::new(),
            liveness: Mutex::new(LivenessHolds::default()),
            last_action_id: AtomicU64::new(0),
        })
    }

    /// Runs one mux session over a codec byte stream until it ends. Call it again (with a new
    /// stream) to reconnect: subscriptions are re-issued (FULL frame and palette again).
    /// Dropping the returned future ends the session too.
    pub async fn run_session<R, W>(&self, reader: R, writer: W) -> SessionEnd
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let inbox = Arc::new(Inbox::new(QUEUE_CAP));
        // close() applies to the session live when it is called, never to a later one.
        self.control.lock().close = false;
        let reader = tokio::spawn(reader::reader_task(
            reader,
            Arc::clone(&inbox),
            Arc::clone(&self.filter),
            Arc::clone(&self.stats),
        ));
        let _guard = SessionGuard {
            client: self,
            reader,
        };
        Session::new(self, inbox).run(writer).await
    }

    /// The next ordered output; waits until there is one. Cancel-safe.
    pub async fn next_event(&self) -> Event {
        loop {
            let notified = self.event_ready.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if let Some(event) = self.try_next_event() {
                return event;
            }
            notified.await;
        }
    }

    pub fn try_next_event(&self) -> Option<Event> {
        let delivered = self.core.lock().outbox.pop()?;
        if let Some(n) = delivered.frame_bytes {
            self.stats.frames_out.fetch_add(1, Ordering::Relaxed);
            self.stats
                .frame_bytes_out
                .fetch_add(n as u64, Ordering::Relaxed);
        }
        Some(delivered.event)
    }

    pub(crate) fn events_changed(&self) {
        self.event_ready.notify_one();
    }

    fn control_changed(&self) {
        self.control_changed.notify_one();
    }

    /// Adds or updates a subscription; it is restored on every new session. Subscribing a pane
    /// that is not subscribed starts a new subscription (palette and FULL frame again), also
    /// when the session has not yet seen the `unsubscribe` before it.
    pub fn subscribe(&self, pane: u64, lod: iwez_proto::Lod, max_hz: f32) {
        let mut c = self.control.lock();
        let generation = match c.subs.get(&pane) {
            Some(spec) => spec.generation,
            None => {
                c.sub_generations += 1;
                c.sub_generations
            }
        };
        c.subs.insert(
            pane,
            SubSpec {
                lod,
                max_hz,
                generation,
            },
        );
        c.subs_version += 1;
        drop(c);
        self.control_changed();
    }

    pub fn unsubscribe(&self, pane: u64) {
        let mut c = self.control.lock();
        if c.subs.remove(&pane).is_some() {
            c.subs_version += 1;
        }
        drop(c);
        self.core.lock().outbox.purge_subscription(pane);
        self.control_changed();
    }

    /// Requests up to `count` rows above `before_row` (clipped at the top of the scrollback).
    /// The reply is an [`Event::Frame`] with `FRAME_SCROLLBACK`. Needs a subscription. A reply
    /// can be lost (the session ends, the subscription ends or restarts, the mux answers with an
    /// error, or requests or replies queue up faster than they are served); the client asks
    /// again.
    pub fn scrollback(&self, pane: u64, before_row: i64, count: u16) {
        let mut c = self.control.lock();
        c.scrollback.push_back((pane, before_row, count));
        let dropped =
            c.scrollback.len() > MAX_QUEUED_SCROLLBACK && c.scrollback.pop_front().is_some();
        drop(c);
        if dropped {
            self.core.lock().outbox.warning(
                "scrollback requests queued faster than served: dropped the oldest".into(),
            );
            self.events_changed();
        }
        self.control_changed();
    }

    /// Asks for the pixels of image `id`, which `pane`'s rows place (`ImagePlacement::image`,
    /// §5); they arrive as an [`Event::Image`] for `pane`, with `Unavailable` content when the
    /// mux no longer holds them or they can never be sent. Fetched once a row showing `id` has
    /// been encoded (the request waits until then), at most two at a time. Repeating a waiting
    /// request, or asking while the same image is being fetched, does nothing more; an id that
    /// was too large or did not decode is answered `Unavailable` at once, without a fetch. A
    /// request or its reply can be lost (the session ends, too many requests wait, or replies
    /// queue up faster than they are drained); the client asks again.
    pub fn request_image(&self, pane: u64, id: u64) {
        let mut core = self.core.lock();
        if core.images.is_refused(id) {
            core.outbox.image(
                pane,
                iwez_proto::Image {
                    id,
                    content: iwez_proto::ImageContent::Unavailable(
                        "the image is too large or does not decode".into(),
                    ),
                },
            );
            drop(core);
            self.events_changed();
            return;
        }
        core.images.want(pane, id);
        drop(core);
        self.control_changed();
    }

    /// The user viewed the pane: clears its marks (§4.7). The cleared snapshot is queued at once.
    pub fn mark_seen(&self, pane: u64) {
        {
            let mut core = self.core.lock();
            let Core {
                activity, outbox, ..
            } = &mut *core;
            activity.mark_seen(pane, Instant::now(), outbox);
        }
        self.events_changed();
    }

    /// Sends a codec `Ping`; the `Pong` becomes [`Event::ProbeReply`] with `id`.
    pub fn probe(&self, id: u64) {
        let mut c = self.control.lock();
        c.probes.push_back(id);
        if c.probes.len() > MAX_QUEUED_PROBES {
            c.probes.pop_front();
        }
        drop(c);
        self.control_changed();
    }

    /// Sends `ListPanes` as soon as none is in flight.
    pub fn resync(&self) {
        self.control.lock().resync = true;
        self.control_changed();
    }

    /// Ends the live session with [`SessionEnd::Closed`]. Without a live session it has no
    /// effect: every session starts with the request cleared.
    pub fn close(&self) {
        self.control.lock().close = true;
        self.control_changed();
    }

    /// Holds off the session's liveness deadlines while the returned guard lives: an
    /// unanswered `Ping` or a stalled write does not end the session. For traffic that shares
    /// the mux stream's transport and can queue ahead of it on a slow uplink, such as a §10.5
    /// upload on the same SSH connection (§6.2). Once the last hold is dropped, both deadlines
    /// count again from the session's first check after that, so a mux that really stopped
    /// answering still ends the session. The caller bounds how long it holds. Holds nest.
    pub fn hold_liveness(self: &Arc<Self>) -> LivenessHold {
        let mut holds = self.liveness.lock();
        holds.active += 1;
        holds.changes = holds.changes.wrapping_add(1);
        LivenessHold {
            client: Arc::clone(self),
        }
    }

    /// Whether a [`LivenessHold`] is alive now or one was taken or released since the caller's
    /// last check; `seen` carries that check's state between calls.
    pub(crate) fn liveness_held(&self, seen: &mut u64) -> bool {
        let holds = self.liveness.lock();
        let changed = holds.changes != *seen;
        *seen = holds.changes;
        holds.active > 0 || changed
    }

    /// Arms input for `pane` (§6.6): the client holds an `InputGrant` for it until
    /// [`MuxClient::disarm_input`] of that pane or [`MuxClient::disarm_all_input`], across
    /// reconnects. Each pane has its own grant (§7.7 multi-window): arming a pane leaves every
    /// other armed pane armed, and arming an armed pane changes nothing.
    pub fn arm_input(&self, pane: u64) {
        self.control
            .lock()
            .armed
            .entry(pane)
            .or_insert_with(|| Arc::new(InputGrant::new()));
    }

    /// Drops `pane`'s grant and discards the input queued under it that is not sent yet. Other
    /// armed panes stay armed; one-shot input ([`MuxClient::send_input_once`]) keeps its own
    /// grant and is still sent.
    pub fn disarm_input(&self, pane: u64) {
        self.control.lock().disarm(pane);
    }

    /// [`MuxClient::disarm_input`] for every armed pane.
    pub fn disarm_all_input(&self) {
        let mut c = self.control.lock();
        let armed = std::mem::take(&mut c.armed);
        c.input
            .retain(|q| !armed.values().any(|grant| Arc::ptr_eq(&q.grant, grant)));
    }

    /// The armed panes, in ascending order.
    pub fn armed_panes(&self) -> Vec<u64> {
        let mut panes: Vec<u64> = self.control.lock().armed.keys().copied().collect();
        panes.sort_unstable();
        panes
    }

    /// Queues one input message for `pane` under its armed grant, sent in call order with every
    /// other input. False, and nothing queued, unless input is armed for `pane` and a session
    /// is live; for a function key outside F1–F24; for [`InputRequest::Wheel`], also unless
    /// the pane's latest render push in this session had `mouse_grabbed` (§7.3); and while
    /// [`MAX_QUEUED_INPUT`] requests wait (the first refusal of such a burst queues a warning).
    pub fn send_input(&self, pane: u64, req: InputRequest) -> bool {
        let c = self.control.lock();
        let grant = match c.armed.get(&pane) {
            Some(grant) if c.live && req.is_sendable() => Arc::clone(grant),
            _ => return false,
        };
        if req.is_wheel() && !c.mouse_grabbed.contains(&pane) {
            return false;
        }
        self.enqueue_input(c, pane, vec![req], grant)
    }

    /// Queues `reqs` for `pane` under a one-shot `InputGrant` created for exactly these
    /// requests (a key-row tap, §6.6), whether or not input is armed; they keep call order with
    /// every other input. False, and nothing queued, when `reqs` is empty or holds a
    /// [`InputRequest::Wheel`] (wheel input needs armed input, §7.3) or a function key outside
    /// F1–F24, no session is live, or they do not all fit under [`MAX_QUEUED_INPUT`].
    pub fn send_input_once(&self, pane: u64, reqs: Vec<InputRequest>) -> bool {
        let c = self.control.lock();
        if reqs.is_empty()
            || !c.live
            || reqs.iter().any(InputRequest::is_wheel)
            || !reqs.iter().all(InputRequest::is_sendable)
        {
            return false;
        }
        self.enqueue_input(c, pane, reqs, Arc::new(InputGrant::new()))
    }

    fn enqueue_input(
        &self,
        mut c: parking_lot::MutexGuard<'_, Control>,
        pane: u64,
        reqs: Vec<InputRequest>,
        grant: Arc<InputGrant>,
    ) -> bool {
        if c.input.len() + reqs.len() > MAX_QUEUED_INPUT {
            let first_refusal = !std::mem::replace(&mut c.input_overflowed, true);
            drop(c);
            if first_refusal {
                self.core.lock().outbox.warning(format!(
                    "input refused: {MAX_QUEUED_INPUT} requests already wait for the mux"
                ));
                self.events_changed();
            }
            return false;
        }
        c.input.extend(reqs.into_iter().map(|req| QueuedInput {
            pane,
            req,
            grant: Arc::clone(&grant),
        }));
        drop(c);
        self.control_changed();
        true
    }

    /// Queues one §7.10 action under its own `ActionGrant` and returns its id; the reply
    /// arrives as [`Event::ActionResult`] with that id. With no live session, or while
    /// [`MAX_QUEUED_ACTIONS`] actions wait, the failure result is queued at once.
    pub fn action(&self, req: ActionRequest) -> u64 {
        let id = self.allocate_action_id();
        let mut c = self.control.lock();
        let refused = if !c.live {
            Some("not connected")
        } else if c.actions.len() >= MAX_QUEUED_ACTIONS {
            Some("too many actions waiting for the mux")
        } else {
            c.actions.push_back((id, req, ActionGrant::new()));
            None
        };
        drop(c);
        match refused {
            Some(reason) => self.report_action_result(id, Err(reason.to_owned())),
            None => self.control_changed(),
        }
        id
    }

    /// An id from the sequence [`MuxClient::action`] uses (monotonic, from 1), for an action the
    /// embedder runs itself, such as [`show_on_desktop`]; report its result with
    /// [`MuxClient::report_action_result`].
    pub fn allocate_action_id(&self) -> u64 {
        self.last_action_id.fetch_add(1, Ordering::Relaxed) + 1
    }

    /// Queues [`Event::ActionResult`] for an action the embedder ran itself.
    pub fn report_action_result(&self, id: u64, result: Result<ActionOutcome, String>) {
        self.core.lock().outbox.action_result(id, result);
        self.events_changed();
    }

    pub fn stats(&self) -> StatsSnapshot {
        let s = &self.stats;
        let get = |a: &AtomicU64| a.load(Ordering::Relaxed);
        StatsSnapshot {
            bytes_in: get(&s.bytes_in),
            bytes_out: get(&s.bytes_out),
            pdus_in: get(&s.pdus_in),
            pushes_full: get(&s.pushes_full),
            pushes_head: get(&s.pushes_head),
            frames_out: get(&s.frames_out),
            frame_bytes_out: get(&s.frame_bytes_out),
            skipped_frames: get(&s.skipped_frames),
            fell_behind: get(&s.fell_behind),
        }
    }
}

/// Cleans up after a session however it ended, including when its future is dropped.
struct SessionGuard<'a> {
    client: &'a MuxClient,
    reader: tokio::task::JoinHandle<()>,
}

impl Drop for SessionGuard<'_> {
    fn drop(&mut self) {
        self.reader.abort();
        {
            let mut core = self.client.core.lock();
            let Core {
                activity, outbox, ..
            } = &mut *core;
            activity.flush(Instant::now(), outbox);
        }
        self.client.control.lock().probes.clear();
        self.client.filter.lock().watched.clear();
        self.client.events_changed();
    }
}

/// Delay before reconnect attempt `attempt` (§4.6): 0 for the first retry, then 250 ms
/// doubling up to 8 s.
pub fn reconnect_delay(attempt: u32) -> Duration {
    if attempt == 0 {
        return Duration::ZERO;
    }
    let ms = 250u64.saturating_mul(1u64 << (attempt - 1).min(16));
    Duration::from_millis(ms.min(8000))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reconnect_delay_backs_off_to_eight_seconds() {
        let ms: Vec<u128> = (0..9).map(|a| reconnect_delay(a).as_millis()).collect();
        assert_eq!(ms, [0, 250, 500, 1000, 2000, 4000, 8000, 8000, 8000]);
        assert_eq!(reconnect_delay(u32::MAX), Duration::from_secs(8));
    }

    #[test]
    fn client_is_send_and_sync() {
        fn check<T: Send + Sync>() {}
        check::<MuxClient>();
    }

    fn key(c: char) -> InputRequest {
        InputRequest::Key {
            key: KeyName::Char(c),
            mods: KeyMods::default(),
        }
    }

    /// A client whose session passed the codec check (no stream: the queues are not drained).
    fn live_client() -> Arc<MuxClient> {
        let c = MuxClient::new(ClientConfig::default());
        c.control.lock().live = true;
        c
    }

    fn queued(c: &MuxClient) -> Vec<(u64, InputRequest)> {
        let control = c.control.lock();
        control
            .input
            .iter()
            .map(|q| (q.pane, q.req.clone()))
            .collect()
    }

    fn events(c: &MuxClient) -> Vec<Event> {
        std::iter::from_fn(|| c.try_next_event()).collect()
    }

    fn wheel(direction: WheelDirection) -> InputRequest {
        InputRequest::Wheel {
            direction,
            column: 4,
            row: 2,
            mods: KeyMods::default(),
        }
    }

    #[test]
    fn input_needs_a_live_session() {
        let c = MuxClient::new(ClientConfig::default());
        c.arm_input(1);
        assert!(!c.send_input(1, key('a')));
        assert!(!c.send_input_once(1, vec![key('a')]));
        assert_eq!(queued(&c), vec![]);
        assert_eq!(c.armed_panes(), vec![1], "arming does not need a session");
    }

    #[test]
    fn function_keys_outside_f1_to_f24_are_refused_and_nothing_is_queued() {
        let function = |n| InputRequest::Key {
            key: KeyName::Function(n),
            mods: KeyMods::default(),
        };
        let c = live_client();
        c.arm_input(1);
        for n in [0, 25, u8::MAX] {
            assert!(!c.send_input(1, function(n)), "F{n} armed");
            assert!(
                !c.send_input_once(1, vec![key('a'), function(n)]),
                "F{n} in a one-shot batch refuses the whole batch"
            );
        }
        assert_eq!(queued(&c), vec![]);
        assert!(c.send_input(1, function(1)));
        assert!(c.send_input_once(1, vec![function(24)]));
        assert_eq!(queued(&c), vec![(1, function(1)), (1, function(24))]);
    }

    #[test]
    fn each_armed_pane_has_its_own_grant_and_disarming_one_discards_only_its_unsent_input() {
        let c = live_client();
        c.arm_input(1);
        c.arm_input(3);
        assert_eq!(c.armed_panes(), vec![1, 3], "arming a pane keeps the others armed");
        assert!(c.send_input(1, key('a')));
        assert!(c.send_input(3, key('c')));
        assert!(c.send_input_once(2, vec![key('b')]));
        assert!(c.send_input(1, key('d')));
        c.arm_input(1);
        assert_eq!(queued(&c).len(), 4, "re-arming an armed pane keeps its input");

        c.disarm_input(1);
        assert_eq!(c.armed_panes(), vec![3]);
        assert_eq!(
            queued(&c),
            vec![(3, key('c')), (2, key('b'))],
            "pane 1's unsent input is gone, the rest keeps its order"
        );
        assert!(!c.send_input(1, key('x')), "pane 1's grant is gone");
        assert!(c.send_input(3, key('e')), "pane 3 is still armed");

        c.arm_input(1);
        assert!(c.send_input(1, key('f')));
        c.disarm_all_input();
        assert_eq!(c.armed_panes(), Vec::<u64>::new());
        assert_eq!(queued(&c), vec![(2, key('b'))], "one-shot input keeps its grant");
        assert!(!c.send_input(1, key('g')));
        assert!(!c.send_input(3, key('g')));
    }

    #[test]
    fn wheel_input_needs_an_armed_pane_that_grabbed_the_mouse_and_never_goes_one_shot() {
        let c = live_client();
        c.control.lock().mouse_grabbed.extend([1, 2]);
        assert!(!c.send_input(1, wheel(WheelDirection::Up)), "grabbed but not armed");
        c.arm_input(1);
        c.arm_input(3);
        assert!(!c.send_input(3, wheel(WheelDirection::Up)), "armed but not grabbed");
        assert!(!c.send_input_once(1, vec![wheel(WheelDirection::Down)]));
        assert!(
            !c.send_input_once(1, vec![key('a'), wheel(WheelDirection::Down)]),
            "a one-shot with a wheel is refused whole"
        );
        assert_eq!(queued(&c), vec![]);
        assert!(c.send_input(1, wheel(WheelDirection::Down)));
        assert_eq!(queued(&c), vec![(1, wheel(WheelDirection::Down))]);
    }

    #[test]
    fn input_queue_is_bounded_all_or_nothing_and_warns_once_per_burst() {
        let c = live_client();
        c.arm_input(1);
        for _ in 0..MAX_QUEUED_INPUT - 1 {
            assert!(c.send_input(1, key('a')));
        }
        assert!(
            !c.send_input_once(1, vec![key('b'), key('c')]),
            "a one-shot that does not fit is refused whole"
        );
        assert!(c.send_input(1, key('d')));
        assert!(!c.send_input(1, key('e')));
        assert!(!c.send_input_once(1, vec![key('f')]));
        assert_eq!(queued(&c).len(), MAX_QUEUED_INPUT);
        assert_eq!(queued(&c).last(), Some(&(1, key('d'))));
        let warnings = events(&c)
            .into_iter()
            .filter(|e| matches!(e, Event::Warning(_)))
            .count();
        assert_eq!(warnings, 1, "one warning for the burst");
    }

    #[test]
    fn actions_fail_at_once_without_a_session_or_beyond_the_queue_bound() {
        let offline = MuxClient::new(ClientConfig::default());
        assert_eq!(offline.action(ActionRequest::KillPane { pane: 1 }), 1);
        assert_eq!(
            events(&offline),
            vec![Event::ActionResult {
                id: 1,
                result: Err("not connected".into())
            }]
        );

        let c = live_client();
        for n in 1..=MAX_QUEUED_ACTIONS as u64 {
            assert_eq!(c.action(ActionRequest::KillPane { pane: n }), n);
        }
        assert_eq!(events(&c), vec![]);
        let id = c.action(ActionRequest::KillPane { pane: 0 });
        assert_eq!(id, MAX_QUEUED_ACTIONS as u64 + 1);
        assert_eq!(
            events(&c),
            vec![Event::ActionResult {
                id,
                result: Err("too many actions waiting for the mux".into())
            }]
        );
        assert_eq!(c.allocate_action_id(), id + 1, "one sequence for every action");
    }
}
