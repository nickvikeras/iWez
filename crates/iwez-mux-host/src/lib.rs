//! Host harness for [`iwez_mux::MuxClient`] (DESIGN §4.1, §9, §12.1): the pieces the
//! `iwez-mux-host` binary and the contract tests share.
//!
//! - [`Target`]: which mux socket a session may use, and how it connects. A socket counts as a
//!   *throwaway* only if its canonical path lies in a 0700 `/tmp/iwez-*` directory owned by this
//!   user. Any other socket is refused unless the caller affirms, with `no_client_id`, a session
//!   that sends no `SetClientId` (a read-only session, §4.3). The exec-proxy transport
//!   runs `wezterm cli proxy`, which sends its own `SetClientId`, so it is allowed only for
//!   throwaway sockets and never together with `no_client_id`.
//! - [`Connection`]: a connected byte stream, over the socket itself or over the stdio of an
//!   exec proxy (`env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=<sock> <wezterm> cli --prefer-mux
//!   --no-auto-start proxy`, §4.3 "Exec fallback").
//! - [`TraceFile`] / [`MemoryTrace`]: `PduTrace` sinks, and [`parse_trace_line`] for the lines.
//! - [`EventLog`]: drains `MuxClient::next_event()` into a timestamped log that tests search and
//!   that can be paused to simulate a stalled consumer.
//! - [`describe_event`] and friends: the one-line text form the binary prints.
//! - [`parse_key_spec`], [`parse_hex_bytes`], [`parse_wheel_spec`] and [`parse_action_spec`]: the
//!   text forms of the binary's scripted input (§6.6, §7.3) and action (§7.10) flags, which only
//!   throwaway sockets accept.
//! - [`serve_fake_codec_connection`]: a fake mux that answers with another codec version, for the
//!   codec-gate contract test and `iwez-mux-host --serve-fake-codec` (on a
//!   [`throwaway_bind_path`] only).
use anyhow::{bail, Context, Result};
use iwez_mux::iwez_proto as proto;
use iwez_mux::{
    ActionRequest, Event, InputRequest, KeyMods, KeyName, MuxClient, PduTrace, SessionEnd,
    SplitDirection, StatsSnapshot, WheelDirection,
};
use parking_lot::Mutex;
use std::ffi::OsString;
use std::fs::File;
use std::io::Write;
use std::os::fd::OwnedFd;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{watch, Notify};
use tokio::task::JoinHandle;

/// Prefix of every throwaway directory (DESIGN §9).
pub const THROWAWAY_PREFIX: &str = "/tmp/iwez-";

/// The seven §4.3 read PDUs: the only PDUs a read-only session may send.
pub const READ_PDUS: [&str; 7] = [
    "GetCodecVersion",
    "ListPanes",
    "GetLines",
    "GetPaneRenderChanges",
    "GetPaneRenderableDimensions",
    "GetImageCell",
    "Ping",
];

/// The §4.3 input PDUs: `SetClientId` once per session before the first input or action, then
/// keys, pastes, writes and wheel-only `SendMouseEvent` (§7.3).
pub const INPUT_PDUS: [&str; 5] = [
    "SetClientId",
    "SendKeyDown",
    "SendPaste",
    "WriteToPane",
    "SendMouseEvent",
];

/// The §4.3 action PDUs, one per §7.10 action except resize to phone (§10.6), whose single grant
/// sends `SetPaneZoomed` then `Resize` (restore sends `SetPaneZoomed` alone); `SetFocusedPane` only
/// on the side session.
pub const ACTION_PDUS: [&str; 8] = [
    "SpawnV2",
    "SplitPane",
    "KillPane",
    "TabTitleChanged",
    "RenameWorkspace",
    "SetFocusedPane",
    "SetPaneZoomed",
    "Resize",
];

/// The trace class of a PDU name under the §4.3 allowlist: `read`, `input` or `action`; `None`
/// for every PDU the allowlist cannot express.
pub fn pdu_class(pdu: &str) -> Option<&'static str> {
    if READ_PDUS.contains(&pdu) {
        Some("read")
    } else if INPUT_PDUS.contains(&pdu) {
        Some("input")
    } else if ACTION_PDUS.contains(&pdu) {
        Some("action")
    } else {
        None
    }
}

/// The canonical path of `path` if it is inside a throwaway directory: after resolving symlinks it
/// must be `<canonical /tmp>/iwez-<name>/…`, where `iwez-<name>` is a directory owned by this user
/// with no group or other permissions. The error says which condition failed.
pub fn throwaway_canonical(path: &Path) -> Result<PathBuf> {
    let canonical =
        std::fs::canonicalize(path).with_context(|| format!("resolving {}", path.display()))?;
    check_throwaway_location(path, &canonical)?;
    Ok(canonical)
}

/// Where a server may bind `path`, a socket that does not exist yet: its directory, with symlinks
/// resolved, must be a throwaway directory or inside one (as for [`throwaway_canonical`]). A stale
/// socket file at the path (one that refuses connections) is removed; a socket some server still
/// listens on, and any other existing file, are refused.
pub fn throwaway_bind_path(path: &Path) -> Result<PathBuf> {
    let name = path
        .file_name()
        .with_context(|| format!("{} has no file name", path.display()))?;
    let parent = match path.parent() {
        Some(p) if !p.as_os_str().is_empty() => p,
        _ => Path::new("."),
    };
    let parent = std::fs::canonicalize(parent)
        .with_context(|| format!("resolving the directory of {}", path.display()))?;
    let candidate = parent.join(name);
    check_throwaway_location(path, &candidate)?;
    match std::fs::symlink_metadata(&candidate) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e).with_context(|| format!("stat {}", candidate.display())),
        Ok(meta) if std::os::unix::fs::FileTypeExt::is_socket(&meta.file_type()) => {
            if std::os::unix::net::UnixStream::connect(&candidate).is_ok() {
                bail!(
                    "a server is listening on {}; refusing to replace it",
                    candidate.display()
                );
            }
            std::fs::remove_file(&candidate)
                .with_context(|| format!("removing the stale socket {}", candidate.display()))?;
        }
        Ok(_) => bail!(
            "{} exists and is not a socket; refusing to replace it",
            candidate.display()
        ),
    }
    Ok(candidate)
}

