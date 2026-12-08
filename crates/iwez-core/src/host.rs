//! [`MuxHost`]: one per host record. A supervisor task connects ([`crate::ssh`]), runs
//! [`MuxClient::run_session`] and reconnects with backoff (§4.6); one delivery task drains the
//! client's ordered events and the core's own notices and makes every observer and sink call
//! (§4.8 ordering). Input and actions go straight into the client's queues from the calling
//! thread, so each kind keeps its own call order; one pass of the session sends the queued
//! input before the queued actions (§6.6, §7.10).

use crate::notice::{Notice, NoticeQueue, NoticeTx, Popped, SessionStart};
use crate::ssh::{self, Handler, SshCounters, SshEventFn};
use crate::trace::PduTraceFile;
use crate::{places, upload};
use crate::{
    image_to_ffi, loopback_forward, metrics, palette_to_ffi, unix_ms, ActionResult, CoreStats,
    FrameSink,
    HostConfig, HostObserver, HostState, IngestPane, IngestSample, InputItem, Lod, LoopbackForward,
    LoopbackForwardObserver, PaneLink, PlacesObserver, PlacesResult, ResumeOutcome, SplitDirection,
    SshSigner, UploadObserver, UploadResult, RUNTIME,
};
use iwez_mux::{ActionOutcome, ActionRequest, ClientConfig, Event, MuxClient, PduTrace, SessionEnd};
use parking_lot::Mutex;
use russh::client;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::{oneshot, watch, Notify};

/// §4.6: the probe's `Ping` must be answered within the limit the session's own `Ping` has. A
/// slow answer is not a dead session: after a network change or a wake, a Tailscale path can take
/// seconds to come back, and a new connection would wait for the same path.
const RESUME_PROBE_TIMEOUT: Duration = iwez_mux::PING_TIMEOUT;
/// How long a session told to close may take to return before it is dropped.
const SESSION_CLOSE_TIMEOUT: Duration = Duration::from_secs(1);
/// Opening the §4.3 side channel must succeed within this; the side session itself then has
/// its own 5 s bound (`iwez_mux::show_on_desktop`).
const SIDE_OPEN_TIMEOUT: Duration = Duration::from_secs(5);

// ------------------------------------------------------------------ subscriptions

struct SubEntry {
    /// Distinguishes this subscription from a later one for the same pane.
    id: u64,
    sink: Arc<dyn FrameSink>,
}

type Subs = Arc<Mutex<HashMap<u64, SubEntry>>>;
type Probes = Arc<Mutex<HashMap<u64, oneshot::Sender<f64>>>>;

// ------------------------------------------------------------------ supervisor control

/// Controls one supervisor task. `wake` makes it re-check `stop` and `kick`.
#[derive(Default)]
struct Ctl {
    stop: AtomicBool,
    /// Set (under `HostInner::shared`) when the supervisor has returned or is about to.
    exited: AtomicBool,
    wake: Notify,
    /// (session generation, reason): tear that session down and reconnect with no backoff.
    kick: Mutex<Option<(u64, String)>>,
}

impl Ctl {
    fn stopped(&self) -> bool {
        self.stop.load(Ordering::SeqCst)
    }

    fn running(&self) -> bool {
        !self.stopped() && !self.exited.load(Ordering::SeqCst)
    }

    /// The kick reason if it targets session `gen` (a kick for another session is discarded).
    fn take_kick(&self, gen: u64) -> Option<String> {
        self.kick
            .lock()
            .take()
            .filter(|(g, _)| *g == gen)
            .map(|(_, reason)| reason)
    }
}

/// What opens the §4.3 side channel, the §10.5 upload channel and the §7.12 places channel: the
/// live connection's handle and its main channel's transport. Set by the supervisor for as long
/// as the connection's session runs.
struct SideOpener {
    handle: Arc<client::Handle<Handler>>,
    via: String,
    transport: &'static str,
}

#[derive(Default)]
struct Shared {
    task: Option<tokio::task::JoinHandle<()>>,
    ctl: Option<Arc<Ctl>>,
    /// Generation of the session whose `run_session` is running, if any.
    session: Option<u64>,
    next_gen: u64,
    next_probe: u64,
    /// Some while a session runs (see [`SideOpener`]).
    side: Option<Arc<SideOpener>>,
    /// The last supervisor ended in a terminal state (§6.3, or a host that did not answer a TCP
    /// connect, §4.6): `resume` and `network_changed` leave it alone; only `connect` starts a new
    /// supervisor.
    terminal: bool,
}

/// §4.6 backoff over consecutive failed attempts: the first attempt after a live session (or
/// after a failed resume probe) is immediate, then `reconnect_delay` grows from 250 ms to 8 s.
#[derive(Debug, Default)]
struct Backoff {
    failures: u32,
}

impl Backoff {
    fn delay(&self) -> Duration {
        iwez_mux::reconnect_delay(self.failures)
    }

    /// 1-based number of the next attempt in the current streak.
    fn attempt(&self) -> u32 {
        self.failures.saturating_add(1)
    }

    fn failed(&mut self) {
        self.failures = self.failures.saturating_add(1);
    }

    fn reset(&mut self) {
        self.failures = 0;
    }
}

pub(crate) struct HostInner {
    config: HostConfig,
    signer: Arc<dyn SshSigner>,
    client: Arc<MuxClient>,
    /// Bounded: see [`crate::notice`] for the per-class limits.
    notices: NoticeTx,
    shared: Mutex<Shared>,
    subs: Subs,
    probes: Probes,
    next_sub_id: AtomicU64,
    counters: Arc<SshCounters>,
    reconnects: AtomicU64,
    trace: Option<Arc<PduTraceFile>>,
    /// The line sink of `trace`, shared by the main and side sessions.
    pdu_trace: Option<PduTrace>,
    /// Never sends: its receivers see it close when this host is dropped, so a §4.9 loopback
    /// forward ends with its host.
    pub(crate) alive: watch::Sender<()>,
}

impl HostInner {
    fn notify(&self, notice: Notice) {
        self.notices.send(notice);
    }

    fn state(&self, state: HostState) {
        self.notify(Notice::State(state));
    }

    fn ssh_events(&self) -> SshEventFn {
        let tx = self.notices.clone();
        Arc::new(move |line| tx.send(Notice::Ssh(line)))
    }

    /// One line on `on_ssh_event`.
    pub(crate) fn ssh_event(&self, line: String) {
        self.notify(Notice::Ssh(line));
    }

    /// The live session's SSH connection, for a channel beside the mux channel; None while no
    /// session runs.
    pub(crate) fn live_connection(&self) -> Option<Arc<client::Handle<Handler>>> {
        self.shared
            .lock()
            .side
            .as_ref()
            .map(|side| Arc::clone(&side.handle))
    }
}

// ------------------------------------------------------------------ MuxHost

#[derive(uniffi::Object)]
pub struct MuxHost {
    inner: Arc<HostInner>,
}

