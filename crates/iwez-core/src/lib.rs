//! iwez-core: the phone-direct Rust core behind UniFFI (DESIGN §4.1, §4.5–§4.6, §4.8).
//!
//! * ONE process-lifetime tokio runtime ([`runtime`]) with 2 workers. Every export is a sync
//!   function; anything that waits runs on the runtime. There are no UniFFI async exports, so no
//!   Swift-cancellation semantics to get wrong: every stream has an explicit `cancel`/`disconnect`.
//! * Per host, a [`MuxHost`]: russh (pinned host key, [`SshSigner`] user key) → direct-streamlocal
//!   to the mux socket, or the validated exec fallback (§3.2) → [`iwez_mux::MuxClient`].
//! * All of a host's [`HostObserver`] and [`FrameSink`] calls come sequentially from one delivery
//!   task per host (§4.8 ordering), never from the caller's thread.
//! * M1 (§10.4) adds input and actions: input PDUs only while input is armed for a pane (each
//!   armed pane has its own grant, §7.7) or for a one-shot key (§6.6), action PDUs one per
//!   action (§7.10), `SetFocusedPane` only on its own short-lived channel (§4.3). Everything
//!   else the core sends is a §4.3 read PDU. M2 adds wheel-only `SendMouseEvent` for armed
//!   panes that grabbed the mouse (§4.3, §7.3).

use iwez_proto as p;
use std::sync::LazyLock;

mod exec;
mod host;
mod loopback_forward;
pub mod metrics;
mod notice;
mod places;
mod ssh;
mod stall;
mod test_conn;
mod trace;
mod upload;

pub use host::{MuxHost, PaneSubscription};
pub use loopback_forward::{LoopbackForward, LoopbackForwardEvent, LoopbackForwardObserver};
pub use ssh::{exec_proxy_command, host_key_fingerprint};
pub use test_conn::test_connection;

uniffi::setup_scaffolding!();

// ------------------------------------------------------------------ runtime

static RUNTIME: LazyLock<tokio::runtime::Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .max_blocking_threads(2)
        .thread_name("iwez-core")
        .on_thread_start(metrics::register_current_thread)
        .on_thread_stop(metrics::unregister_current_thread)
        .enable_all()
        .build()
        .expect("tokio runtime")
});

/// The core's runtime. Rust-only (the macOS harness blocks on it); Swift never sees it.
pub fn runtime() -> &'static tokio::runtime::Runtime {
    &RUNTIME
}

// ------------------------------------------------------------------ foreign traits

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum SignerError {
    #[error("signer failed: {message}")]
    Failed { message: String },
}

impl From<uniffi::UnexpectedUniFFICallbackError> for SignerError {
    fn from(e: uniffi::UnexpectedUniFFICallbackError) -> Self {
        SignerError::Failed { message: e.reason }
    }
}

/// The device's user key (Secure Enclave on a device, a software key elsewhere; §6.3).
/// Only ecdsa-sha2-nistp256 is supported.
#[uniffi::export(with_foreign)]
#[async_trait::async_trait]
pub trait SshSigner: Send + Sync {
    /// Uncompressed SEC1 point (65 bytes, 0x04 || X || Y).
    fn public_key_sec1(&self) -> Vec<u8>;
    /// ECDSA P-256 / SHA-256 over `data`; returns the raw 64-byte r || s.
    async fn sign(&self, data: Vec<u8>) -> Result<Vec<u8>, SignerError>;
}

/// Receives one host's events, all from that host's single delivery task (§4.8). The core holds
/// the observer until the [`MuxHost`] and every [`PaneSubscription`] of it are dropped, so the
/// observer must not own them: that would be a reference cycle, and neither would be freed.
#[uniffi::export(with_foreign)]
pub trait HostObserver: Send + Sync {
    fn on_state(&self, state: HostState);
    fn on_model(&self, generation: u64, workspaces: Vec<MuxWorkspace>);
    fn on_title(&self, pane: u64, title: String);
    fn on_activity(&self, activity: PaneActivity);
    fn on_marks_dropped(&self);
    fn on_alert(&self, alert: PaneAlert);
    /// A pane asked this device to open a URL (§4.9). Ordered with every other call.
    fn on_open_url(&self, request: OpenUrlRequest);
    fn on_palette(&self, palette: PanePalette);
    fn on_links(&self, pane: u64, links: Vec<PaneLink>);
    /// The pixels of image `image.id`, which `pane`'s rows place (§5), answering
    /// [`MuxHost::request_image`]. Ordered with every other call.
    fn on_image(&self, pane: u64, image: PaneImage);
    fn on_pane_gone(&self, pane: u64);
    fn on_warning(&self, message: String);
    fn on_ingest(&self, sample: IngestSample);
    fn on_resume(&self, outcome: ResumeOutcome);
    /// One human-readable line per SSH-level event: completed key exchange, keepalive timeout,
    /// disconnect reason, graceful disconnect, LAN fallback, upload, places run (Debug screen).
    fn on_ssh_event(&self, message: String);
    /// The reply to one action ([`MuxHost::spawn_tab`] … [`MuxHost::show_on_desktop`]), in order
    /// with every other call; `result.id` is the id the action call returned.
    fn on_action_result(&self, result: ActionResult);
}