/// `canonical` (the resolved form of `original`) must lie inside `<canonical /tmp>/iwez-<name>/`,
/// a 0700 directory owned by this user.
fn check_throwaway_location(original: &Path, canonical: &Path) -> Result<()> {
    let tmp = std::fs::canonicalize("/tmp").context("resolving /tmp")?;
    let outside = || {
        anyhow::anyhow!(
            "{} resolves to {}, which is not inside a {THROWAWAY_PREFIX}* directory",
            original.display(),
            canonical.display()
        )
    };
    let rest = canonical.strip_prefix(&tmp).map_err(|_| outside())?;
    let mut components = rest.components();
    let dir_name = match components.next() {
        Some(Component::Normal(name)) => name.to_string_lossy().into_owned(),
        _ => return Err(outside()),
    };
    if !dir_name.starts_with("iwez-")
        || dir_name.len() == "iwez-".len()
        || components.next().is_none()
    {
        return Err(outside());
    }
    let dir = tmp.join(&dir_name);
    let meta =
        std::fs::symlink_metadata(&dir).with_context(|| format!("stat {}", dir.display()))?;
    // SAFETY: getuid has no preconditions and cannot fail.
    let uid = unsafe { libc::getuid() };
    if !meta.is_dir() || meta.uid() != uid || meta.mode() & 0o077 != 0 {
        bail!(
            "{} is not a 0700 directory owned by uid {uid}; not a throwaway",
            dir.display()
        );
    }
    Ok(())
}

/// How long the fake server holds its `GetCodecVersionResponse`. `ListPanes` is answered at once,
/// so a client that published the `ListPanes` result before its codec check would be caught.
pub const FAKE_CODEC_REPLY_DELAY: Duration = Duration::from_millis(300);

/// The `version_string` the fake server reports.
pub const FAKE_CODEC_VERSION_STRING: &str = "iwez-fake-codec";