#[uniffi::export]
impl MuxHost {
    #[uniffi::constructor]
    pub fn new(
        config: HostConfig,
        signer: Arc<dyn SshSigner>,
        observer: Arc<dyn HostObserver>,
    ) -> Arc<Self> {
        let queue = Arc::new(NoticeQueue::default());
        let tx = NoticeTx::new(&queue);
        let trace =
            config
                .pdu_trace_path
                .as_deref()
                .and_then(|path| match PduTraceFile::open(path) {
                    Ok(f) => Some(Arc::new(f)),
                    Err(e) => {
                        tx.send(Notice::Warning(format!("PDU trace {path}: {e}")));
                        None
                    }
                });
        let pdu_trace = trace
            .clone()
            .map(|t| Arc::new(move |line: &str| t.write_line(line)) as PduTrace);
        let client = MuxClient::new(ClientConfig {
            pdu_trace: pdu_trace.clone(),
            client_hostname: config.client_name.clone(),
            client_username: config.user.clone(),
            ..Default::default()
        });
        let counters = Arc::new(SshCounters::default());
        let subs: Subs = Arc::default();
        let probes: Probes = Arc::default();
        let delivery = Delivery {
            observer,
            client: Arc::clone(&client),
            subs: Arc::clone(&subs),
            probes: Arc::clone(&probes),
            counters: Arc::clone(&counters),
            session: None,
            handshake: None,
            ingest_mark: (0, Instant::now()),
        };
        RUNTIME.spawn(delivery.run(queue));
        Arc::new(MuxHost {
            inner: Arc::new(HostInner {
                config,
                signer,
                client,
                notices: tx,
                shared: Mutex::new(Shared::default()),
                subs,
                probes,
                next_sub_id: AtomicU64::new(1),
                counters,
                reconnects: AtomicU64::new(0),
                trace,
                pdu_trace,
                alive: watch::channel(()).0,
            }),
        })
    }

    /// Starts the connect/reconnect supervisor; a no-op while one is running. After a terminal
    /// state or `disconnect()` it starts a fresh one (e.g. once the app pinned the offered key).
    pub fn connect(&self) {
        start_supervisor(&self.inner);
    }

    /// §4.6 foreground. Live session: codec `Ping`; a `Pong` within [`RESUME_PROBE_TIMEOUT`]
    /// (10 s) → `Alive` and a `ListPanes` resync, else the session is torn down and reconnected
    /// at once (`Reconnecting`). No live session: starts the supervisor or cuts its backoff short,
    /// leaving a connect attempt in flight to finish (`Connecting`). After a terminal state (host
    /// key unknown or changed, auth failed, codec mismatch, a record that cannot be used, a TCP
    /// connect that got no answer) it does nothing: that waits for `connect()` (§4.6, §6.3).
    pub fn resume(&self) {
        let inner = &self.inner;
        let mut sh = inner.shared.lock();
        let ctl = sh.ctl.clone().filter(|c| c.running());
        let Some(ctl) = ctl else {
            if sh.terminal {
                return;
            }
            drop(sh);
            inner.notify(Notice::Resume(ResumeOutcome::Connecting));
            start_supervisor(inner);
            return;
        };
        let Some(gen) = sh.session else {
            drop(sh);
            inner.notify(Notice::Resume(ResumeOutcome::Connecting));
            ctl.wake.notify_one();
            return;
        };
        sh.next_probe += 1;
        let id = sh.next_probe;
        drop(sh);
        let (reply_tx, reply_rx) = oneshot::channel();
        inner.probes.lock().insert(id, reply_tx);
        inner.client.probe(id);
        let inner = Arc::clone(inner);
        RUNTIME.spawn(async move {
            let reply = match tokio::time::timeout(RESUME_PROBE_TIMEOUT, reply_rx).await {
                Ok(Ok(rtt_ms)) => Ok(rtt_ms),
                Ok(Err(_)) => Err("the session ended during the resume probe".to_string()),
                Err(_) => Err(format!(
                    "resume probe: no Pong within {} ms",
                    RESUME_PROBE_TIMEOUT.as_millis()
                )),
            };
            match reply {
                Ok(rtt_ms) => {
                    inner.notify(Notice::Resume(ResumeOutcome::Alive { rtt_ms }));
                    inner.client.resync();
                }
                Err(reason) => {
                    inner.probes.lock().remove(&id);
                    inner.notify(Notice::Resume(ResumeOutcome::Reconnecting {
                        reason: reason.clone(),
                    }));
                    *ctl.kick.lock() = Some((gen, reason));
                    ctl.wake.notify_one();
                }
            }
        });
    }

    /// §4.6 `NWPathMonitor` change: the same probe-or-reconnect as [`MuxHost::resume`].
    pub fn network_changed(&self) {
        self.resume();
    }

    /// Stops the supervisor and closes the connection gracefully (SSH_MSG_DISCONNECT, then the
    /// socket, bounded ~1 s each). `on_state(Closed)` follows once it is fully closed; at once if
    /// nothing was running.
    pub fn disconnect(&self) {
        if !self.stop_supervisor() {
            self.inner.state(HostState::Closed);
        }
    }

    /// Subscribes `pane` (§4.4). A later subscribe for the same pane replaces `sink`, and makes
    /// the older handle's `cancel` a no-op. Subscriptions persist across reconnects.
    pub fn subscribe(
        &self,
        pane: u64,
        lod: Lod,
        max_hz: f32,
        sink: Arc<dyn FrameSink>,
    ) -> Arc<PaneSubscription> {
        let id = self.inner.next_sub_id.fetch_add(1, Ordering::Relaxed);
        let mut subs = self.inner.subs.lock();
        subs.insert(pane, SubEntry { id, sink });
        self.inner.client.subscribe(pane, lod.into(), max_hz);
        drop(subs);
        Arc::new(PaneSubscription {
            host: Arc::clone(&self.inner),
            pane,
            id,
        })
    }

    /// §4.7: the pane was viewed; clears its marks.
    pub fn mark_seen(&self, pane: u64) {
        self.inner.client.mark_seen(pane);
    }

    /// §5: asks for the pixels of image `id`, which `pane`'s rows place; they arrive through
    /// [`HostObserver::on_image`]. A request waits until a row showing `id` was encoded; a
    /// request or its reply can be lost (a reconnect, too many waiting), so the app asks again
    /// while it still needs the image.
    pub fn request_image(&self, pane: u64, id: u64) {
        self.inner.client.request_image(pane, id);
    }

    // Input (§4.3, §6.6). These return at once. They queue into the client under its lock in
    // call order, so keystrokes reach the mux in the order they were typed.

    /// Adds `pane` to the armed panes (§6.6, §7.7: one input grant per pane). Idempotent; every
    /// other armed pane stays armed. The core holds the grant until [`MuxHost::disarm_input`]
    /// of that pane or [`MuxHost::disarm_all_input`], across reconnects. Arming alone sends
    /// nothing: the session sends `SetClientId` once, right before its first input or action
    /// PDU (§4.3).
    pub fn arm_input(&self, pane: u64) {
        self.inner.client.arm_input(pane);
    }