#[uniffi::export(with_foreign)]
pub trait FrameSink: Send + Sync {
    /// iwez-proto `PaneFrame::encode()` bytes (§5).
    fn on_frame(&self, frame: Vec<u8>);
}

#[uniffi::export(with_foreign)]
pub trait TestObserver: Send + Sync {
    fn on_result(&self, result: TestResult);
}

/// Receives the one result of a [`MuxHost::upload_file`], from the core's runtime.
#[uniffi::export(with_foreign)]
pub trait UploadObserver: Send + Sync {
    fn on_upload_result(&self, result: UploadResult);
}

/// Receives the one result of a [`MuxHost::list_places`], from the core's runtime.
#[uniffi::export(with_foreign)]
pub trait PlacesObserver: Send + Sync {
    fn on_places_result(&self, result: PlacesResult);
}

// ------------------------------------------------------------------ records

#[derive(Debug, Clone, uniffi::Record)]
pub struct HostConfig {
    /// The app's stable id for the host record.
    pub host_id: String,
    /// Primary SSH host name (usually the MagicDNS `*.ts.net` name).
    pub ssh_host: String,
    /// §4.6 LAN fallback, raced against `ssh_host` when that has no TCP connection after a head
    /// start or cannot be reached.
    pub lan_host: Option<String>,
    pub port: u16,
    pub user: String,
    /// `SHA256:<base64>` as `ssh-keygen -lf` prints it. None: trust on first use, so the
    /// supervisor stops with [`HostState::HostKeyUnknown`] until the app pins the offered key.
    pub pinned_host_key: Option<String>,
    /// The mux socket on the host (direct-streamlocal target, §3.2).
    pub socket_path: String,
    /// Some: the exec fallback is allowed when the streamlocal channel is refused. The core runs
    /// exactly `env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=<socket_path> <path> cli --prefer-mux
    /// --no-auto-start proxy`, with both paths validated ([`exec_proxy_command`]).
    pub exec_wezterm_path: Option<String>,
    /// Append every outgoing PDU line to this file (§4.3 safety proof).
    pub pdu_trace_path: Option<String>,
    /// The `SetClientId` hostname (§4.3), `iWez (<device>)`: what the desktop's `wezterm cli
    /// list-clients` shows once the session has sent input or an action. The username is `user`.
    pub client_name: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Lod {
    Full,
    Thumb,
}

impl From<Lod> for p::Lod {
    fn from(l: Lod) -> Self {
        match l {
            Lod::Full => p::Lod::Full,
            Lod::Thumb => p::Lod::Thumb,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum HostState {
    /// `via` is the host name being tried.
    Connecting { attempt: u32, via: String },
    Live {
        wezterm_version: String,
        codec: u32,
        via: String,
        transport: String,
        connect_ms: f64,
    },
    /// `since_unix_ms` is the first failure since the host was last live.
    Offline {
        reason: String,
        since_unix_ms: u64,
        will_retry: bool,
        tailscale_down: bool,
    },
    /// Terminal.
    CodecMismatch {
        server_version: u32,
        client_version: u32,
    },
    /// Terminal until the app pins `offered` for THAT host/port and reconnects.
    HostKeyUnknown {
        host: String,
        port: u16,
        offered: String,
    },
    /// Hard stop (§6.3).
    HostKeyMismatch {
        host: String,
        port: u16,
        expected: String,
        offered: String,
    },
    /// Terminal.
    AuthFailed { reason: String },
    /// After `disconnect()`: the SSH connection is fully closed.
    Closed,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MuxPane {
    pub pane_id: u64,
    pub title: String,
    pub cwd: Option<String>,
    pub cols: u16,
    pub rows: u16,
    pub left: u16,
    pub top: u16,
    pub is_active: bool,
    pub is_zoomed: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MuxTab {
    pub tab_id: u64,
    pub window_id: u64,
    pub title: String,
    pub panes: Vec<MuxPane>,
}

/// Raw workspace names; the §7.1 naming is Swift's job.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MuxWorkspace {
    pub name: String,
    pub tabs: Vec<MuxTab>,
}

/// Colors are 0xRRGGBB; `colors` has 256 entries.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PanePalette {
    pub pane: u64,
    pub fg: u32,
    pub bg: u32,
    pub cursor_fg: u32,
    pub cursor_bg: u32,
    pub cursor_border: u32,
    pub selection_fg: u32,
    pub selection_bg: u32,
    pub colors: Vec<u32>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum PaneProgress {
    None,
    Percent { value: u8 },
    Error { value: u8 },
    Indeterminate,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PaneActivity {
    pub pane: u64,
    pub bell: bool,
    pub notification: Option<String>,
    pub progress: PaneProgress,
    pub new_output: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum AlertKind {
    Bell,
    Notification { title: Option<String>, body: String },
    Progress { progress: PaneProgress },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PaneAlert {
    pub pane: u64,
    pub ts_ms: u64,
    pub kind: AlertKind,
}

/// A pane asked this device to open `url` (§4.9): its `open_url` user var named this device's
/// `SetClientId` hostname exactly. `url` is `https://`, with no whitespace or control character.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct OpenUrlRequest {
    pub pane: u64,
    pub ts_ms: u64,
    pub url: String,
    /// The loopback ports on the host that the program that asked waits on for the login's
    /// callback: the ports the user var listed, or else the URL's loopback `redirect_uri` port.
    /// What [`MuxHost::forward_loopback`] forwards while the login is shown; empty: nothing.
    pub callback_ports: Vec<u16>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PaneLink {
    pub id: u16,
    pub url: String,
}

/// The pixels of an inline image that `PaneFrame` rows place by `id` (§5).
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PaneImage {
    pub id: u64,
    pub content: PaneImageContent,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum PaneImageContent {
    /// Straight-alpha sRGB RGBA8, rows top-down, `width * height * 4` bytes per frame; more than
    /// one frame is an animation. No side is longer than 16384.
    Rgba {
        width: u32,
        height: u32,
        frames: Vec<PaneImageFrame>,
    },
    /// The image file as the program sent it (PNG, JPEG, GIF, …), for the app to decode.
    Encoded { bytes: Vec<u8> },
    /// The mux no longer holds the image, or it is too large to send.
    Unavailable { reason: String },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PaneImageFrame {
    pub rgba: Vec<u8>,
    pub duration_ms: u32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct IngestPane {
    pub pane: u64,
    pub bytes_per_s: f64,
}

/// §4.5 ingest meter, 1 Hz while a session is live. `bytes_per_s` counts codec bytes from the
/// mux; `tcp_bytes_per_s` counts bytes read from the socket (SSH framing and crypto included).
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct IngestSample {
    pub bytes_per_s: f64,
    pub messages_per_s: f64,
    pub tcp_bytes_per_s: f64,
    pub top_panes: Vec<IngestPane>,
}

/// Result of [`MuxHost::resume`] / [`MuxHost::network_changed`] (§4.6).
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum ResumeOutcome {
    /// The live session answered a codec `Ping`; a `ListPanes` resync follows.
    Alive { rtt_ms: f64 },
    /// The live session did not answer in time: it is torn down and reconnected at once.
    Reconnecting { reason: String },
    /// There was no live session: the supervisor was started, or its backoff was cut short.
    Connecting,
}

/// A key the mux encodes for the pane (`SendKeyDown`, §6.6).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum KeyName {
    /// Exactly one Unicode scalar; anything else makes the input call return false.
    Char { text: String },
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
    /// F1 to F24; any other number makes the input call return false.
    Function { n: u8 },
}

/// Modifiers sent with a key; `sup` is the mux's SUPER.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct KeyMods {
    pub shift: bool,
    pub ctrl: bool,
    pub alt: bool,
    pub sup: bool,
}

/// One input message for a pane (§4.3 input PDUs).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum InputItem {
    /// `SendKeyDown`.
    Key { key: KeyName, mods: KeyMods },
    /// `SendPaste`.
    Paste { text: String },
    /// `WriteToPane`: bytes for the pane's pty as they are.
    Write { data: Vec<u8> },
    /// `SendMouseEvent` of one wheel notch over the cell at `column`, `row` (`row` 0 is the top
    /// of the live viewport), the only mouse event the core sends (§4.3, §7.3). Accepted only
    /// by [`MuxHost::send_input`] for an armed pane whose latest render push had
    /// `mouse_grabbed`; [`MuxHost::send_input_once`] refuses it.
    Wheel {
        direction: WheelDirection,
        column: u16,
        row: u16,
        mods: KeyMods,
    },
}

/// Which way one wheel notch of [`InputItem::Wheel`] turns.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WheelDirection {
    Up,
    Down,
}

/// Where [`MuxHost::split_pane`] puts the new pane.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SplitDirection {
    Right,
    Down,
}

/// The reply to one action (§7.10). `ok` false: `message` says why (the mux's error, "not
/// connected", "session ended", …). The ids are set for a successful spawn or split.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ActionResult {
    pub id: u64,
    pub ok: bool,
    pub message: Option<String>,
    pub pane_id: Option<u64>,
    pub tab_id: Option<u64>,
    pub window_id: Option<u64>,
}

/// The result of one [`MuxHost::upload_file`] (§10.5 image paste). `ok`: `path` is the file's
/// absolute path on the host (symlinks resolved) and `message` is empty. Not ok: `path` is
/// empty and `message` says why ("not connected", an invalid name, "exit status 1: <stderr>",
/// "timed out after 60 s", …).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UploadResult {
    pub ok: bool,
    pub path: String,
    pub message: String,
}

/// The result of one [`MuxHost::list_places`] (§7.12). `ok`: `output` is the program's stdout
/// (UTF-8, at most 1 MiB; the app parses it) and `message` is empty. Not ok: `output` is empty
/// and `message` says why ("not connected", an invalid path, "exit status 127: <stderr>",
/// "timed out after 10 s", …).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PlacesResult {
    pub ok: bool,
    pub output: String,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum TestResult {
    Ok {
        wezterm_version: String,
        codec: u32,
        via: String,
        transport: String,
        host_key: String,
        connect_ms: f64,
        panes: u32,
    },
    HostKeyUnknown {
        host: String,
        port: u16,
        offered: String,
    },
    HostKeyMismatch {
        host: String,
        port: u16,
        expected: String,
        offered: String,
    },
    CodecMismatch {
        server_version: u32,
        client_version: u32,
    },
    Failed {
        stage: String,
        reason: String,
    },
}

/// Monotonic counters for the Debug screen.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CoreStats {
    /// Codec bytes received from / sent to the mux (SSH channel payload).
    pub mux_bytes_in: u64,
    pub mux_bytes_out: u64,
    /// Bytes read from / written to the TCP socket (SSH framing, MAC and crypto included).
    pub tcp_bytes_in: u64,
    pub tcp_bytes_out: u64,
    pub pdus_in: u64,
    pub pushes_full: u64,
    pub pushes_head: u64,
    pub frames_out: u64,
    pub frame_bytes_out: u64,
    pub skipped_frames: u64,
    /// Sessions closed because the core could not keep up (§4.4).
    pub fell_behind: u64,
    /// Completed SSH key exchanges over all connections, initial ones included.
    pub kex_count: u64,
    /// Key exchanges that were not the first on their connection.
    pub rekey_count: u64,
    /// Live sessions that were lost and reconnected.
    pub reconnects: u64,
    /// CPU seconds (user+system) of every live thread of the core's runtime.
    pub core_cpu_s: f64,
    /// CPU seconds of the whole process (getrusage RUSAGE_SELF).
    pub process_cpu_s: f64,
    pub phys_footprint_bytes: u64,
    pub resident_bytes: u64,
    pub core_threads: u32,
}

// ------------------------------------------------------------------ FFI ↔ iwez-mux input and actions

impl KeyName {
    /// None for a `Char` that is not exactly one Unicode scalar, or a `Function` outside F1–F24.
    fn to_mux(&self) -> Option<iwez_mux::KeyName> {
        use iwez_mux::KeyName as K;
        Some(match self {
            KeyName::Char { text } => {
                let mut chars = text.chars();
                match (chars.next(), chars.next()) {
                    (Some(c), None) => K::Char(c),
                    _ => return None,
                }
            }
            KeyName::Enter => K::Enter,
            KeyName::Tab => K::Tab,
            KeyName::Backspace => K::Backspace,
            KeyName::Escape => K::Escape,
            KeyName::Delete => K::Delete,
            KeyName::Insert => K::Insert,
            KeyName::Home => K::Home,
            KeyName::End => K::End,
            KeyName::PageUp => K::PageUp,
            KeyName::PageDown => K::PageDown,
            KeyName::Up => K::Up,
            KeyName::Down => K::Down,
            KeyName::Left => K::Left,
            KeyName::Right => K::Right,
            KeyName::Function { n } if (1..=24).contains(n) => K::Function(*n),
            KeyName::Function { .. } => return None,
        })
    }
}

impl From<KeyMods> for iwez_mux::KeyMods {
    fn from(mods: KeyMods) -> Self {
        iwez_mux::KeyMods {
            shift: mods.shift,
            ctrl: mods.ctrl,
            alt: mods.alt,
            sup: mods.sup,
        }
    }
}

impl InputItem {
    /// None when the item cannot be sent (see [`KeyName::Char`] and [`KeyName::Function`]).
    pub(crate) fn into_mux(self) -> Option<iwez_mux::InputRequest> {
        Some(match self {
            InputItem::Key { key, mods } => iwez_mux::InputRequest::Key {
                key: key.to_mux()?,
                mods: mods.into(),
            },
            InputItem::Paste { text } => iwez_mux::InputRequest::Paste(text),
            InputItem::Write { data } => iwez_mux::InputRequest::Write(data),
            InputItem::Wheel {
                direction,
                column,
                row,
                mods,
            } => iwez_mux::InputRequest::Wheel {
                direction: match direction {
                    WheelDirection::Up => iwez_mux::WheelDirection::Up,
                    WheelDirection::Down => iwez_mux::WheelDirection::Down,
                },
                column,
                row,
                mods: mods.into(),
            },
        })
    }
}

impl From<SplitDirection> for iwez_mux::SplitDirection {
    fn from(d: SplitDirection) -> Self {
        match d {
            SplitDirection::Right => iwez_mux::SplitDirection::Right,
            SplitDirection::Down => iwez_mux::SplitDirection::Down,
        }
    }
}

impl ActionResult {
    pub(crate) fn new(id: u64, result: Result<iwez_mux::ActionOutcome, String>) -> Self {
        let done = ActionResult {
            id,
            ok: true,
            message: None,
            pane_id: None,
            tab_id: None,
            window_id: None,
        };
        match result {
            Ok(iwez_mux::ActionOutcome::Done) => done,
            Ok(iwez_mux::ActionOutcome::Spawned { pane, tab, window }) => ActionResult {
                pane_id: Some(pane),
                tab_id: Some(tab),
                window_id: Some(window),
                ..done
            },
            Err(message) => ActionResult {
                ok: false,
                message: Some(message),
                ..done
            },
        }
    }
}

// ------------------------------------------------------------------ iwez-proto → FFI

impl From<p::Progress> for PaneProgress {
    fn from(pr: p::Progress) -> Self {
        match pr {
            p::Progress::None => PaneProgress::None,
            p::Progress::Percent(value) => PaneProgress::Percent { value },
            p::Progress::Error(value) => PaneProgress::Error { value },
            p::Progress::Indeterminate => PaneProgress::Indeterminate,
        }
    }
}

impl From<p::PaneActivity> for PaneActivity {
    fn from(a: p::PaneActivity) -> Self {
        PaneActivity {
            pane: a.pane,
            bell: a.bell,
            notification: a.notification,
            progress: a.progress.into(),
            new_output: a.new_output,
        }
    }
}

impl From<p::Alert> for PaneAlert {
    fn from(a: p::Alert) -> Self {
        let kind = match a.kind {
            p::AlertKind::Bell => AlertKind::Bell,
            p::AlertKind::Notification { title, body } => AlertKind::Notification { title, body },
            p::AlertKind::Progress(progress) => AlertKind::Progress {
                progress: progress.into(),
            },
        };
        PaneAlert {
            pane: a.pane,
            ts_ms: a.ts_ms,
            kind,
        }
    }
}

impl From<p::OpenUrl> for OpenUrlRequest {
    fn from(o: p::OpenUrl) -> Self {
        OpenUrlRequest {
            pane: o.pane,
            ts_ms: o.ts_ms,
            url: o.url,
            callback_ports: o.callback_ports,
        }
    }
}

impl From<p::Workspace> for MuxWorkspace {
    fn from(w: p::Workspace) -> Self {
        MuxWorkspace {
            name: w.name,
            tabs: w
                .tabs
                .into_iter()
                .map(|t| MuxTab {
                    tab_id: t.tab_id,
                    window_id: t.window_id,
                    title: t.title,
                    panes: t
                        .panes
                        .into_iter()
                        .map(|pn| MuxPane {
                            pane_id: pn.pane_id,
                            title: pn.title,
                            cwd: pn.cwd,
                            cols: pn.cols,
                            rows: pn.rows,
                            left: pn.left,
                            top: pn.top,
                            is_active: pn.is_active,
                            is_zoomed: pn.is_zoomed,
                        })
                        .collect(),
                })
                .collect(),
        }
    }
}

fn image_to_ffi(image: p::Image) -> PaneImage {
    PaneImage {
        id: image.id,
        content: match image.content {
            p::ImageContent::Rgba {
                width,
                height,
                frames,
            } => PaneImageContent::Rgba {
                width,
                height,
                frames: frames
                    .into_iter()
                    .map(|f| PaneImageFrame {
                        rgba: f.rgba,
                        duration_ms: f.duration_ms,
                    })
                    .collect(),
            },
            p::ImageContent::Encoded(bytes) => PaneImageContent::Encoded { bytes },
            p::ImageContent::Unavailable(reason) => PaneImageContent::Unavailable { reason },
        },
    }
}

fn palette_to_ffi(pane: u64, pal: p::Palette) -> PanePalette {
    PanePalette {
        pane,
        fg: pal.fg,
        bg: pal.bg,
        cursor_fg: pal.cursor_fg,
        cursor_bg: pal.cursor_bg,
        cursor_border: pal.cursor_border,
        selection_fg: pal.selection_fg,
        selection_bg: pal.selection_bg,
        colors: pal.colors,
    }
}

fn unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// `iwez-core <version> codec <n> russh 0.63.3 uniffi 0.32.2` (the app's startup log).
#[uniffi::export]
pub fn core_info() -> String {
    format!(
        "iwez-core {} codec {} russh 0.63.3 uniffi 0.32.2",
        env!("CARGO_PKG_VERSION"),
        iwez_mux::CODEC_VERSION
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn char_key(text: &str) -> InputItem {
        InputItem::Key {
            key: KeyName::Char { text: text.into() },
            mods: KeyMods {
                shift: false,
                ctrl: true,
                alt: false,
                sup: false,
            },
        }
    }

    #[test]
    fn a_char_key_is_exactly_one_unicode_scalar() {
        for one in ["a", "é", "|", "👍"] {
            let Some(iwez_mux::InputRequest::Key { key, mods }) = char_key(one).into_mux() else {
                panic!("{one:?} is one scalar")
            };
            assert_eq!(key, iwez_mux::KeyName::Char(one.chars().next().unwrap()));
            assert!(mods.ctrl && !mods.shift && !mods.alt && !mods.sup);
        }
        // "e" and a combining acute accent: one grapheme, two scalars.
        for not_one in ["", "ab", "e\u{301}"] {
            assert_eq!(char_key(not_one).into_mux(), None, "{not_one:?}");
        }
    }

    #[test]
    fn a_function_key_is_f1_to_f24() {
        let function = |n| InputItem::Key {
            key: KeyName::Function { n },
            mods: KeyMods {
                shift: false,
                ctrl: false,
                alt: false,
                sup: false,
            },
        };
        for n in [1, 12, 24] {
            let Some(iwez_mux::InputRequest::Key { key, .. }) = function(n).into_mux() else {
                panic!("F{n} is sendable")
            };
            assert_eq!(key, iwez_mux::KeyName::Function(n));
        }
        for n in [0, 25, u8::MAX] {
            assert_eq!(function(n).into_mux(), None, "F{n}");
        }
    }

    #[test]
    fn action_results_carry_spawn_ids_or_the_failure_reason() {
        let done = ActionResult {
            id: 8,
            ok: true,
            message: None,
            pane_id: None,
            tab_id: None,
            window_id: None,
        };
        assert_eq!(
            ActionResult::new(
                7,
                Ok(iwez_mux::ActionOutcome::Spawned {
                    pane: 1,
                    tab: 2,
                    window: 3
                })
            ),
            ActionResult {
                id: 7,
                pane_id: Some(1),
                tab_id: Some(2),
                window_id: Some(3),
                ..done.clone()
            }
        );
        assert_eq!(
            ActionResult::new(8, Ok(iwez_mux::ActionOutcome::Done)),
            done
        );
        assert_eq!(
            ActionResult::new(9, Err("no such pane 4".into())),
            ActionResult {
                id: 9,
                ok: false,
                message: Some("no such pane 4".into()),
                ..done
            }
        );
    }
}