/// One PDU the fake server received or replied with, in the order it happened.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FakeCodecTraffic {
    Received(&'static str),
    Replied(&'static str),
}

/// Serves one connection as a fake mux that speaks codec `codec_vers` (§4.3 codec gate, the
/// `⚠ codec 46 ≠ 45` chip of §7.2): `GetCodecVersion` gets `codec_vers` after
/// [`FAKE_CODEC_REPLY_DELAY`], `ListPanes` an empty list at once, `Ping` a `Pong`; every other PDU
/// gets no reply. Every PDU received and every reply written is appended to `traffic`, in order.
/// Returns when the peer closes the connection or a write fails.
pub fn serve_fake_codec_connection(
    stream: std::os::unix::net::UnixStream,
    codec_vers: usize,
    traffic: &Mutex<Vec<FakeCodecTraffic>>,
) {
    use iwez_mux::codec::{self, Pdu};
    use std::sync::mpsc::RecvTimeoutError;
    let Ok(mut writer) = stream.try_clone() else {
        return;
    };
    let (tx, rx) = std::sync::mpsc::channel();
    let mut reader = stream;
    std::thread::spawn(move || {
        while let Ok(decoded) = Pdu::decode(&mut reader) {
            if tx.send(decoded).is_err() {
                break;
            }
        }
    });
    let mut reply_with = |reply: Pdu, serial: u64| {
        let name = reply.pdu_name();
        let ok = reply.encode(&mut writer, serial).is_ok();
        if ok {
            traffic.lock().push(FakeCodecTraffic::Replied(name));
        }
        ok
    };
    let mut codec_request: Option<(u64, Instant)> = None;
    loop {
        match rx.recv_timeout(Duration::from_millis(20)) {
            Ok(decoded) => {
                traffic
                    .lock()
                    .push(FakeCodecTraffic::Received(decoded.pdu.pdu_name()));
                let reply = match decoded.pdu {
                    Pdu::GetCodecVersion(_) => {
                        codec_request = Some((decoded.serial, Instant::now()));
                        None
                    }
                    Pdu::ListPanes(_) => Some(Pdu::ListPanesResponse(codec::ListPanesResponse {
                        tabs: vec![],
                        tab_titles: vec![],
                        window_titles: Default::default(),
                    })),
                    Pdu::Ping(_) => Some(Pdu::Pong(codec::Pong {})),
                    _ => None,
                };
                if let Some(reply) = reply {
                    if !reply_with(reply, decoded.serial) {
                        return;
                    }
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => return,
        }
        if let Some((serial, at)) = codec_request {
            if at.elapsed() >= FAKE_CODEC_REPLY_DELAY {
                codec_request = None;
                let reply = Pdu::GetCodecVersionResponse(codec::GetCodecVersionResponse {
                    codec_vers,
                    version_string: FAKE_CODEC_VERSION_STRING.into(),
                    executable_path: "/fake/wezterm-mux-server".into(),
                    config_file_path: None,
                });
                if !reply_with(reply, serial) {
                    return;
                }
            }
        }
    }
}

/// Whether a socket is a throwaway or a live mux the caller affirmed with `no_client_id`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SocketClass {
    Throwaway,
    /// Not a throwaway: allowed only because the caller affirmed a session with no `SetClientId`.
    Affirmed,
}

#[derive(Clone, Debug)]
pub struct CheckedSocket {
    /// The path as given.
    pub path: PathBuf,
    /// The path with symlinks resolved; sessions connect to this one.
    pub canonical: PathBuf,
    pub class: SocketClass,
}

/// Applies the harness socket policy (module docs) to `path`.
pub fn check_socket(path: &Path, no_client_id: bool) -> Result<CheckedSocket> {
    match throwaway_canonical(path) {
        Ok(canonical) => Ok(CheckedSocket { path: path.to_owned(), canonical, class: SocketClass::Throwaway }),
        Err(_) if no_client_id => {
            let canonical =
                std::fs::canonicalize(path).with_context(|| format!("resolving {}", path.display()))?;
            Ok(CheckedSocket { path: path.to_owned(), canonical, class: SocketClass::Affirmed })
        }
        Err(why) => bail!(
            "refusing {}: {why:#}. Only throwaway sockets are allowed; pass --no-client-id to affirm a \
             read-only session that sends no SetClientId",
            path.display()
        ),
    }
}

/// Checks a path that goes into the exec-proxy command: absolute, only `[A-Za-z0-9._/-]`, and no
/// `.` or `..` components.
pub fn validate_exec_path(what: &str, path: &Path) -> Result<()> {
    let text = path
        .to_str()
        .with_context(|| format!("{what} is not UTF-8"))?;
    if !path.is_absolute() {
        bail!("{what} {text:?} is not absolute");
    }
    if let Some(c) = text
        .chars()
        .find(|c| !(c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '/' | '-')))
    {
        bail!("{what} {text:?} contains {c:?}; only [A-Za-z0-9._/-] are allowed");
    }
    if text.split('/').any(|part| part == "." || part == "..") {
        bail!("{what} {text:?} has a . or .. component");
    }
    Ok(())
}

/// How a [`Target`] reaches the mux.
#[derive(Clone, Debug)]
pub enum Transport {
    /// Connect to the socket directly.
    Unix,
    /// Run `wezterm cli proxy` against the socket and talk over its stdio.
    ExecProxy { wezterm: PathBuf },
}

/// A mux socket that passed the policy, plus the transport to reach it.
#[derive(Clone, Debug)]
pub struct Target {
    pub socket: CheckedSocket,
    pub transport: Transport,
    no_client_id: bool,
}

impl Target {
    /// Applies the socket policy; `exec_proxy` is the wezterm binary for the exec-proxy transport.
    pub fn new(socket: &Path, no_client_id: bool, exec_proxy: Option<&Path>) -> Result<Target> {
        if exec_proxy.is_some() && no_client_id {
            bail!(
                "--exec-proxy runs `wezterm cli proxy`, which sends its own SetClientId; \
                 it cannot be combined with --no-client-id"
            );
        }
        let checked = check_socket(socket, no_client_id)?;
        let transport = match exec_proxy {
            None => Transport::Unix,
            Some(wezterm) => {
                if checked.class != SocketClass::Throwaway {
                    bail!(
                        "--exec-proxy is allowed only for throwaway sockets ({THROWAWAY_PREFIX}*)"
                    );
                }
                validate_exec_path("wezterm path", wezterm)?;
                validate_exec_path("socket path", &checked.canonical)?;
                Transport::ExecProxy {
                    wezterm: wezterm.to_owned(),
                }
            }
        };
        Ok(Target {
            socket: checked,
            transport,
            no_client_id,
        })
    }

    /// Opens one connection. The socket policy is checked again first, so a socket replaced by a
    /// symlink between sessions is refused.
    pub async fn connect(&self) -> Result<Connection> {
        let now = check_socket(&self.socket.path, self.no_client_id)?;
        if now.canonical != self.socket.canonical || now.class != self.socket.class {
            bail!(
                "{} now resolves to {} ({:?}), not {} ({:?}); refusing",
                self.socket.path.display(),
                now.canonical.display(),
                now.class,
                self.socket.canonical.display(),
                self.socket.class
            );
        }
        match &self.transport {
            Transport::Unix => {
                let stream = tokio::net::UnixStream::connect(&now.canonical)
                    .await
                    .with_context(|| format!("connecting to {}", now.canonical.display()))?;
                let (reader, writer) = stream.into_split();
                Ok(Connection {
                    reader: Box::new(reader),
                    writer: Box::new(writer),
                    proxy: None,
                    description: format!("unix {}", now.canonical.display()),
                })
            }
            Transport::ExecProxy { wezterm } => {
                let (stream, proxy) = spawn_exec_proxy(wezterm, &now.canonical)?;
                let description =
                    format!("exec-proxy pid {} {}", proxy.pid(), now.canonical.display());
                let (reader, writer) = stream.into_split();
                Ok(Connection {
                    reader: Box::new(reader),
                    writer: Box::new(writer),
                    proxy: Some(proxy),
                    description,
                })
            }
        }
    }
}

/// One connected byte stream to a mux, ready for [`MuxClient::run_session`].
pub struct Connection {
    pub reader: Box<dyn AsyncRead + Unpin + Send>,
    pub writer: Box<dyn AsyncWrite + Unpin + Send>,
    /// The proxy process when the stream is an exec proxy's stdio; stopped when dropped.
    pub proxy: Option<ExecProxy>,
    /// `unix <path>` or `exec-proxy pid <n> <path>`.
    pub description: String,
}

impl Connection {
    /// Runs one session over this connection, then stops the proxy process if there is one.
    pub async fn run(self, client: &MuxClient) -> SessionEnd {
        let end = client.run_session(self.reader, self.writer).await;
        drop(self.proxy);
        end
    }
}

/// Runs one session over `conn` on the current runtime.
pub fn spawn_session(client: Arc<MuxClient>, conn: Connection) -> JoinHandle<SessionEnd> {
    tokio::spawn(async move { conn.run(&client).await })
}

/// The exec-proxy command line, exactly
/// `env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=<socket> <wezterm> cli --prefer-mux --no-auto-start proxy`.
pub fn exec_proxy_argv(wezterm: &Path, socket: &Path) -> Vec<OsString> {
    let mut sock_env = OsString::from("WEZTERM_UNIX_SOCKET=");
    sock_env.push(socket);
    vec![
        "env".into(),
        "-u".into(),
        "SSH_AUTH_SOCK".into(),
        sock_env,
        wezterm.into(),
        "cli".into(),
        "--prefer-mux".into(),
        "--no-auto-start".into(),
        "proxy".into(),
    ]
}

/// A running `wezterm cli proxy`; killed and reaped when dropped.
pub struct ExecProxy {
    child: Child,
}

impl ExecProxy {
    pub fn pid(&self) -> u32 {
        self.child.id()
    }
}

impl Drop for ExecProxy {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Spawns [`exec_proxy_argv`] (`env` is `/usr/bin/env`) with its stdin and stdout on one end of a
/// socket pair; returns the other end. Both paths must pass [`validate_exec_path`]. Needs a tokio
/// runtime.
pub fn spawn_exec_proxy(
    wezterm: &Path,
    socket: &Path,
) -> Result<(tokio::net::UnixStream, ExecProxy)> {
    validate_exec_path("wezterm path", wezterm)?;
    validate_exec_path("socket path", socket)?;
    let (ours, theirs) = std::os::unix::net::UnixStream::pair().context("socketpair")?;
    let theirs_out: OwnedFd = theirs.try_clone().context("dup socket")?.into();
    let theirs_in: OwnedFd = theirs.into();
    let argv = exec_proxy_argv(wezterm, socket);
    let child = Command::new("/usr/bin/env")
        .args(&argv[1..])
        .stdin(Stdio::from(theirs_in))
        .stdout(Stdio::from(theirs_out))
        .stderr(Stdio::inherit())
        .spawn()
        .context("spawning the exec proxy")?;
    ours.set_nonblocking(true).context("set_nonblocking")?;
    let stream = tokio::net::UnixStream::from_std(ours).context("registering the proxy socket")?;
    Ok((stream, ExecProxy { child }))
}

fn unix_ms() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

/// Appends PDU trace lines to a file, one write per line, so the file is complete at any moment.
#[derive(Clone)]
pub struct TraceFile {
    file: Arc<Mutex<File>>,
}

impl TraceFile {
    pub fn create(path: &Path) -> Result<TraceFile> {
        let file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .with_context(|| format!("opening {}", path.display()))?;
        Ok(TraceFile {
            file: Arc::new(Mutex::new(file)),
        })
    }

    /// The `PduTrace` for `ClientConfig::pdu_trace`.
    pub fn trace(&self) -> PduTrace {
        let file = Arc::clone(&self.file);
        Arc::new(move |line: &str| {
            let mut file = file.lock();
            let _ = file.write_all(format!("{line}\n").as_bytes());
        })
    }

    /// Writes `# session start unix_ms=<ms> <what>`, the header `pdu-trace-check.sh` counts.
    pub fn session_start(&self, what: &str) {
        let mut file = self.file.lock();
        let _ =
            file.write_all(format!("# session start unix_ms={} {what}\n", unix_ms()).as_bytes());
    }
}

/// Collects PDU trace lines in memory.
#[derive(Clone, Default)]
pub struct MemoryTrace {
    lines: Arc<Mutex<Vec<String>>>,
}

impl MemoryTrace {
    pub fn trace(&self) -> PduTrace {
        let lines = Arc::clone(&self.lines);
        Arc::new(move |line: &str| lines.lock().push(line.to_owned()))
    }

    pub fn lines(&self) -> Vec<String> {
        self.lines.lock().clone()
    }
}

/// One outgoing PDU as traced: `<unix_ms> serial=<n> pdu=<PduName> class=<class>`, plus
/// ` session=side` on the lines of the short-lived `SetFocusedPane` session (§4.3), or
/// ` zoomed=true|false` on `SetPaneZoomed` lines (resize to phone, §10.6).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TraceLine {
    pub unix_ms: u64,
    pub serial: u64,
    pub pdu: String,
    pub class: String,
    /// The line ends with ` session=side`.
    pub side: bool,
    /// The `zoomed=` field of a `SetPaneZoomed` line; `None` on every other line.
    pub zoomed: Option<bool>,
}

/// Parses one trace line; `None` unless it has exactly the four fields in that order, optionally
/// followed by one fifth field: `session=side`, or `zoomed=true|false`, which every
/// `SetPaneZoomed` line has and no other line may have.
pub fn parse_trace_line(line: &str) -> Option<TraceLine> {
    let mut fields = line.split(' ');
    let unix_ms = fields.next()?.parse().ok()?;
    let serial = fields.next()?.strip_prefix("serial=")?.parse().ok()?;
    let pdu = fields.next()?.strip_prefix("pdu=")?;
    let class = fields.next()?.strip_prefix("class=")?;
    let (side, zoomed) = match fields.next() {
        None => (false, None),
        Some("session=side") => (true, None),
        Some("zoomed=true") => (false, Some(true)),
        Some("zoomed=false") => (false, Some(false)),
        Some(_) => return None,
    };
    if fields.next().is_some()
        || pdu.is_empty()
        || class.is_empty()
        || zoomed.is_some() != (pdu == "SetPaneZoomed")
    {
        return None;
    }
    Some(TraceLine {
        unix_ms,
        serial,
        pdu: pdu.to_owned(),
        class: class.to_owned(),
        side,
        zoomed,
    })
}

/// Parses `KEY[+MOD…]` into a `SendKeyDown` request (§6.6). KEY is a single character (so `+`
/// and `:` are keys too) or one of `Enter Tab Backspace Escape Up Down Left Right Home End PageUp
/// PageDown Delete Insert F1`–`F24`; MOD is `shift`, `ctrl`, `alt` or `super`, each at most once.
pub fn parse_key_spec(spec: &str) -> Result<InputRequest, String> {
    let bad = |why: &str| format!("bad key {spec:?}: {why}");
    let mut chars = spec.chars();
    let first = chars.next().ok_or_else(|| bad("empty"))?;
    let (key_text, rest) = if chars.as_str().is_empty() || chars.as_str().starts_with('+') {
        spec.split_at(first.len_utf8())
    } else {
        spec.split_at(spec.find('+').unwrap_or(spec.len()))
    };
    let key = match key_text {
        "Enter" => KeyName::Enter,
        "Tab" => KeyName::Tab,
        "Backspace" => KeyName::Backspace,
        "Escape" => KeyName::Escape,
        "Up" => KeyName::Up,
        "Down" => KeyName::Down,
        "Left" => KeyName::Left,
        "Right" => KeyName::Right,
        "Home" => KeyName::Home,
        "End" => KeyName::End,
        "PageUp" => KeyName::PageUp,
        "PageDown" => KeyName::PageDown,
        "Delete" => KeyName::Delete,
        "Insert" => KeyName::Insert,
        _ if key_text.chars().count() == 1 => KeyName::Char(first),
        _ => match key_text.strip_prefix('F').and_then(|n| n.parse::<u8>().ok()) {
            Some(n) if (1..=24).contains(&n) && !key_text.starts_with("F0") => {
                KeyName::Function(n)
            }
            _ => return Err(bad("unknown key name")),
        },
    };
    let mut mods = KeyMods::default();
    if !rest.is_empty() {
        for m in rest[1..].split('+') {
            let held = match m {
                "shift" => &mut mods.shift,
                "ctrl" => &mut mods.ctrl,
                "alt" => &mut mods.alt,
                "super" => &mut mods.sup,
                _ => return Err(bad("modifiers are shift, ctrl, alt and super")),
            };
            if std::mem::replace(held, true) {
                return Err(bad("a modifier is repeated"));
            }
        }
    }
    Ok(InputRequest::Key { key, mods })
}

/// Parses a non-empty, even-length hex string (either case) into the bytes of a `WriteToPane`.
pub fn parse_hex_bytes(hex: &str) -> Result<Vec<u8>, String> {
    if hex.is_empty() || !hex.len().is_multiple_of(2) || !hex.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(format!(
            "bad hex {hex:?}: want a non-empty, even number of hex digits"
        ));
    }
    Ok((0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).expect("checked hex digits"))
        .collect())
}