    /// Drops `pane`'s grant and discards the input queued under it that is not sent yet; other
    /// armed panes stay armed.
    pub fn disarm_input(&self, pane: u64) {
        self.inner.client.disarm_input(pane);
    }

    /// [`MuxHost::disarm_input`] for every armed pane.
    pub fn disarm_all_input(&self) {
        self.inner.client.disarm_all_input();
    }

    /// One input message for `pane`. False, and nothing sent, unless input is armed for `pane`
    /// and a session is live; also false for a `KeyName::Char` that is not exactly one scalar,
    /// for a `KeyName::Function` outside F1–F24, and for an [`InputItem::Wheel`] unless the
    /// pane's latest render push or frame in this session had `mouse_grabbed` (§7.3).
    pub fn send_input(&self, pane: u64, item: InputItem) -> bool {
        match item.into_mux() {
            Some(req) => self.inner.client.send_input(pane, req),
            None => false,
        }
    }

    /// `items` under a one-shot grant for exactly these messages (a key-row tap, §6.6), whether
    /// or not input is armed. False, and nothing sent, when no session is live, any item is
    /// invalid, or any item is an [`InputItem::Wheel`] (wheel input needs armed input, §7.3).
    pub fn send_input_once(&self, pane: u64, items: Vec<InputItem>) -> bool {
        let reqs: Option<Vec<_>> = items.into_iter().map(InputItem::into_mux).collect();
        match reqs {
            Some(reqs) => self.inner.client.send_input_once(pane, reqs),
            None => false,
        }
    }

    // Actions (§7.10). Each returns its id at once (one sequence per host); the reply arrives as
    // `HostObserver::on_action_result` with that id. With no live session it fails with
    // "not connected".

    /// `wezterm cli spawn --window-id <window_id> --cwd <cwd>`: a new tab in that window;
    /// `workspace` is the window's workspace.
    pub fn spawn_tab(
        &self,
        window_id: u64,
        workspace: String,
        cwd: Option<String>,
        cols: u16,
        rows: u16,
    ) -> u64 {
        self.inner.client.action(ActionRequest::SpawnTab {
            window_id,
            workspace,
            cwd,
            cols,
            rows,
        })
    }

    /// `wezterm cli spawn --new-window --workspace <workspace> --cwd <cwd>`.
    pub fn spawn_workspace(
        &self,
        workspace: String,
        cwd: Option<String>,
        cols: u16,
        rows: u16,
    ) -> u64 {
        self.inner.client.action(ActionRequest::SpawnWorkspace {
            workspace,
            cwd,
            cols,
            rows,
        })
    }

    /// `wezterm cli split-pane --pane-id <pane> --right|--bottom`.
    pub fn split_pane(&self, pane: u64, direction: SplitDirection) -> u64 {
        self.inner.client.action(ActionRequest::SplitPane {
            pane,
            direction: direction.into(),
        })
    }

    /// `wezterm cli kill-pane --pane-id <pane>`.
    pub fn kill_pane(&self, pane: u64) -> u64 {
        self.inner.client.action(ActionRequest::KillPane { pane })
    }

    /// `wezterm cli set-tab-title --tab-id <tab_id> <title>`.
    pub fn rename_tab(&self, tab_id: u64, title: String) -> u64 {
        self.inner
            .client
            .action(ActionRequest::RenameTab { tab_id, title })
    }

    /// `wezterm cli rename-workspace --workspace <old> <new>`.
    pub fn rename_workspace(&self, old: String, new: String) -> u64 {
        self.inner
            .client
            .action(ActionRequest::RenameWorkspace { old, new })
    }

    /// Resize to phone (§10.6): `wezterm cli zoom-pane --pane-id <pane> --zoom`, then, once the
    /// mux answered it and the tab has been quiet for 500 ms (at most 3 s after the reply), a
    /// `Resize` of that pane to `cols`×`rows`; one result, after the resize and a pane list that
    /// shows it. One more pane list follows about 1 s after the result, so a desktop client that
    /// overwrites the size shows in the model. Fails, sending nothing, unless `cols` and `rows`
    /// are non-zero and the latest pane list shows `pane` as the active pane of `tab_id` with no
    /// zoomed pane in that tab. The held `Resize` is dropped unsent, and the action fails, when a
    /// [`MuxHost::restore_pane_size`] of the pane goes out first or a pane list shows the tab
    /// unzoomed meanwhile. A failure after the zoom went out that leaves the pane zoomed says it
    /// "stays zoomed". Asking the user first, naming E6 (some programs duplicate their scrollback
    /// on a resize), is the app's job.
    pub fn resize_to_phone(&self, tab_id: u64, pane: u64, cols: u16, rows: u16) -> u64 {
        self.inner.client.action(ActionRequest::ResizeToPhone {
            tab_id,
            pane,
            cols,
            rows,
        })
    }

    /// The restore of [`MuxHost::resize_to_phone`] (§10.6):
    /// `wezterm cli zoom-pane --pane-id <pane> --unzoom`. The mux unzooms the tab only if
    /// `pane` is its zoomed pane. A resize to phone of the pane whose `Resize` has not gone out
    /// fails without it.
    pub fn restore_pane_size(&self, tab_id: u64, pane: u64) -> u64 {
        self.inner
            .client
            .action(ActionRequest::RestorePaneSize { tab_id, pane })
    }

    /// `wezterm cli activate-pane --pane-id <pane>` on its own short-lived session (§4.3,
    /// §7.10 "Show on desktop leaves no trace"): a second channel on the live SSH connection,
    /// closed as soon as the mux answers (or after 5 s).
    pub fn show_on_desktop(&self, pane: u64) -> u64 {
        let inner = &self.inner;
        let id = inner.client.allocate_action_id();
        let Some(side) = inner.shared.lock().side.clone() else {
            inner
                .client
                .report_action_result(id, Err("not connected".into()));
            return id;
        };
        let inner = Arc::clone(inner);
        RUNTIME.spawn(async move {
            let result = run_side_session(&inner, side, pane).await;
            inner
                .client
                .report_action_result(id, result.map(|()| ActionOutcome::Done));
        });
        id
    }

    /// §10.5 image paste: writes `data` to `directory/file_name` on the host through one exec
    /// channel on the live SSH connection (§6.2, never a second connection; the fixed command
    /// and why it is safe: [`crate::upload`]). Nothing is sent to the mux (§4.3). Then
    /// `observer.on_upload_result` is called once, from the core's runtime; `path` is the file's
    /// absolute path on the host. Fails without opening a channel when the inputs are invalid
    /// (`directory` absolute or `~/…`; `file_name` `[A-Za-z0-9][A-Za-z0-9._-]{0,127}`; 1 byte to
    /// 25 MiB of `data`) or when no session is live ("not connected"; this never connects).
    /// Bounded by 60 s. Each upload logs one `on_ssh_event` line: bytes, directory, ok, elapsed.
    /// While it runs, the mux session's liveness deadlines are held off
    /// ([`MuxClient::hold_liveness`]): on a slow uplink the upload's bytes queue ahead of the mux
    /// channel's Ping and writes on the shared connection, and must not end the session.
    pub fn upload_file(
        &self,
        directory: String,
        file_name: String,
        data: Vec<u8>,
        observer: Arc<dyn UploadObserver>,
    ) {
        let inner = Arc::clone(&self.inner);
        let connection = inner
            .shared
            .lock()
            .side
            .as_ref()
            .map(|side| (Arc::clone(&side.handle), side.via.clone()));
        RUNTIME.spawn(async move {
            let started = Instant::now();
            let bytes = data.len();
            let host = connection
                .as_ref()
                .map_or(inner.config.ssh_host.clone(), |(_, via)| via.clone());
            let result = match (upload::validate(&directory, &file_name, bytes), connection) {
                (Err(reason), _) => Err(reason),
                (Ok(()), None) => Err("not connected".to_string()),
                (Ok(()), Some((handle, _))) => {
                    let _hold = inner.client.hold_liveness();
                    upload::upload(handle, &directory, &file_name, data).await
                }
            };
            let elapsed_ms = started.elapsed().as_millis();
            inner.notify(Notice::Ssh(match &result {
                Ok(_) => format!(
                    "upload bytes={bytes} dir={directory:?} ok=true elapsed_ms={elapsed_ms} host={host}"
                ),
                Err(reason) => format!(
                    "upload bytes={bytes} dir={directory:?} ok=false elapsed_ms={elapsed_ms} host={host} reason={reason}"
                ),
            }));
            observer.on_upload_result(match result {
                Ok(path) => UploadResult {
                    ok: true,
                    path,
                    message: String::new(),
                },
                Err(message) => UploadResult {
                    ok: false,
                    path: String::new(),
                    message,
                },
            });
        });
    }

    /// §4.9 browser login: listens on the device's loopback addresses (`127.0.0.1` and `::1`) on
    /// each of `ports`, and pipes each accepted connection through one `direct-tcpip` channel to
    /// `localhost` on the same port on the host, over the live SSH connection (§6.2: never a
    /// second connection; an accepted connection waits up to 15 s for one). A port already taken
    /// on the device is skipped and the others still listen. Nothing is sent to the mux (§4.3).
    /// `observer` gets `Listening` or `Failed` (no port, port 0, or nothing could bind), then
    /// `Served` once a forwarded response came back, and `Ended` when it stops: on
    /// [`LoopbackForward::stop`] or drop, when this host is dropped, or after 5 minutes. Each
    /// forward and connection logs `on_ssh_event` lines; the forwarded bytes are never logged.
    pub fn forward_loopback(
        &self,
        ports: Vec<u16>,
        observer: Arc<dyn LoopbackForwardObserver>,
    ) -> Arc<LoopbackForward> {
        loopback_forward::start(Arc::downgrade(&self.inner), ports, observer)
    }

    /// §7.12 places: runs `program` (the host record's places program, absolute or `~/…`) with
    /// no arguments through one exec channel on the live SSH connection (§6.2, never a second
    /// connection; the fixed command and why it is safe: [`crate::places`]). Nothing is sent to
    /// the mux (§4.3). Then `observer.on_places_result` is called once, from the core's runtime,
    /// with the program's stdout. Fails without opening a channel when the path is invalid or no
    /// session is live ("not connected"; this never connects). Bounded by 10 s. Each run logs
    /// one `on_ssh_event` line: ok, output bytes, elapsed.
    pub fn list_places(&self, program: String, observer: Arc<dyn PlacesObserver>) {
        let inner = Arc::clone(&self.inner);
        let connection = inner
            .shared
            .lock()
            .side
            .as_ref()
            .map(|side| (Arc::clone(&side.handle), side.via.clone()));
        RUNTIME.spawn(async move {
            let started = Instant::now();
            let host = connection
                .as_ref()
                .map_or(inner.config.ssh_host.clone(), |(_, via)| via.clone());
            let result = match (places::validate(&program), connection) {
                (Err(reason), _) => Err(reason),
                (Ok(()), None) => Err("not connected".to_string()),
                (Ok(()), Some((handle, _))) => places::list(handle, &program).await,
            };
            let elapsed_ms = started.elapsed().as_millis();
            inner.notify(Notice::Ssh(match &result {
                Ok(output) => format!(
                    "places bytes={} ok=true elapsed_ms={elapsed_ms} host={host}",
                    output.len()
                ),
                Err(reason) => format!(
                    "places ok=false elapsed_ms={elapsed_ms} host={host} reason={reason}"
                ),
            }));
            observer.on_places_result(match result {
                Ok(output) => PlacesResult {
                    ok: true,
                    output,
                    message: String::new(),
                },
                Err(message) => PlacesResult {
                    ok: false,
                    output: String::new(),
                    message,
                },
            });
        });
    }

    pub fn stats(&self) -> CoreStats {
        let inner = &self.inner;
        let s = inner.client.stats();
        let c = &inner.counters;
        let (phys_footprint_bytes, resident_bytes) = metrics::memory();
        let (core_cpu_s, core_threads) = metrics::core_threads_cpu();
        CoreStats {
            mux_bytes_in: s.bytes_in,
            mux_bytes_out: s.bytes_out,
            tcp_bytes_in: c.tcp_bytes_in.load(Ordering::Relaxed),
            tcp_bytes_out: c.tcp_bytes_out.load(Ordering::Relaxed),
            pdus_in: s.pdus_in,
            pushes_full: s.pushes_full,
            pushes_head: s.pushes_head,
            frames_out: s.frames_out,
            frame_bytes_out: s.frame_bytes_out,
            skipped_frames: s.skipped_frames,
            fell_behind: s.fell_behind,
            kex_count: c.kex_count.load(Ordering::Relaxed),
            rekey_count: c.rekey_count.load(Ordering::Relaxed),
            reconnects: inner.reconnects.load(Ordering::Relaxed),
            core_cpu_s,
            process_cpu_s: metrics::process_cpu(),
            phys_footprint_bytes,
            resident_bytes,
            core_threads,
        }
    }
}

impl MuxHost {
    /// Tells a running supervisor to stop; it reports `Closed` when it exits (see `supervise`).
    /// False if none was running.
    fn stop_supervisor(&self) -> bool {
        let sh = self.inner.shared.lock();
        match sh.ctl.as_ref().filter(|c| !c.exited.load(Ordering::SeqCst)) {
            Some(ctl) => {
                ctl.stop.store(true, Ordering::SeqCst);
                ctl.wake.notify_one();
                true
            }
            None => false,
        }
    }
}

impl Drop for MuxHost {
    fn drop(&mut self) {
        self.stop_supervisor();
    }
}