/// Parses `up|down:COL:ROW` into one wheel notch over that cell (§4.3 wheel-only
/// `SendMouseEvent`, §7.3): COL and ROW are 0-based, row 0 at the top of the viewport.
pub fn parse_wheel_spec(spec: &str) -> Result<InputRequest, String> {
    let bad = || format!("bad wheel {spec:?}: want up|down:COL:ROW");
    let mut fields = spec.split(':');
    let direction = match fields.next() {
        Some("up") => WheelDirection::Up,
        Some("down") => WheelDirection::Down,
        _ => return Err(bad()),
    };
    let mut cell = || fields.next().and_then(|n| n.parse::<u16>().ok()).ok_or_else(bad);
    let (column, row) = (cell()?, cell()?);
    if fields.next().is_some() {
        return Err(bad());
    }
    Ok(InputRequest::Wheel {
        direction,
        column,
        row,
        mods: KeyMods::default(),
    })
}

/// Parses one §7.10 action or resize to phone (§10.6), fields separated by `:`; the last field
/// (CWD, TITLE, NEW) takes the rest of the text, colons included:
/// `spawn-tab:WINDOW:WORKSPACE:COLS:ROWS[:CWD]`, `spawn-workspace:NAME:COLS:ROWS[:CWD]`,
/// `split-right:PANE`, `split-down:PANE`, `kill-pane:PANE`, `rename-tab:TAB:TITLE`,
/// `rename-workspace:OLD:NEW`, `phone-size:TAB:PANE:COLS:ROWS`, `restore-size:TAB:PANE`. COLS and
/// ROWS are 1–65535; names and titles must not be empty.
pub fn parse_action_spec(spec: &str) -> Result<ActionRequest, String> {
    let bad = |why: &str| format!("bad action {spec:?}: {why}");
    let (kind, args) = spec.split_once(':').ok_or_else(|| bad("no arguments"))?;
    let id = |text: &str, what: &str| {
        text.parse::<u64>()
            .map_err(|_| bad(&format!("{what} {text:?} is not an id")))
    };
    let cells = |text: &str, what: &str| {
        text.parse::<u16>()
            .ok()
            .filter(|n| *n > 0)
            .ok_or_else(|| bad(&format!("{what} {text:?} is not 1-65535")))
    };
    let named = |text: &str, what: &str| {
        if text.is_empty() {
            Err(bad(&format!("empty {what}")))
        } else {
            Ok(text.to_owned())
        }
    };
    let cwd = |text: Option<&str>| match text {
        None => Ok(None),
        Some(dir) => named(dir, "cwd").map(Some),
    };
    match kind {
        "spawn-tab" => {
            let f: Vec<&str> = args.splitn(5, ':').collect();
            if f.len() < 4 {
                return Err(bad("want spawn-tab:WINDOW:WORKSPACE:COLS:ROWS[:CWD]"));
            }
            Ok(ActionRequest::SpawnTab {
                window_id: id(f[0], "window")?,
                workspace: named(f[1], "workspace")?,
                cols: cells(f[2], "cols")?,
                rows: cells(f[3], "rows")?,
                cwd: cwd(f.get(4).copied())?,
            })
        }
        "spawn-workspace" => {
            let f: Vec<&str> = args.splitn(4, ':').collect();
            if f.len() < 3 {
                return Err(bad("want spawn-workspace:NAME:COLS:ROWS[:CWD]"));
            }
            Ok(ActionRequest::SpawnWorkspace {
                workspace: named(f[0], "workspace")?,
                cols: cells(f[1], "cols")?,
                rows: cells(f[2], "rows")?,
                cwd: cwd(f.get(3).copied())?,
            })
        }
        "split-right" | "split-down" => Ok(ActionRequest::SplitPane {
            pane: id(args, "pane")?,
            direction: if kind == "split-right" {
                SplitDirection::Right
            } else {
                SplitDirection::Down
            },
        }),
        "kill-pane" => Ok(ActionRequest::KillPane {
            pane: id(args, "pane")?,
        }),
        "rename-tab" => {
            let (tab, title) = args
                .split_once(':')
                .ok_or_else(|| bad("want rename-tab:TAB:TITLE"))?;
            Ok(ActionRequest::RenameTab {
                tab_id: id(tab, "tab")?,
                title: named(title, "title")?,
            })
        }
        "rename-workspace" => {
            let (old, new) = args
                .split_once(':')
                .ok_or_else(|| bad("want rename-workspace:OLD:NEW"))?;
            Ok(ActionRequest::RenameWorkspace {
                old: named(old, "old workspace")?,
                new: named(new, "new workspace")?,
            })
        }
        "phone-size" => {
            let f: Vec<&str> = args.split(':').collect();
            if f.len() != 4 {
                return Err(bad("want phone-size:TAB:PANE:COLS:ROWS"));
            }
            Ok(ActionRequest::ResizeToPhone {
                tab_id: id(f[0], "tab")?,
                pane: id(f[1], "pane")?,
                cols: cells(f[2], "cols")?,
                rows: cells(f[3], "rows")?,
            })
        }
        "restore-size" => {
            let (tab, pane) = args
                .split_once(':')
                .ok_or_else(|| bad("want restore-size:TAB:PANE"))?;
            Ok(ActionRequest::RestorePaneSize {
                tab_id: id(tab, "tab")?,
                pane: id(pane, "pane")?,
            })
        }
        _ => Err(bad(
            "kinds are spawn-tab, spawn-workspace, split-right, split-down, kill-pane, \
             rename-tab, rename-workspace, phone-size and restore-size",
        )),
    }
}