fn start_supervisor(inner: &Arc<HostInner>) {
    let mut sh = inner.shared.lock();
    if sh.ctl.as_ref().is_some_and(|c| c.running()) {
        return;
    }
    sh.terminal = false;
    // A previous supervisor may still be closing its connection: the new one waits for it, so
    // the client never runs two sessions at once.
    let previous = sh.task.take();
    let ctl = Arc::new(Ctl::default());
    sh.ctl = Some(Arc::clone(&ctl));
    sh.task = Some(RUNTIME.spawn(supervise(Arc::clone(inner), ctl, previous)));
}

/// The §4.3 side session behind [`MuxHost::show_on_desktop`]: opens a second channel on the
/// live connection, runs `SetFocusedPane` on it with the host's PDU trace (after a
/// `# session start … side=show-on-desktop` marker), and closes the channel by dropping it as
/// soon as the side session returns.
async fn run_side_session(
    inner: &HostInner,
    side: Arc<SideOpener>,
    pane: u64,
) -> Result<(), String> {
    let stream = tokio::time::timeout(
        SIDE_OPEN_TIMEOUT,
        ssh::open_side_channel(&side.handle, &inner.config, side.transport),
    )
    .await
    .map_err(|_| {
        format!(
            "opening the side channel: no answer within {} s",
            SIDE_OPEN_TIMEOUT.as_secs()
        )
    })??;
    let (via, transport) = (side.via.clone(), side.transport);
    // Only the supervisor keeps the handle, so it can close the connection in full.
    drop(side);
    if let Some(trace) = &inner.trace {
        trace.write_side_session_header(
            &via,
            inner.config.port,
            transport,
            &inner.config.socket_path,
            "show-on-desktop",
        );
    }
    let (reader, writer) = tokio::io::split(stream);
    iwez_mux::show_on_desktop(reader, writer, pane, inner.pdu_trace.clone()).await
}

// ------------------------------------------------------------------ PaneSubscription

#[derive(uniffi::Object)]
pub struct PaneSubscription {
    host: Arc<HostInner>,
    pane: u64,
    id: u64,
}

impl PaneSubscription {
    /// Runs `f` under the subscription table lock if this handle is still the pane's current
    /// subscription.
    fn if_current(&self, f: impl FnOnce(&mut HashMap<u64, SubEntry>)) {
        let mut subs = self.host.subs.lock();
        if subs.get(&self.pane).is_some_and(|s| s.id == self.id) {
            f(&mut subs);
        }
    }
}

#[uniffi::export]
impl PaneSubscription {
    /// Changes level of detail and rate.
    pub fn update(&self, lod: Lod, max_hz: f32) {
        self.if_current(|_| self.host.client.subscribe(self.pane, lod.into(), max_hz));
    }

    /// Requests `count` rows above stable row `before_row`; the reply arrives on this
    /// subscription's sink as a frame with `FRAME_SCROLLBACK` set.
    pub fn fetch_scrollback(&self, before_row: i64, count: u16) {
        self.if_current(|_| self.host.client.scrollback(self.pane, before_row, count));
    }

    /// Ends the subscription (also runs on drop). A no-op once a later subscribe replaced it.
    pub fn cancel(&self) {
        self.if_current(|subs| {
            subs.remove(&self.pane);
            self.host.client.unsubscribe(self.pane);
        });
    }
}

impl Drop for PaneSubscription {
    fn drop(&mut self) {
        self.cancel();
    }
}

// ------------------------------------------------------------------ supervisor

/// How a running session was left.
enum Left {
    Ended(SessionEnd),
    Stopped,
    Kicked(String),
}

/// Connect → run → on loss or a failed resume probe, reconnect with backoff (§4.6); terminal
/// states and `disconnect()` end it. Every SSH connection it opens is closed with [`ssh::close`],
/// and every close has finished before it reports `Closed`.
async fn supervise(
    inner: Arc<HostInner>,
    ctl: Arc<Ctl>,
    previous: Option<tokio::task::JoinHandle<()>>,
) {
    if let Some(previous) = previous {
        let _ = previous.await;
    }
    let mut closing = Vec::new();
    let terminal = run_supervisor(&inner, &ctl, &mut closing).await;
    if terminal {
        // A terminal state is final at once: `resume` leaves it alone, and `connect` starts a
        // new supervisor, which waits for this task and so for the closes below.
        let mut sh = inner.shared.lock();
        if !ctl.stopped() {
            ctl.exited.store(true, Ordering::SeqCst);
            sh.terminal = true;
        }
    }
    // Each close is bounded (`ssh::close`).
    for close in closing {
        let _ = close.await;
    }
    let sh = inner.shared.lock();
    if !ctl.exited.swap(true, Ordering::SeqCst) && ctl.stopped() {
        inner.state(HostState::Closed);
    }
    drop(sh);
}