/// One event as the [`EventLog`] received it.
#[derive(Clone, Debug)]
pub struct Logged {
    pub at: Instant,
    pub event: Event,
}

struct LogShared {
    events: Mutex<Vec<Logged>>,
    added: Notify,
}

/// Drains `MuxClient::next_event()` on a task into a log. Pausing stops the draining (the client's
/// bounded outputs then fill and coalesce) until [`EventLog::resume`].
pub struct EventLog {
    shared: Arc<LogShared>,
    paused: watch::Sender<bool>,
    task: JoinHandle<()>,
}

impl EventLog {
    /// Starts draining on the current runtime.
    pub fn start(client: Arc<MuxClient>) -> EventLog {
        let shared = Arc::new(LogShared {
            events: Mutex::new(Vec::new()),
            added: Notify::new(),
        });
        let (paused, mut paused_rx) = watch::channel(false);
        let log = Arc::clone(&shared);
        let task = tokio::spawn(async move {
            loop {
                while *paused_rx.borrow_and_update() {
                    if paused_rx.changed().await.is_err() {
                        return;
                    }
                }
                tokio::select! {
                    event = client.next_event() => {
                        log.events.lock().push(Logged { at: Instant::now(), event });
                        log.added.notify_waiters();
                    }
                    changed = paused_rx.changed() => if changed.is_err() { return },
                }
            }
        });
        EventLog {
            shared,
            paused,
            task,
        }
    }