/// Returns true when it ended in a terminal state. `closing` receives the closes of ended
/// connections that run while it reconnects.
async fn run_supervisor(
    inner: &Arc<HostInner>,
    ctl: &Arc<Ctl>,
    closing: &mut Vec<tokio::task::JoinHandle<()>>,
) -> bool {
    let events = inner.ssh_events();
    let mut backoff = Backoff::default();
    // First failure since the host was last live (the Board's "offline · 12 m").
    let mut offline_since: Option<u64> = None;
    // Set when a resume arrived while no wait was listening for it.
    let mut skip_backoff = false;
    // Probes the path after a session lost to a stall (§4.6). Kept until a connection is
    // established again or the supervisor ends; dropping it stops the probes.
    let mut outage: Option<crate::stall::PathProbes> = None;
    loop {
        if ctl.stopped() {
            return false;
        }
        let delay = backoff.delay();
        if !delay.is_zero() && !std::mem::take(&mut skip_backoff) {
            tokio::select! {
                _ = tokio::time::sleep(delay) => {}
                _ = ctl.wake.notified() => {}
            }
            if ctl.stopped() {
                return false;
            }
        }
        skip_backoff = false;

        let attempt = backoff.attempt();
        let started = Instant::now();
        let on_try = |via: &str| {
            inner.state(HostState::Connecting {
                attempt,
                via: via.to_string(),
            })
        };
        let (result, tailscale_down) = {
            let connecting = ssh::establish(
                &inner.config,
                &inner.signer,
                &inner.counters,
                &events,
                &on_try,
            );
            tokio::pin!(connecting);
            loop {
                tokio::select! {
                    r = &mut connecting => break r,
                    // Only `disconnect` abandons a connect attempt; a resume lets it finish and
                    // cuts the backoff before the next one short.
                    _ = ctl.wake.notified() => {
                        if ctl.stopped() {
                            return false;
                        }
                        skip_backoff = true;
                    }
                }
            }
        };
        let est = match result {
            Ok(est) => {
                // The path works again: the previous loss's probes stop.
                drop(outage.take());
                est
            }
            Err(e) => {
                if let Some(state) = e.terminal_state() {
                    inner.state(state);
                    return true;
                }
                let since_unix_ms = *offline_since.get_or_insert_with(unix_ms);
                inner.state(HostState::Offline {
                    reason: e.to_string(),
                    since_unix_ms,
                    will_retry: true,
                    tailscale_down,
                });
                backoff.failed();
                continue;
            }
        };

        let gen = {
            let mut sh = inner.shared.lock();
            // `disconnect` sets `stop` before waking; never start a session after it.
            if ctl.stopped() {
                None
            } else {
                sh.next_gen += 1;
                sh.session = Some(sh.next_gen);
                sh.session
            }
        };
        let Some(gen) = gen else {
            ssh::close(est.handle, &events, &est.via).await;
            return false;
        };
        // Side sessions (§4.3) open their channel on this connection while its session runs.
        let handle = Arc::new(est.handle);
        let diag = est.diag;
        // One probe round while the path works (§4.6), aborted if the session ends first.
        let _baseline = crate::stall::PathProbes::baseline(Arc::clone(&events), diag.peer);
        inner.shared.lock().side = Some(Arc::new(SideOpener {
            handle: Arc::clone(&handle),
            via: est.via.clone(),
            transport: est.transport,
        }));
        if let Some(trace) = &inner.trace {
            trace.write_session_header(
                &est.via,
                inner.config.port,
                est.transport,
                &inner.config.socket_path,
            );
        }
        let reached_live = Arc::new(AtomicBool::new(false));
        let (ack_tx, ack_rx) = oneshot::channel();
        inner.notify(Notice::SessionStart(SessionStart {
            via: est.via.clone(),
            transport: est.transport,
            started,
            reached_live: Arc::clone(&reached_live),
            ack: ack_tx,
        }));
        // The delivery task has registered the session before its first event can exist.
        let _ = ack_rx.await;

        let (reader, writer) = tokio::io::split(est.stream);
        let left = {
            let session = inner.client.run_session(reader, writer);
            tokio::pin!(session);
            let left = loop {
                tokio::select! {
                    // Session first: `close()` only ends a session that has started running.
                    biased;
                    end = &mut session => break Left::Ended(end),
                    _ = ctl.wake.notified() => {
                        if ctl.stopped() {
                            break Left::Stopped;
                        }
                        if let Some(reason) = ctl.take_kick(gen) {
                            break Left::Kicked(reason);
                        }
                    }
                }
            };
            if !matches!(left, Left::Ended(_)) {
                inner.client.close();
                // Dropping a session that does not return in time is safe (MuxClient resets).
                let _ = tokio::time::timeout(SESSION_CLOSE_TIMEOUT, &mut session).await;
            }
            left
        };
        {
            let mut sh = inner.shared.lock();
            sh.session = None;
            sh.side = None;
        }
        inner.probes.lock().clear();

        let stalled = matches!(left, Left::Kicked(_) | Left::Ended(SessionEnd::Eof(_)));
        let reason = match left {
            Left::Stopped => {
                ssh::close_shared(handle, &events, &est.via).await;
                return false;
            }
            Left::Ended(SessionEnd::CodecMismatch { server_version }) => {
                ssh::close_shared(handle, &events, &est.via).await;
                inner.state(HostState::CodecMismatch {
                    server_version,
                    client_version: iwez_mux::CODEC_VERSION as u32,
                });
                return true;
            }
            Left::Kicked(reason) => {
                backoff.reset();
                reason
            }
            Left::Ended(SessionEnd::Closed) => "session closed".to_string(),
            Left::Ended(SessionEnd::Eof(reason)) => format!("connection lost: {reason}"),
            Left::Ended(SessionEnd::FellBehind(reason)) => format!("fell behind: {reason}"),
            Left::Ended(SessionEnd::Protocol(reason)) => format!("protocol error: {reason}"),
        };
        if stalled {
            // Read before the close below writes to the socket.
            (events)(crate::stall::describe_loss(&diag, &reason));
            let watch = crate::stall::PathProbes::outage(Arc::clone(&events), diag.peer);
            drop(outage.replace(watch));
        }
        // The reconnect does not wait for the old connection to close; `supervise` does.
        let close_events = Arc::clone(&events);
        closing.retain(|close| !close.is_finished());
        closing.push(tokio::spawn(async move {
            ssh::close_shared(handle, &close_events, &est.via).await
        }));

        let was_live = {
            let barrier = session_went_live(&inner.notices, &reached_live);
            tokio::pin!(barrier);
            loop {
                tokio::select! {
                    live = &mut barrier => break live,
                    _ = ctl.wake.notified() => {
                        if ctl.stopped() {
                            return false;
                        }
                        // A resume while the barrier waits cuts the next backoff short.
                        skip_backoff = true;
                    }
                }
            }
        };
        if was_live {
            offline_since = None;
            backoff.reset();
            inner.reconnects.fetch_add(1, Ordering::Relaxed);
        } else {
            backoff.failed();
        }
        let since_unix_ms = *offline_since.get_or_insert_with(unix_ms);
        inner.state(HostState::Offline {
            reason,
            since_unix_ms,
            will_retry: true,
            tailscale_down,
        });
    }
}

/// Whether the session that just ended went live. `run_session` has queued every event of that
/// session before it returned; the delivery task delivers all queued events before it handles a
/// notice, so once it acknowledges this barrier `reached_live` is final for that session.
async fn session_went_live(notices: &NoticeTx, reached_live: &AtomicBool) -> bool {
    let (ack_tx, ack_rx) = oneshot::channel();
    notices.send(Notice::SessionEnded(ack_tx));
    let _ = ack_rx.await;
    reached_live.load(Ordering::SeqCst)
}

// ------------------------------------------------------------------ delivery

/// The live session as the delivery task sees it.
struct DeliverySession {
    via: String,
    transport: &'static str,
    started: Instant,
    reached_live: Arc<AtomicBool>,
}

/// The one task that calls a host's observer and sinks (§4.8 ordering).
struct Delivery {
    observer: Arc<dyn HostObserver>,
    client: Arc<MuxClient>,
    subs: Subs,
    probes: Probes,
    counters: Arc<SshCounters>,
    session: Option<DeliverySession>,
    /// (codec, wezterm version) of the current session's handshake.
    handshake: Option<(u32, String)>,
    /// (tcp bytes in, when) at the previous ingest sample.
    ingest_mark: (u64, Instant),
}

impl Delivery {
    /// Runs until every notice sender (the host and its tasks) is gone and the notices are
    /// drained. The client's queue is drained before each notice, so a notice never overtakes
    /// events that were produced first.
    async fn run(mut self, notices: Arc<NoticeQueue>) {
        let client = Arc::clone(&self.client);
        loop {
            match notices.pop() {
                Popped::Notice(notice) => {
                    while let Some(ev) = client.try_next_event() {
                        self.event(ev);
                    }
                    self.notice(notice);
                    continue;
                }
                Popped::Done => return,
                Popped::Empty => {}
            }
            tokio::select! {
                biased;
                _ = notices.ready.notified() => {}
                ev = client.next_event() => self.event(ev),
            }
        }
    }