    /// Number of events logged so far (a position for [`EventLog::wait_for`]).
    pub fn len(&self) -> usize {
        self.shared.events.lock().len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Every event logged at or after position `from`.
    pub fn since(&self, from: usize) -> Vec<Logged> {
        let events = self.shared.events.lock();
        events
            .get(from..)
            .map(<[Logged]>::to_vec)
            .unwrap_or_default()
    }

    /// Waits up to `timeout` for the first event at or after position `from` that matches `pred`;
    /// returns its position and a copy.
    pub async fn wait_for(
        &self,
        from: usize,
        timeout: Duration,
        mut pred: impl FnMut(&Event) -> bool,
    ) -> Option<(usize, Logged)> {
        let deadline = tokio::time::Instant::now() + timeout;
        let mut next = from;
        loop {
            let added = self.shared.added.notified();
            tokio::pin!(added);
            added.as_mut().enable();
            {
                let events = self.shared.events.lock();
                while next < events.len() {
                    if pred(&events[next].event) {
                        return Some((next, events[next].clone()));
                    }
                    next += 1;
                }
            }
            if tokio::time::timeout_at(deadline, added).await.is_err() {
                return None;
            }
        }
    }

    /// Stops draining after the event being received, if any.
    pub fn pause(&self) {
        self.paused.send_replace(true);
    }

    pub fn resume(&self) {
        self.paused.send_replace(false);
    }
}

impl Drop for EventLog {
    fn drop(&mut self) {
        self.task.abort();
    }
}

fn flag_names(flags: u8) -> String {
    let mut names = Vec::new();
    if flags & proto::FRAME_FULL != 0 {
        names.push("FULL");
    }
    if flags & proto::FRAME_TEXT_ONLY != 0 {
        names.push("TEXT_ONLY");
    }
    if flags & proto::FRAME_SCROLLBACK != 0 {
        names.push("SCROLLBACK");
    }
    if names.is_empty() {
        "delta".to_owned()
    } else {
        names.join("|")
    }
}

/// One line describing a `PaneFrame` v3 buffer.
pub fn describe_frame(pane: u64, bytes: &[u8]) -> String {
    match proto::PaneFrame::decode(bytes) {
        Ok(f) => format!(
            "frame pane={pane} seq={} flags={} size={}x{} top={} cursor={},{} epoch={} scrollback_top={} rows={} inval={} bytes={} images={}",
            f.seq,
            flag_names(f.flags),
            f.cols,
            f.rows,
            f.top,
            f.cursor_x,
            f.cursor_row,
            f.layout_epoch,
            f.scrollback_top,
            f.rows_data.len(),
            f.invalidations.len(),
            bytes.len(),
            f.rows_data.iter().map(|r| r.images.len()).sum::<usize>()
        ),
        Err(e) => format!("frame pane={pane} bytes={} undecodable: {e}", bytes.len()),
    }
}

/// The one-line text form of an event, as `iwez-mux-host` prints it.
pub fn describe_event(event: &Event) -> String {
    match event {
        Event::Handshake { codec, version } => {
            format!("handshake codec={codec} version={version:?}")
        }
        Event::Model {
            generation,
            workspaces,
        } => {
            let tabs: usize = workspaces.iter().map(|w| w.tabs.len()).sum();
            let panes: usize = workspaces
                .iter()
                .flat_map(|w| &w.tabs)
                .map(|t| t.panes.len())
                .sum();
            let names: Vec<String> = workspaces
                .iter()
                .map(|w| format!("{:?}:{}", w.name, w.tabs.len()))
                .collect();
            format!(
                "model generation={generation} workspaces={} tabs={tabs} panes={panes} [{}]",
                workspaces.len(),
                names.join(" ")
            )
        }
        Event::Title { pane, title } => format!("title pane={pane} {title:?}"),
        Event::Activity(a) => format!(
            "activity pane={} bell={} notification={:?} progress={:?} new_output={}",
            a.pane, a.bell, a.notification, a.progress, a.new_output
        ),
        Event::Alert(a) => format!("alert pane={} ts_ms={} {:?}", a.pane, a.ts_ms, a.kind),
        Event::OpenUrl(o) => {
            let ports: Vec<String> = o.callback_ports.iter().map(u16::to_string).collect();
            format!(
                "open-url pane={} ts_ms={} ports={} url={:?}",
                o.pane,
                o.ts_ms,
                if ports.is_empty() { "-".to_owned() } else { ports.join(",") },
                o.url
            )
        }
        Event::Palette { pane, palette } => format!(
            "palette pane={pane} fg=#{:06x} bg=#{:06x} cursor_bg=#{:06x} colors={}",
            palette.fg,
            palette.bg,
            palette.cursor_bg,
            palette.colors.len()
        ),
        Event::Links { pane, links } => format!("links pane={pane} count={}", links.len()),
        Event::Image { pane, image } => {
            let content = match &image.content {
                iwez_mux::iwez_proto::ImageContent::Rgba {
                    width,
                    height,
                    frames,
                } => format!("rgba {width}x{height} frames={}", frames.len()),
                iwez_mux::iwez_proto::ImageContent::Encoded(bytes) => {
                    format!("encoded bytes={}", bytes.len())
                }
                iwez_mux::iwez_proto::ImageContent::Unavailable(reason) => {
                    format!("unavailable reason={reason:?}")
                }
            };
            format!("image pane={pane} id={:016x} {content}", image.id)
        }
        Event::Frame { pane, bytes } => describe_frame(*pane, bytes),
        Event::PaneGone { pane } => format!("pane-gone pane={pane}"),
        Event::Warning(text) => format!("warning {text}"),
        Event::Ingest(s) => {
            let top: Vec<String> = s
                .top_panes
                .iter()
                .map(|p| format!("{}:{:.0}", p.pane, p.bytes_per_s))
                .collect();
            format!(
                "ingest {:.0} B/s {:.1} msg/s top=[{}]",
                s.bytes_per_s,
                s.messages_per_s,
                top.join(" ")
            )
        }
        Event::ProbeReply { id, rtt_ms } => format!("probe-reply id={id} rtt_ms={rtt_ms:.2}"),
        Event::MarksDropped => "marks-dropped".to_owned(),
        Event::ActionResult { id, result } => match result {
            Ok(iwez_mux::ActionOutcome::Spawned { pane, tab, window }) => {
                format!("action id={id} ok=true pane={pane} tab={tab} window={window}")
            }
            Ok(iwez_mux::ActionOutcome::Done) => {
                format!("action id={id} ok=true pane=- tab=- window=-")
            }
            Err(reason) => {
                format!("action id={id} ok=false pane=- tab=- window=- error={reason:?}")
            }
        },
    }
}

/// One line describing why a session ended.
pub fn describe_end(end: &SessionEnd) -> String {
    match end {
        SessionEnd::Closed => "closed".to_owned(),
        SessionEnd::Eof(why) => format!("eof {why}"),
        SessionEnd::CodecMismatch { server_version } => {
            format!(
                "codec-mismatch server={server_version} client={}",
                iwez_mux::CODEC_VERSION
            )
        }
        SessionEnd::FellBehind(why) => format!("fell-behind {why}"),
        SessionEnd::Protocol(why) => format!("protocol {why}"),
    }
}

/// One line with every counter of a stats snapshot.
pub fn describe_stats(s: &StatsSnapshot) -> String {
    format!(
        "bytes_in={} bytes_out={} pdus_in={} pushes_full={} pushes_head={} frames_out={} frame_bytes_out={} skipped_frames={} fell_behind={}",
        s.bytes_in,
        s.bytes_out,
        s.pdus_in,
        s.pushes_full,
        s.pushes_head,
        s.frames_out,
        s.frame_bytes_out,
        s.skipped_frames,
        s.fell_behind
    )
}

/// User plus system CPU time of this process, in seconds.
pub fn cpu_seconds() -> f64 {
    // SAFETY: rusage is plain data; getrusage only writes it.
    let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
    // SAFETY: a valid out-pointer to an rusage.
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
    let secs = |t: libc::timeval| t.tv_sec as f64 + t.tv_usec as f64 / 1e6;
    secs(usage.ru_utime) + secs(usage.ru_stime)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Removes a file, symlink or directory tree when dropped, so a failed assert leaves nothing.
    struct Removed(PathBuf);

    impl Drop for Removed {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn private_dir(name: &str) -> Removed {
        let dir = PathBuf::from(format!("{THROWAWAY_PREFIX}{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir(&dir).unwrap();
        std::fs::set_permissions(&dir, std::os::unix::fs::PermissionsExt::from_mode(0o700))
            .unwrap();
        Removed(dir)
    }

    #[test]
    fn socket_policy_follows_symlinks_and_directory_ownership() {
        let dir = private_dir("unit-policy");
        let sock = dir.0.join("sock");
        std::fs::write(&sock, b"").unwrap();
        assert_eq!(
            check_socket(&sock, false).unwrap().class,
            SocketClass::Throwaway
        );

        // A /tmp/iwez-* name that resolves elsewhere is not a throwaway.
        let outside = Removed(
            std::env::temp_dir().join(format!("harness-unit-outside-{}", std::process::id())),
        );
        std::fs::create_dir_all(&outside.0).unwrap();
        std::fs::write(outside.0.join("sock"), b"").unwrap();
        let link = Removed(PathBuf::from(format!(
            "{THROWAWAY_PREFIX}unit-link-{}",
            std::process::id()
        )));
        let _ = std::fs::remove_file(&link.0);
        std::os::unix::fs::symlink(&outside.0, &link.0).unwrap();
        let refused = check_socket(&link.0.join("sock"), false)
            .unwrap_err()
            .to_string();
        assert!(refused.contains("refusing"), "{refused}");
        assert_eq!(
            check_socket(&link.0.join("sock"), true).unwrap().class,
            SocketClass::Affirmed
        );

        // A throwaway directory others can read is not a throwaway.
        std::fs::set_permissions(&dir.0, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        assert!(check_socket(&sock, false).is_err());
    }

    #[test]
    fn exec_proxy_is_refused_with_no_client_id_and_for_live_sockets() {
        let dir = private_dir("unit-exec");
        let sock = dir.0.join("sock");
        std::fs::write(&sock, b"").unwrap();
        let wezterm = Path::new("/opt/homebrew/bin/wezterm");
        let err = Target::new(&sock, true, Some(wezterm))
            .unwrap_err()
            .to_string();
        assert!(err.contains("--no-client-id"), "{err}");
        assert!(matches!(
            Target::new(&sock, false, Some(wezterm)).unwrap().transport,
            Transport::ExecProxy { .. }
        ));
        assert!(Target::new(&sock, false, Some(Path::new("wezterm"))).is_err());
        assert!(Target::new(&sock, false, Some(Path::new("/opt/../bin/wezterm"))).is_err());

        let live =
            Removed(std::env::temp_dir().join(format!("harness-unit-live-{}", std::process::id())));
        std::fs::write(&live.0, b"").unwrap();
        assert!(Target::new(&live.0, false, Some(wezterm)).is_err());
    }

    /// The exec fallback must drop the agent socket and never auto-start a server (§4.3, F11).
    #[test]
    fn exec_proxy_argv_unsets_ssh_auth_sock_and_never_auto_starts() {
        let argv = exec_proxy_argv(
            Path::new("/opt/homebrew/bin/wezterm"),
            Path::new("/tmp/iwez-x/sock"),
        );
        let argv: Vec<&str> = argv.iter().map(|a| a.to_str().unwrap()).collect();
        assert_eq!(
            argv,
            [
                "env",
                "-u",
                "SSH_AUTH_SOCK",
                "WEZTERM_UNIX_SOCKET=/tmp/iwez-x/sock",
                "/opt/homebrew/bin/wezterm",
                "cli",
                "--prefer-mux",
                "--no-auto-start",
                "proxy"
            ]
        );
    }

    #[test]
    fn trace_lines_parse_only_in_the_exact_format() {
        assert_eq!(
            parse_trace_line("1727400000000 serial=100 pdu=GetCodecVersion class=read"),
            Some(TraceLine {
                unix_ms: 1727400000000,
                serial: 100,
                pdu: "GetCodecVersion".into(),
                class: "read".into(),
                side: false,
                zoomed: None,
            })
        );
        assert_eq!(
            parse_trace_line("1 serial=101 pdu=SetFocusedPane class=action session=side"),
            Some(TraceLine {
                unix_ms: 1,
                serial: 101,
                pdu: "SetFocusedPane".into(),
                class: "action".into(),
                side: true,
                zoomed: None,
            })
        );
        assert_eq!(parse_trace_line("1 serial=100 pdu=Ping"), None);
        assert_eq!(parse_trace_line("1 serial=x pdu=Ping class=read"), None);
        assert_eq!(
            parse_trace_line("1 serial=1 pdu=Ping class=read extra"),
            None
        );
        assert_eq!(
            parse_trace_line("1 serial=1 pdu=Ping class=read session=side extra"),
            None
        );
        assert_eq!(
            parse_trace_line("2 serial=102 pdu=SetPaneZoomed class=action zoomed=true"),
            Some(TraceLine {
                unix_ms: 2,
                serial: 102,
                pdu: "SetPaneZoomed".into(),
                class: "action".into(),
                side: false,
                zoomed: Some(true),
            })
        );
        assert_eq!(
            parse_trace_line("3 serial=103 pdu=SetPaneZoomed class=action zoomed=false")
                .and_then(|l| l.zoomed),
            Some(false)
        );
        for refused in [
            // SetPaneZoomed always says which way, and only SetPaneZoomed does.
            "1 serial=100 pdu=SetPaneZoomed class=action",
            "1 serial=100 pdu=SetPaneZoomed class=action session=side",
            "1 serial=100 pdu=SetPaneZoomed class=action zoomed=yes",
            "1 serial=100 pdu=SetPaneZoomed class=action zoomed=true session=side",
            "1 serial=100 pdu=Resize class=action zoomed=true",
        ] {
            assert_eq!(parse_trace_line(refused), None, "{refused:?} was accepted");
        }
        assert_eq!(parse_trace_line("# session start"), None);
    }

    fn key(key: KeyName, shift: bool, ctrl: bool, alt: bool, sup: bool) -> InputRequest {
        InputRequest::Key {
            key,
            mods: KeyMods {
                shift,
                ctrl,
                alt,
                sup,
            },
        }
    }

    #[test]
    fn key_specs_take_one_character_or_a_name_then_distinct_modifiers() {
        let ok = |spec| parse_key_spec(spec).unwrap();
        assert_eq!(ok("a"), key(KeyName::Char('a'), false, false, false, false));
        assert_eq!(ok("é+alt"), key(KeyName::Char('é'), false, false, true, false));
        // `+` and `:` are keys when they come first.
        assert_eq!(ok("+"), key(KeyName::Char('+'), false, false, false, false));
        assert_eq!(ok("++ctrl"), key(KeyName::Char('+'), false, true, false, false));
        assert_eq!(ok(":"), key(KeyName::Char(':'), false, false, false, false));
        assert_eq!(
            ok("Enter+shift+alt"),
            key(KeyName::Enter, true, false, true, false)
        );
        assert_eq!(ok("F1"), key(KeyName::Function(1), false, false, false, false));
        assert_eq!(
            ok("F24+super"),
            key(KeyName::Function(24), false, false, false, true)
        );
        for refused in [
            "", "F0", "F25", "F01", "enter", "ab", "a+", "a+meta", "a+ctrl+ctrl", "Enter+",
        ] {
            assert!(parse_key_spec(refused).is_err(), "{refused:?} was accepted");
        }
    }

    #[test]
    fn wheel_specs_take_a_direction_and_a_cell_in_u16() {
        assert_eq!(
            parse_wheel_spec("down:0:65535").unwrap(),
            InputRequest::Wheel {
                direction: WheelDirection::Down,
                column: 0,
                row: 65535,
                mods: KeyMods::default(),
            }
        );
        assert!(matches!(
            parse_wheel_spec("up:3:4"),
            Ok(InputRequest::Wheel {
                direction: WheelDirection::Up,
                column: 3,
                row: 4,
                ..
            })
        ));
        for refused in [
            "", "up", "up:3", "up:3:4:5", "left:3:4", "Up:3:4", "up:-1:4", "up:3:65536",
        ] {
            assert!(parse_wheel_spec(refused).is_err(), "{refused:?} was accepted");
        }
    }

    #[test]
    fn hex_bytes_need_whole_bytes() {
        assert_eq!(parse_hex_bytes("1b5B41").unwrap(), vec![0x1b, 0x5b, 0x41]);
        for refused in ["", "1", "1b5", "zz", "0x1b"] {
            assert!(parse_hex_bytes(refused).is_err(), "{refused:?} was accepted");
        }
    }

    #[test]
    fn action_specs_keep_colons_in_their_last_field() {
        // Only the last field may contain `:`, so a WORKSPACE with one shifts COLS.
        assert!(parse_action_spec("spawn-tab:3:devhost:iWez:149:61").is_err());
        assert_eq!(
            parse_action_spec("spawn-tab:3:work:149:61:/tmp/a:b").unwrap(),
            ActionRequest::SpawnTab {
                window_id: 3,
                workspace: "work".into(),
                cwd: Some("/tmp/a:b".into()),
                cols: 149,
                rows: 61,
            }
        );
        assert_eq!(
            parse_action_spec("spawn-workspace:new:80:24").unwrap(),
            ActionRequest::SpawnWorkspace {
                workspace: "new".into(),
                cwd: None,
                cols: 80,
                rows: 24,
            }
        );
        assert_eq!(
            parse_action_spec("rename-workspace:old:devhost:new").unwrap(),
            ActionRequest::RenameWorkspace {
                old: "old".into(),
                new: "devhost:new".into(),
            }
        );
        assert_eq!(
            parse_action_spec("rename-tab:7:a: b").unwrap(),
            ActionRequest::RenameTab {
                tab_id: 7,
                title: "a: b".into(),
            }
        );
        assert_eq!(
            parse_action_spec("split-down:5").unwrap(),
            ActionRequest::SplitPane {
                pane: 5,
                direction: SplitDirection::Down,
            }
        );
        for refused in [
            "kill-pane",
            "kill-pane:x",
            "spawn-workspace:new:0:24",
            "spawn-workspace::80:24",
            "spawn-workspace:new:80:24:",
            "rename-tab:7:",
            "zoom-pane:5",
        ] {
            assert!(parse_action_spec(refused).is_err(), "{refused:?} was accepted");
        }
    }

    #[test]
    fn resize_to_phone_specs_parse_exactly() {
        assert_eq!(
            parse_action_spec("phone-size:4:17:60:40").unwrap(),
            ActionRequest::ResizeToPhone {
                tab_id: 4,
                pane: 17,
                cols: 60,
                rows: 40,
            }
        );
        assert_eq!(
            parse_action_spec("phone-size:0:0:65535:1").unwrap(),
            ActionRequest::ResizeToPhone {
                tab_id: 0,
                pane: 0,
                cols: 65535,
                rows: 1,
            }
        );
        assert_eq!(
            parse_action_spec("restore-size:4:17").unwrap(),
            ActionRequest::RestorePaneSize { tab_id: 4, pane: 17 }
        );
        for refused in [
            "phone-size",
            "phone-size:4",
            "phone-size:4:17",
            "phone-size:4:17:60",
            "phone-size:4:17:60:40:",
            "phone-size:4:17:60:40:9",
            "phone-size:4:17:0:40",
            "phone-size:4:17:60:0",
            "phone-size:4:17:65536:40",
            "phone-size:4:17:-1:40",
            "phone-size:4:17:x:40",
            "phone-size:4:17:60:y",
            "phone-size:4:17:60 :40",
            "phone-size:t:17:60:40",
            "phone-size:4:p:60:40",
            "phone-size::17:60:40",
            "restore-size",
            "restore-size:4",
            "restore-size:4:",
            "restore-size::17",
            "restore-size:x:17",
            "restore-size:4:p",
            "restore-size:4:17:1",
        ] {
            assert!(parse_action_spec(refused).is_err(), "{refused:?} was accepted");
        }
    }

    #[test]
    fn bind_path_must_be_in_a_throwaway_and_replaces_only_stale_sockets() {
        let dir = private_dir("unit-bind");
        let fresh = dir.0.join("fake.sock");
        assert_eq!(
            throwaway_bind_path(&fresh).unwrap().file_name(),
            fresh.file_name()
        );

        let live = std::os::unix::net::UnixListener::bind(&fresh).unwrap();
        let err = throwaway_bind_path(&fresh).unwrap_err().to_string();
        assert!(err.contains("listening"), "{err}");
        assert!(fresh.exists(), "a live socket was removed");
        drop(live);
        throwaway_bind_path(&fresh).unwrap();
        assert!(!fresh.exists(), "the stale socket was not removed");

        let file = dir.0.join("not-a-socket");
        std::fs::write(&file, b"keep").unwrap();
        assert!(throwaway_bind_path(&file).is_err());
        assert_eq!(std::fs::read(&file).unwrap(), b"keep");

        let outside =
            Removed(std::env::temp_dir().join(format!("harness-unit-bind-{}", std::process::id())));
        std::fs::create_dir_all(&outside.0).unwrap();
        assert!(throwaway_bind_path(&outside.0.join("fake.sock")).is_err());
        assert!(
            throwaway_bind_path(&dir.0).is_err(),
            "the throwaway directory itself is not a socket path"
        );
    }
}