    fn notice(&mut self, notice: Notice) {
        match notice {
            Notice::State(state) => self.observer.on_state(state),
            Notice::SessionStart(s) => {
                self.session = Some(DeliverySession {
                    via: s.via,
                    transport: s.transport,
                    started: s.started,
                    reached_live: s.reached_live,
                });
                self.handshake = None;
                self.ingest_mark = (
                    self.counters.tcp_bytes_in.load(Ordering::Relaxed),
                    Instant::now(),
                );
                let _ = s.ack.send(());
            }
            Notice::SessionEnded(ack) => {
                self.session = None;
                let _ = ack.send(());
            }
            Notice::Ssh(line) => self.observer.on_ssh_event(line),
            Notice::Resume(outcome) => self.observer.on_resume(outcome),
            Notice::Warning(message) => self.observer.on_warning(message),
        }
    }

    fn event(&mut self, ev: Event) {
        let obs = &self.observer;
        match ev {
            Event::Handshake { codec, version } => self.handshake = Some((codec, version)),
            Event::Model {
                generation,
                workspaces,
            } => {
                // The session is live once its first model (the Board) is ready.
                if let Some(s) = &self.session {
                    if !s.reached_live.swap(true, Ordering::SeqCst) {
                        let (codec, wezterm_version) = self.handshake.clone().unwrap_or_default();
                        obs.on_state(HostState::Live {
                            wezterm_version,
                            codec,
                            via: s.via.clone(),
                            transport: s.transport.to_string(),
                            connect_ms: s.started.elapsed().as_secs_f64() * 1e3,
                        });
                    }
                }
                obs.on_model(generation, workspaces.into_iter().map(Into::into).collect());
            }
            Event::Title { pane, title } => obs.on_title(pane, title),
            Event::Activity(a) => obs.on_activity(a.into()),
            Event::Alert(a) => obs.on_alert(a.into()),
            Event::OpenUrl(o) => obs.on_open_url(o.into()),
            Event::Palette { pane, palette } => obs.on_palette(palette_to_ffi(pane, palette)),
            Event::Links { pane, links } => obs.on_links(
                pane,
                links
                    .into_iter()
                    .map(|l| PaneLink {
                        id: l.id,
                        url: l.url,
                    })
                    .collect(),
            ),
            Event::Image { pane, image } => obs.on_image(pane, image_to_ffi(image)),
            Event::Frame { pane, bytes } => {
                // Frames for a pane with no live subscription are dropped.
                let sink = self.subs.lock().get(&pane).map(|s| Arc::clone(&s.sink));
                if let Some(sink) = sink {
                    sink.on_frame(bytes);
                }
            }
            Event::PaneGone { pane } => obs.on_pane_gone(pane),
            Event::Warning(message) => obs.on_warning(message),
            Event::Ingest(sample) => {
                let now = Instant::now();
                let tcp = self.counters.tcp_bytes_in.load(Ordering::Relaxed);
                let (prev_tcp, prev_at) = std::mem::replace(&mut self.ingest_mark, (tcp, now));
                let secs = now.duration_since(prev_at).as_secs_f64();
                let tcp_bytes_per_s = if secs > 0.0 {
                    tcp.saturating_sub(prev_tcp) as f64 / secs
                } else {
                    0.0
                };
                obs.on_ingest(IngestSample {
                    bytes_per_s: sample.bytes_per_s,
                    messages_per_s: sample.messages_per_s,
                    tcp_bytes_per_s,
                    top_panes: sample
                        .top_panes
                        .into_iter()
                        .map(|p| IngestPane {
                            pane: p.pane,
                            bytes_per_s: p.bytes_per_s,
                        })
                        .collect(),
                });
            }
            Event::ProbeReply { id, rtt_ms } => {
                if let Some(reply) = self.probes.lock().remove(&id) {
                    let _ = reply.send(rtt_ms);
                }
            }
            Event::MarksDropped => obs.on_marks_dropped(),
            Event::ActionResult { id, result } => {
                obs.on_action_result(ActionResult::new(id, result))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn backoff_is_immediate_first_then_grows_to_the_cap() {
        let mut b = Backoff::default();
        assert_eq!(
            (b.attempt(), b.delay()),
            (1, Duration::ZERO),
            "the first attempt is immediate"
        );
        let mut delays = vec![];
        for _ in 0..8 {
            b.failed();
            delays.push(b.delay().as_millis());
        }
        assert_eq!(delays, [250, 500, 1000, 2000, 4000, 8000, 8000, 8000]);
        assert_eq!(b.attempt(), 9);
    }

    #[test]
    fn backoff_reset_restarts_at_an_immediate_attempt() {
        let mut b = Backoff::default();
        for _ in 0..5 {
            b.failed();
        }
        b.reset();
        assert_eq!(
            (b.attempt(), b.delay()),
            (1, Duration::ZERO),
            "retry at once after a live session"
        );
        b.failed();
        assert_eq!(
            b.delay(),
            Duration::from_millis(250),
            "then back off from 250 ms"
        );
    }

    #[test]
    fn kicks_only_hit_their_session() {
        let ctl = Ctl::default();
        *ctl.kick.lock() = Some((3, "no Pong".into()));
        assert_eq!(
            ctl.take_kick(4),
            None,
            "a kick for an older session is discarded"
        );
        assert_eq!(ctl.take_kick(3), None, "and consumed");
        *ctl.kick.lock() = Some((5, "no Pong".into()));
        assert_eq!(ctl.take_kick(5).as_deref(), Some("no Pong"));
    }

    /// Records every observer call that matters to the lifecycle, in delivery order.
    #[derive(Debug, Clone, PartialEq)]
    enum Seen {
        State(HostState),
        Resume(ResumeOutcome),
    }

    struct Recorder(std::sync::mpsc::Sender<Seen>);

    impl HostObserver for Recorder {
        fn on_state(&self, state: HostState) {
            let _ = self.0.send(Seen::State(state));
        }
        fn on_model(&self, _: u64, _: Vec<crate::MuxWorkspace>) {}
        fn on_title(&self, _: u64, _: String) {}
        fn on_activity(&self, _: crate::PaneActivity) {}
        fn on_marks_dropped(&self) {}
        fn on_alert(&self, _: crate::PaneAlert) {}
        fn on_open_url(&self, _: crate::OpenUrlRequest) {}
        fn on_palette(&self, _: crate::PanePalette) {}
        fn on_links(&self, _: u64, _: Vec<PaneLink>) {}
        fn on_image(&self, _: u64, _: crate::PaneImage) {}
        fn on_pane_gone(&self, _: u64) {}
        fn on_warning(&self, _: String) {}
        fn on_ingest(&self, _: IngestSample) {}
        fn on_resume(&self, outcome: ResumeOutcome) {
            let _ = self.0.send(Seen::Resume(outcome));
        }
        fn on_ssh_event(&self, _: String) {}
        fn on_action_result(&self, _: ActionResult) {}
    }

    struct NoSigner;

    #[async_trait::async_trait]
    impl SshSigner for NoSigner {
        fn public_key_sec1(&self) -> Vec<u8> {
            Vec::new()
        }
        async fn sign(&self, _: Vec<u8>) -> Result<Vec<u8>, crate::SignerError> {
            Err(crate::SignerError::Failed {
                message: "unused".into(),
            })
        }
    }

    /// A host whose port refuses connections, so its supervisor keeps retrying.
    fn unreachable_host() -> (Arc<MuxHost>, std::sync::mpsc::Receiver<Seen>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);
        let config = HostConfig {
            host_id: "test".into(),
            ssh_host: "127.0.0.1".into(),
            lan_host: None,
            port,
            user: "nobody".into(),
            pinned_host_key: None,
            socket_path: "/tmp/sock".into(),
            exec_wezterm_path: None,
            pdu_trace_path: None,
            client_name: "iWez (test)".into(),
        };
        let (tx, rx) = std::sync::mpsc::channel();
        (
            MuxHost::new(config, Arc::new(NoSigner), Arc::new(Recorder(tx))),
            rx,
        )
    }

    fn next(rx: &std::sync::mpsc::Receiver<Seen>) -> Seen {
        rx.recv_timeout(Duration::from_secs(10))
            .expect("an observer call within 10 s")
    }

    fn quiet(rx: &std::sync::mpsc::Receiver<Seen>, for_ms: u64) -> Vec<Seen> {
        std::thread::sleep(Duration::from_millis(for_ms));
        rx.try_iter().collect()
    }

    #[test]
    fn disconnect_while_retrying_reports_closed_once_and_stops_retrying() {
        let (host, rx) = unreachable_host();
        host.connect();
        assert!(matches!(
            next(&rx),
            Seen::State(HostState::Connecting { attempt: 1, .. })
        ));
        assert!(matches!(
            next(&rx),
            Seen::State(HostState::Offline {
                will_retry: true,
                ..
            })
        ));
        host.disconnect();
        loop {
            let seen = next(&rx);
            if seen == Seen::State(HostState::Closed) {
                break;
            }
            // An attempt already under way may still report before the stop lands.
            assert!(
                matches!(
                    seen,
                    Seen::State(HostState::Connecting { .. } | HostState::Offline { .. })
                ),
                "{seen:?}"
            );
        }
        // Longer than the next backoff steps (250 ms, 500 ms): no retry follows `Closed`.
        assert_eq!(quiet(&rx, 900), vec![], "nothing after Closed");
        drop(host);
        assert_eq!(
            quiet(&rx, 200),
            vec![],
            "dropping a closed host reports nothing"
        );
    }

    #[test]
    fn disconnect_with_nothing_running_reports_closed_at_once() {
        let (host, rx) = unreachable_host();
        host.disconnect();
        assert_eq!(next(&rx), Seen::State(HostState::Closed));
        assert_eq!(quiet(&rx, 200), vec![]);
    }

    #[test]
    fn resume_without_a_supervisor_reports_connecting_then_connects() {
        let (host, rx) = unreachable_host();
        host.resume();
        assert_eq!(next(&rx), Seen::Resume(ResumeOutcome::Connecting));
        assert!(matches!(
            next(&rx),
            Seen::State(HostState::Connecting { attempt: 1, .. })
        ));
        host.disconnect();
        while next(&rx) != Seen::State(HostState::Closed) {}
    }

    /// A mux that answers the handshake and the first `ListPanes`, then closes the stream.
    async fn mux_that_closes_after_the_model(stream: tokio::io::DuplexStream) {
        use iwez_mux::codec::{GetCodecVersionResponse, ListPanesResponse, Pdu};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let mut stream = stream;
        let mut buf = Vec::new();
        loop {
            // `Pdu::decode` on a cursor, then drain: `Pdu::stream_decode` moves the leftover
            // bytes with an overlapping `copy_nonoverlapping` when requests arrive together.
            // Only a request that has not fully arrived waits for more bytes; one that can
            // never decode panics, so the test fails at once instead of timing out.
            let mut cursor = std::io::Cursor::new(&buf[..]);
            let req = match Pdu::decode(&mut cursor) {
                Ok(req) => req,
                Err(err) => match err.root_cause().downcast_ref::<std::io::Error>() {
                    Some(io) if io.kind() == std::io::ErrorKind::UnexpectedEof => {
                        let mut chunk = [0u8; 4096];
                        match stream.read(&mut chunk).await {
                            Ok(0) | Err(_) => return,
                            Ok(n) => buf.extend_from_slice(&chunk[..n]),
                        }
                        continue;
                    }
                    _ => panic!("the client sent an undecodable request: {err:#}"),
                },
            };
            let used = cursor.position() as usize;
            buf.drain(..used);
            let (reply, last) = match req.pdu {
                Pdu::GetCodecVersion(_) => (
                    Pdu::GetCodecVersionResponse(GetCodecVersionResponse {
                        codec_vers: iwez_mux::CODEC_VERSION,
                        version_string: "scripted".into(),
                        executable_path: "/scripted".into(),
                        config_file_path: None,
                    }),
                    false,
                ),
                Pdu::ListPanes(_) => (
                    Pdu::ListPanesResponse(ListPanesResponse {
                        tabs: vec![],
                        tab_titles: vec![],
                        window_titles: Default::default(),
                    }),
                    true,
                ),
                _ => continue,
            };
            let mut out = vec![];
            reply.encode(&mut out, req.serial).unwrap();
            stream.write_all(&out).await.unwrap();
            if last {
                return;
            }
        }
    }

    /// §4.6 "retry immediately" after a live session must not depend on how far the delivery
    /// task got: here the session ends before the delivery task has run at all.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_session_that_went_live_counts_as_live_even_if_delivery_lags() {
        let client = MuxClient::new(ClientConfig::default());
        let (ours, theirs) = tokio::io::duplex(64 * 1024);
        tokio::spawn(mux_that_closes_after_the_model(theirs));
        let (reader, writer) = tokio::io::split(ours);
        let end = client.run_session(reader, writer).await;
        assert!(matches!(end, SessionEnd::Eof(_)), "{end:?}");

        // No delivery task has run yet, so the session's Model is still queued in the client.
        let reached_live = Arc::new(AtomicBool::new(false));

        let queue = Arc::new(NoticeQueue::default());
        let notices = NoticeTx::new(&queue);
        let (tx, rx) = std::sync::mpsc::channel();
        let delivery = Delivery {
            observer: Arc::new(Recorder(tx)),
            client: Arc::clone(&client),
            subs: Arc::default(),
            probes: Arc::default(),
            counters: Arc::default(),
            session: Some(DeliverySession {
                via: "scripted".into(),
                transport: "streamlocal",
                started: Instant::now(),
                reached_live: Arc::clone(&reached_live),
            }),
            handshake: None,
            ingest_mark: (0, Instant::now()),
        };
        tokio::spawn(delivery.run(queue));

        assert!(session_went_live(&notices, &reached_live).await);
        assert!(
            matches!(rx.try_recv(), Ok(Seen::State(HostState::Live { .. }))),
            "Live was delivered before the barrier was acknowledged"
        );
    }
}
