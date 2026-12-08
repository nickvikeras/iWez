//! SSH transport (DESIGN §3.2, §4.5, §4.6, §6.3): resolve → TCP → russh with the host key checked
//! against the pin in the handler → public-key auth through the foreign [`SshSigner`] →
//! direct-streamlocal to the mux socket, or the validated exec fallback when that channel is
//! refused. SSH-level events (key exchanges, keepalive timeout, disconnect reasons) are counted in
//! [`SshCounters`] and reported as one line each through an [`SshEventFn`].

use crate::{HostConfig, HostState, SshSigner};
use parking_lot::Mutex;
use russh::client;
use russh::keys::agent::AgentIdentity;
use russh::keys::ssh_encoding::Encode;
use russh::keys::ssh_key::public::EcdsaPublicKey;
use russh::keys::ssh_key::{self, HashAlg, PublicKey};
use russh::keys::PublicKeyOrCertificate;
use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

/// Bound on name resolution, and separately on TCP connect, on the SSH handshake, and on
/// authentication plus opening the mux channel. A timed-out attempt's socket is shut down.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// §4.6: how long `ssh_host` connects on its own before the LAN host is tried alongside it. A
/// session on the LAN host does not survive leaving that network, while one over Tailscale does,
/// and after a wake or a network change a working Tailscale path can take seconds to come back:
/// the head start keeps those connects on Tailscale.
const LAN_HEAD_START: Duration = Duration::from_secs(3);
/// §4.5: SSH keepalive every 10 s; the connection is dropped after `KEEPALIVE_MAX` unanswered.
const KEEPALIVE_INTERVAL: Duration = Duration::from_secs(10);
const KEEPALIVE_MAX: usize = 3;
/// Bound on sending SSH_MSG_DISCONNECT, and again on waiting for the socket to close.
const CLOSE_TIMEOUT: Duration = Duration::from_secs(1);

/// Receives one human-readable line per SSH-level event.
pub(crate) type SshEventFn = Arc<dyn Fn(String) + Send + Sync>;

/// Per-host SSH counters, over every connection the host opens.
#[derive(Default)]
pub(crate) struct SshCounters {
    pub tcp_bytes_in: AtomicU64,
    pub tcp_bytes_out: AtomicU64,
    /// Completed key exchanges, initial ones included.
    pub kex_count: AtomicU64,
    /// Key exchanges that were not the first on their connection.
    pub rekey_count: AtomicU64,
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum ConnectError {
    /// The name did not resolve (a DNS failure, not a TCP one).
    #[error("{host} did not resolve: {reason}")]
    Resolve { host: String, reason: String },
    /// No address accepted a TCP connection. `timed_out`: the last attempt got no answer before
    /// the timeout, rather than a refusal or no route, so the host stops retrying (§4.6).
    #[error("TCP connect {detail}")]
    Tcp { detail: String, timed_out: bool },
    #[error("host key of {host}:{port} is not pinned (offered {offered})")]
    HostKeyUnknown {
        host: String,
        port: u16,
        offered: String,
    },
    #[error("host key mismatch for {host}:{port}: pinned {expected}, offered {offered}")]
    HostKeyMismatch {
        host: String,
        port: u16,
        expected: String,
        offered: String,
    },
    #[error("SSH: {0}")]
    Ssh(String),
    #[error("authentication failed: {0}")]
    Auth(String),
    #[error("channel: {0}")]
    Channel(String),
    /// The host record cannot be used as configured (the exec fallback's paths).
    #[error("configuration: {0}")]
    Config(String),
}

impl ConnectError {
    /// The terminal host state for errors that need the user (re-pin, fix the key or the
    /// record, or "Reconnect now" for a host that did not answer, §4.6); None for errors worth
    /// retrying.
    pub fn terminal_state(&self) -> Option<HostState> {
        match self {
            ConnectError::HostKeyUnknown {
                host,
                port,
                offered,
            } => Some(HostState::HostKeyUnknown {
                host: host.clone(),
                port: *port,
                offered: offered.clone(),
            }),
            ConnectError::HostKeyMismatch {
                host,
                port,
                expected,
                offered,
            } => Some(HostState::HostKeyMismatch {
                host: host.clone(),
                port: *port,
                expected: expected.clone(),
                offered: offered.clone(),
            }),
            ConnectError::Auth(reason) => Some(HostState::AuthFailed {
                reason: reason.clone(),
            }),
            ConnectError::Tcp {
                timed_out: true, ..
            } => Some(HostState::Offline {
                reason: format!("{self}; waiting for Reconnect now"),
                since_unix_ms: crate::unix_ms(),
                will_retry: false,
                tailscale_down: false,
            }),
            ConnectError::Config(reason) => Some(HostState::Offline {
                reason: format!("configuration: {reason}"),
                since_unix_ms: crate::unix_ms(),
                will_retry: false,
                tailscale_down: false,
            }),
            _ => None,
        }
    }

    /// The `test_connection` stage this error belongs to.
    pub fn stage(&self) -> &'static str {
        match self {
            ConnectError::Resolve { .. } => "resolve",
            ConnectError::Tcp { .. } => "tcp",
            ConnectError::HostKeyUnknown { .. } | ConnectError::HostKeyMismatch { .. } => {
                "host_key"
            }
            ConnectError::Ssh(_) => "ssh",
            ConnectError::Auth(_) => "auth",
            ConnectError::Channel(_) => "channel",
            ConnectError::Config(_) => "config",
        }
    }
}

// ------------------------------------------------------------------ host keys

/// `SHA256:<base64, unpadded>`, exactly as `ssh-keygen -lf` prints it.
pub fn host_key_fingerprint(key: &PublicKey) -> String {
    key.fingerprint(HashAlg::Sha256).to_string()
}

/// A pin matches the offered fingerprint when they are equal after trimming whitespace and any
/// base64 `=` padding (some tools print padded fingerprints).
fn pin_matches(pin: &str, offered: &str) -> bool {
    let norm = |s: &str| s.trim().trim_end_matches('=').to_string();
    norm(pin) == norm(offered)
}

// ------------------------------------------------------------------ exec fallback

/// Characters a POSIX shell passes through literally: no expansion, quoting, word splitting or
/// command separation.
fn is_path_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | '/')
}

/// An absolute path of `[A-Za-z0-9._/-]` with no empty, `.` or `..` component.
fn validate_remote_path(what: &str, path: &str) -> Result<(), String> {
    if !path.starts_with('/') {
        return Err(format!("{what} must be an absolute path: {path:?}"));
    }
    if let Some(c) = path.chars().find(|&c| !is_path_char(c)) {
        return Err(format!(
            "{what} may only contain [A-Za-z0-9._/-] (found {c:?}): {path:?}"
        ));
    }
    if path[1..].split('/').any(|c| matches!(c, "" | "." | "..")) {
        return Err(format!(
            "{what} has an empty, `.` or `..` component: {path:?}"
        ));
    }
    Ok(())
}

/// The one exec-fallback command the core runs (§3.2, §4.3 "always `env -u SSH_AUTH_SOCK`"):
/// `env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=<socket_path> <wezterm_path> cli --prefer-mux
/// --no-auto-start proxy`. Both paths must be absolute, of `[A-Za-z0-9._/-]` only, with no
/// empty, `.` or `..` component, so neither can add an option, an assignment or a second command.
/// Every mux channel that uses exec runs this command and nothing else; the core's only other
/// exec is the fixed §10.5 upload command of [`crate::upload`], on its own channel, which never
/// carries mux traffic.
pub fn exec_proxy_command(socket_path: &str, wezterm_path: &str) -> Result<String, String> {
    validate_remote_path("socket path", socket_path)?;
    validate_remote_path("wezterm path", wezterm_path)?;
    Ok(format!(
        "env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET={socket_path} {wezterm_path} cli --prefer-mux --no-auto-start proxy"
    ))
}

/// The exec command of a host record, if its fallback is enabled; an invalid record is an error.
pub(crate) fn configured_exec_command(cfg: &HostConfig) -> Result<Option<String>, ConnectError> {
    match &cfg.exec_wezterm_path {
        None => Ok(None),
        Some(path) => exec_proxy_command(&cfg.socket_path, path)
            .map(Some)
            .map_err(ConnectError::Config),
    }
}

// ------------------------------------------------------------------ handler

pub(crate) struct Handler {
    host: String,
    pin: Option<String>,
    offered: Arc<Mutex<Option<String>>>,
    counters: Arc<SshCounters>,
    events: SshEventFn,
    /// Key exchanges completed on this connection.
    kex_on_conn: u64,
}

impl client::Handler for Handler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        let offered = host_key_fingerprint(&key.public_key());
        let ok = self
            .pin
            .as_deref()
            .is_some_and(|pin| pin_matches(pin, &offered));
        *self.offered.lock() = Some(offered);
        Ok(ok)
    }

    async fn kex_done(
        &mut self,
        _shared_secret: Option<&[u8]>,
        names: &russh::Names,
        _session: &mut client::Session,
    ) -> Result<(), Self::Error> {
        self.kex_on_conn += 1;
        let rekey = self.kex_on_conn > 1;
        let n = self.counters.kex_count.fetch_add(1, Ordering::Relaxed) + 1;
        if rekey {
            self.counters.rekey_count.fetch_add(1, Ordering::Relaxed);
        }
        (self.events)(format!(
            "kex #{n} rekey={} kex={} cipher={} host={}",
            if rekey { "yes" } else { "no" },
            names.kex.as_ref(),
            names.cipher.as_ref(),
            self.host
        ));
        Ok(())
    }

    async fn disconnected(
        &mut self,
        reason: client::DisconnectReason<Self::Error>,
    ) -> Result<(), Self::Error> {
        match reason {
            client::DisconnectReason::ReceivedDisconnect(info) => {
                (self.events)(format!(
                    "disconnect received reason={:?} message={:?} host={}",
                    info.reason_code, info.message, self.host
                ));
                Ok(())
            }
            client::DisconnectReason::Error(russh::Error::KeepaliveTimeout) => {
                (self.events)(format!(
                    "keepalive timeout: {KEEPALIVE_MAX} keepalives unanswered (interval {} s) host={}",
                    KEEPALIVE_INTERVAL.as_secs(),
                    self.host
                ));
                Err(russh::Error::KeepaliveTimeout)
            }
            client::DisconnectReason::Error(russh::Error::Disconnect) => {
                (self.events)(format!("connection closed host={}", self.host));
                Ok(())
            }
            client::DisconnectReason::Error(e) => {
                (self.events)(format!(
                    "connection closed error={:?} host={}",
                    e.to_string(),
                    self.host
                ));
                Err(e)
            }
        }
    }
}

// ------------------------------------------------------------------ signer

/// Appends the SSH signature of a raw P-256 `r || s` to the auth blob russh asks to sign:
/// `string(string("ecdsa-sha2-nistp256") string(mpint r mpint s))` (direct-e2e.md G3: russh's
/// `Signer` must append, not replace).
fn append_ssh_signature(to_sign: &mut Vec<u8>, raw_r_s: &[u8]) -> Result<(), String> {
    let sig = p256::ecdsa::Signature::from_slice(raw_r_s).map_err(|e| {
        format!(
            "signer returned {} bytes, not a P-256 r||s: {e}",
            raw_r_s.len()
        )
    })?;
    let sig = ssh_key::Signature::try_from(sig).map_err(|e| e.to_string())?;
    let mut inner = Vec::new();
    sig.encode(&mut inner).map_err(|e| e.to_string())?;
    let len = u32::try_from(inner.len()).map_err(|_| "signature too long".to_string())?;
    to_sign.extend_from_slice(&len.to_be_bytes());
    to_sign.extend_from_slice(&inner);
    Ok(())
}

/// russh `Signer` backed by the foreign signer.
struct ForeignSigner(Arc<dyn SshSigner>);

#[derive(Debug, thiserror::Error)]
enum SignError {
    #[error("russh send: {0:?}")]
    Send(russh::SendError),
    #[error("{0}")]
    Other(String),
}

impl From<russh::SendError> for SignError {
    fn from(e: russh::SendError) -> Self {
        SignError::Send(e)
    }
}

impl russh::Signer for ForeignSigner {
    type Error = SignError;

    fn auth_sign(
        &mut self,
        _key: &AgentIdentity,
        _hash_alg: Option<HashAlg>,
        mut to_sign: Vec<u8>,
    ) -> impl Future<Output = Result<Vec<u8>, Self::Error>> + Send {
        let signer = Arc::clone(&self.0);
        async move {
            let raw = signer
                .sign(to_sign.clone())
                .await
                .map_err(|e| SignError::Other(e.to_string()))?;
            append_ssh_signature(&mut to_sign, &raw).map_err(SignError::Other)?;
            Ok(to_sign)
        }
    }
}

// ------------------------------------------------------------------ byte counting

/// Counts bytes read from and written to the socket (SSH framing, MAC and crypto included) and
/// notes when they last moved ([`crate::stall`]).
struct CountingStream<S> {
    inner: S,
    counters: Arc<SshCounters>,
    activity: Arc<crate::stall::Activity>,
}

impl<S: AsyncRead + Unpin> AsyncRead for CountingStream<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let r = Pin::new(&mut self.inner).poll_read(cx, buf);
        let n = buf.filled().len() - before;
        self.counters
            .tcp_bytes_in
            .fetch_add(n as u64, Ordering::Relaxed);
        if n > 0 {
            self.activity.read();
        }
        r
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for CountingStream<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let r = Pin::new(&mut self.inner).poll_write(cx, buf);
        if let Poll::Ready(Ok(n)) = &r {
            self.counters
                .tcp_bytes_out
                .fetch_add(*n as u64, Ordering::Relaxed);
            if *n > 0 {
                self.activity.wrote();
            }
        }
        r
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

// ------------------------------------------------------------------ connect

/// A connection with its mux channel open.
pub(crate) struct Established {
    pub handle: client::Handle<Handler>,
    pub stream: russh::ChannelStream<client::Msg>,
    /// The host name that was connected (`ssh_host` or the LAN fallback).
    pub via: String,
    /// "streamlocal" or "exec".
    pub transport: &'static str,
    /// The host key fingerprint the server presented.
    pub host_key: String,
    /// For the stall line and probes when the session is lost ([`crate::stall`]).
    pub diag: crate::stall::SocketDiag,
}

/// Resolves `host`: every failure here (including a timeout) is a DNS failure.
async fn resolve(host: &str, port: u16) -> Result<Vec<SocketAddr>, ConnectError> {
    let resolve_err = |reason: String| ConnectError::Resolve {
        host: host.to_string(),
        reason,
    };
    let addrs: Vec<SocketAddr> =
        tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::lookup_host((host, port)))
            .await
            .map_err(|_| resolve_err("timed out".into()))?
            .map_err(|e| resolve_err(e.to_string()))?
            .collect();
    if addrs.is_empty() {
        return Err(resolve_err("no addresses".into()));
    }
    Ok(addrs)
}

/// Resolves, then connects to the first address that accepts.
async fn tcp_connect(host: &str, port: u16) -> Result<tokio::net::TcpStream, ConnectError> {
    let addrs = resolve(host, port).await?;
    let mut last = String::new();
    let mut timed_out = false;
    for addr in addrs {
        match tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::TcpStream::connect(addr)).await {
            Ok(Ok(tcp)) => return Ok(tcp),
            Ok(Err(e)) => {
                last = format!("{host}:{port} ({addr}): {e}");
                timed_out = false;
            }
            Err(_) => {
                last = format!("{host}:{port} ({addr}): timed out");
                timed_out = true;
            }
        }
    }
    Err(ConnectError::Tcp {
        detail: last,
        timed_out,
    })
}

/// A second descriptor for a connection attempt's socket. Unless the attempt succeeded
/// ([`SocketShutdown::keep`]), dropping it shuts the socket down. That ends a russh connection
/// task that still owns the socket: after a timeout, or when `disconnect` abandons the attempt,
/// the task outlives its handle, and it does not notice the handle is gone while a key
/// exchange is running.
struct SocketShutdown(Option<std::net::TcpStream>);

impl SocketShutdown {
    fn new(tcp: &tokio::net::TcpStream) -> Self {
        use std::os::fd::AsFd;
        let twin = tcp.as_fd().try_clone_to_owned().ok();
        SocketShutdown(twin.map(std::net::TcpStream::from))
    }

    /// The connection is established: the socket stays open.
    fn keep(mut self) {
        self.0 = None;
    }
}

impl Drop for SocketShutdown {
    fn drop(&mut self) {
        if let Some(socket) = self.0.take() {
            let _ = socket.shutdown(std::net::Shutdown::Both);
        }
    }
}

/// One host: TCP, SSH with the host key checked against the pin, auth, then the mux channel.
async fn connect_host(
    cfg: &HostConfig,
    host: &str,
    exec_command: Option<&str>,
    signer: &Arc<dyn SshSigner>,
    counters: &Arc<SshCounters>,
    events: &SshEventFn,
) -> Result<Established, ConnectError> {
    let tcp = tcp_connect(host, cfg.port).await?;
    connect_over(tcp, cfg, host, exec_command, signer, counters, events).await
}

/// [`connect_host`] once the TCP connection is up: SSH, auth, then the mux channel.
async fn connect_over(
    tcp: tokio::net::TcpStream,
    cfg: &HostConfig,
    host: &str,
    exec_command: Option<&str>,
    signer: &Arc<dyn SshSigner>,
    counters: &Arc<SshCounters>,
    events: &SshEventFn,
) -> Result<Established, ConnectError> {
    let _ = tcp.set_nodelay(true);
    let socket = SocketShutdown::new(&tcp);
    let activity = Arc::new(crate::stall::Activity::default());
    let diag = crate::stall::SocketDiag::new(&tcp, Arc::clone(&activity));

    let config = Arc::new(client::Config {
        inactivity_timeout: None,
        keepalive_interval: Some(KEEPALIVE_INTERVAL),
        keepalive_max: KEEPALIVE_MAX,
        ..Default::default()
    });
    let offered = Arc::new(Mutex::new(None));
    let handler = Handler {
        host: host.to_string(),
        pin: cfg.pinned_host_key.clone(),
        offered: Arc::clone(&offered),
        counters: Arc::clone(counters),
        events: Arc::clone(events),
        kex_on_conn: 0,
    };
    let stream = CountingStream {
        inner: tcp,
        counters: Arc::clone(counters),
        activity,
    };
    let mut handle = match tokio::time::timeout(
        CONNECT_TIMEOUT,
        client::connect_stream(config, stream, handler),
    )
    .await
    {
        Err(_) => {
            return Err(ConnectError::Ssh(format!(
                "{host}:{}: handshake timed out",
                cfg.port
            )))
        }
        Ok(Err(russh::Error::UnknownKey)) => {
            let offered = offered.lock().clone().unwrap_or_default();
            let (host, port) = (host.to_string(), cfg.port);
            return Err(match &cfg.pinned_host_key {
                None => ConnectError::HostKeyUnknown {
                    host,
                    port,
                    offered,
                },
                Some(expected) => ConnectError::HostKeyMismatch {
                    host,
                    port,
                    expected: expected.clone(),
                    offered,
                },
            });
        }
        Ok(Err(e)) => return Err(ConnectError::Ssh(format!("{host}:{}: {e}", cfg.port))),
        Ok(Ok(h)) => h,
    };
    let host_key = offered.lock().clone().unwrap_or_default();

    let opened = tokio::time::timeout(
        CONNECT_TIMEOUT,
        authenticate_and_open(&mut handle, cfg, host, exec_command, signer, events),
    )
    .await;
    match opened {
        Ok(Ok((channel, transport))) => {
            socket.keep();
            Ok(Established {
                handle,
                stream: channel.into_stream(),
                via: host.to_string(),
                transport,
                host_key,
                diag,
            })
        }
        Ok(Err(e)) => {
            close(handle, events, host).await;
            Err(e)
        }
        Err(_) => Err(ConnectError::Ssh(format!(
            "{host}:{}: authentication or channel open timed out",
            cfg.port
        ))),
    }
}

/// Public-key auth through the foreign signer, then the mux channel: direct-streamlocal, or the
/// exec fallback (when configured) if the server refuses that channel.
async fn authenticate_and_open(
    handle: &mut client::Handle<Handler>,
    cfg: &HostConfig,
    host: &str,
    exec_command: Option<&str>,
    signer: &Arc<dyn SshSigner>,
    events: &SshEventFn,
) -> Result<(russh::Channel<client::Msg>, &'static str), ConnectError> {
    let sec1 = signer.public_key_sec1();
    let public = EcdsaPublicKey::from_sec1_bytes(&sec1).map_err(|e| {
        ConnectError::Auth(format!("signer public key ({} bytes): {e}", sec1.len()))
    })?;
    let mut foreign = ForeignSigner(Arc::clone(signer));
    let lost = || ConnectError::Ssh(format!("{host}: connection lost during authentication"));
    let auth = match handle
        .authenticate_publickey_with(
            cfg.user.as_str(),
            PublicKey::from(public),
            None,
            &mut foreign,
        )
        .await
    {
        Ok(auth) => auth,
        // russh could not send the request or the signature: the connection is gone.
        Err(SignError::Send(_)) => return Err(lost()),
        Err(e) => return Err(ConnectError::Auth(e.to_string())),
    };
    if !auth.success() {
        // russh reports a connection that ended mid-authentication as a failure.
        if handle.is_closed() {
            return Err(lost());
        }
        return Err(ConnectError::Auth(format!(
            "{host} rejected the key for user {}: {auth:?}",
            cfg.user
        )));
    }

    match handle
        .channel_open_direct_streamlocal(cfg.socket_path.as_str())
        .await
    {
        Ok(ch) => Ok((ch, "streamlocal")),
        Err(russh::Error::ChannelOpenFailure(reason)) => {
            let refused = format!(
                "direct-streamlocal {} refused ({reason:?})",
                cfg.socket_path
            );
            let Some(command) = exec_command else {
                return Err(ConnectError::Channel(refused));
            };
            events(format!("{refused} host={host}; trying the exec fallback"));
            let ch = handle
                .channel_open_session()
                .await
                .map_err(|e| ConnectError::Channel(format!("{refused}; exec session: {e}")))?;
            ch.exec(true, command)
                .await
                .map_err(|e| ConnectError::Channel(format!("{refused}; exec: {e}")))?;
            Ok((ch, "exec"))
        }
        Err(e) => Err(ConnectError::Channel(format!(
            "direct-streamlocal {}: {e}",
            cfg.socket_path
        ))),
    }
}

/// A second mux channel on an established connection, for the §4.3 side session: the same
/// transport as the connection's main channel (`"streamlocal"` to the same socket, or `"exec"`
/// with the same validated proxy command). Never a second SSH connection.
pub(crate) async fn open_side_channel(
    handle: &client::Handle<Handler>,
    cfg: &HostConfig,
    transport: &str,
) -> Result<russh::ChannelStream<client::Msg>, String> {
    if transport == "exec" {
        let command = configured_exec_command(cfg)
            .map_err(|e| e.to_string())?
            .ok_or("the exec fallback is not configured")?;
        let ch = handle
            .channel_open_session()
            .await
            .map_err(|e| format!("exec session: {e}"))?;
        ch.exec(true, command)
            .await
            .map_err(|e| format!("exec: {e}"))?;
        return Ok(ch.into_stream());
    }
    handle
        .channel_open_direct_streamlocal(cfg.socket_path.as_str())
        .await
        .map(|ch| ch.into_stream())
        .map_err(|e| format!("direct-streamlocal {}: {e}", cfg.socket_path))
}

/// True for a Tailscale MagicDNS name (`*.ts.net`, any case, optional trailing dot).
pub(crate) fn is_tailnet_name(host: &str) -> bool {
    let h = host.trim_end_matches('.').to_ascii_lowercase();
    h.ends_with(".ts.net")
}

/// §4.6: a `*.ts.net` name that fails to *resolve* means Tailscale is down on this device.
/// A TCP failure after resolution does not.
pub(crate) fn tailscale_down(host: &str, err: &ConnectError) -> bool {
    matches!(err, ConnectError::Resolve { .. }) && is_tailnet_name(host)
}

/// The SSH host cannot be reached: its name does not resolve, or no address accepts a TCP
/// connection. Only these failures leave the outcome to the LAN host (§4.6); an SSH, auth or
/// channel error means the host answered.
fn unreachable(err: &ConnectError) -> bool {
    matches!(err, ConnectError::Resolve { .. } | ConnectError::Tcp { .. })
}

/// The error of a connect that failed on `ssh_host`, which could not be reached, and on the LAN
/// host. The LAN host's error decides, with two exceptions:
/// - A LAN host that presents another host key is another machine on a network that uses the
///   same addresses (common home-router subnets), not this host with a new key: the `ssh_host`
///   error stands, with the mismatch added to its reason, and the host-key alarm is not raised.
/// - An `ssh_host` that got no answer keeps the host stopped (§4.6): a retry would try that
///   address again first.
fn lan_fallback_error(first: ConnectError, lan_err: ConnectError) -> ConnectError {
    if matches!(lan_err, ConnectError::HostKeyMismatch { .. }) {
        return match first {
            ConnectError::Resolve { host, reason } => ConnectError::Resolve {
                host,
                reason: format!("{reason}; LAN host: {lan_err}"),
            },
            ConnectError::Tcp { detail, timed_out } => ConnectError::Tcp {
                detail: format!("{detail}; LAN host: {lan_err}"),
                timed_out,
            },
            other => other,
        };
    }
    let ConnectError::Tcp {
        detail: first_detail,
        timed_out: true,
    } = first
    else {
        return lan_err;
    };
    match lan_err {
        ConnectError::Tcp { detail, .. } => ConnectError::Tcp {
            detail: format!("{first_detail}; {detail}"),
            timed_out: true,
        },
        // An auth failure, an unpinned key or the configuration: needs the user.
        e if e.terminal_state().is_some() => e,
        e => ConnectError::Tcp {
            detail: format!("{first_detail}; then {e}"),
            timed_out: true,
        },
    }
}

/// How [`race_lan`] ended.
enum Raced<T> {
    /// An attempt connected. `first_err` is `ssh_host`'s error if it had failed by then.
    Won {
        est: T,
        first_err: Option<ConnectError>,
    },
    /// Nothing connected. `lan_err` is the LAN host's error when it decides the outcome together
    /// with `ssh_host`'s; it is `None` when the LAN host was not tried or `ssh_host` answered.
    Lost {
        first_err: ConnectError,
        lan_err: Option<ConnectError>,
    },
}

/// §4.6: `first` (`ssh_host`) runs alone for `head_start`, then the LAN host runs alongside it.
/// The first attempt to connect wins; the other is dropped, which shuts its socket down.
/// - `first` that cannot be reached ([`unreachable`]) within the head start starts the LAN host
///   at once.
/// - `first` that has its TCP connection when the head start ends (`first_reached`) has a working
///   path: it is not raced, so a slow SSH handshake over Tailscale stays on Tailscale.
/// - `first` that fails with an answer from the host (an SSH, auth or channel error) decides:
///   the LAN host is not started, or is dropped.
/// - When both finish in the same poll, `first` wins.
///
/// `start_lan` is told whether `first` is still running.
async fn race_lan<T, F, L>(
    first: F,
    first_reached: &AtomicBool,
    start_lan: impl FnOnce(bool) -> L,
    head_start: Duration,
) -> Raced<T>
where
    F: Future<Output = Result<T, ConnectError>>,
    L: Future<Output = Result<T, ConnectError>>,
{
    fn settle<T>(first_err: ConnectError, lan: Result<T, ConnectError>) -> Raced<T> {
        match lan {
            Ok(est) => Raced::Won {
                est,
                first_err: Some(first_err),
            },
            Err(lan_err) => Raced::Lost {
                first_err,
                lan_err: Some(lan_err),
            },
        }
    }
    tokio::pin!(first);
    let within_head_start = tokio::select! {
        biased;
        r = &mut first => Some(r),
        _ = tokio::time::sleep(head_start) => None,
    };
    let first_result = match within_head_start {
        Some(r) => r,
        None if first_reached.load(Ordering::Relaxed) => (&mut first).await,
        None => {
            let lan = start_lan(true);
            tokio::pin!(lan);
            return tokio::select! {
                biased;
                r = &mut first => match r {
                    Ok(est) => Raced::Won { est, first_err: None },
                    Err(first_err) if !unreachable(&first_err) => Raced::Lost { first_err, lan_err: None },
                    Err(first_err) => settle(first_err, lan.await),
                },
                r = &mut lan => match r {
                    Ok(est) => Raced::Won { est, first_err: None },
                    Err(lan_err) => match first.await {
                        Ok(est) => Raced::Won { est, first_err: None },
                        Err(first_err) if !unreachable(&first_err) => Raced::Lost { first_err, lan_err: None },
                        Err(first_err) => settle(first_err, Err(lan_err)),
                    },
                },
            };
        }
    };
    match first_result {
        Ok(est) => Raced::Won {
            est,
            first_err: None,
        },
        Err(first_err) if !unreachable(&first_err) => Raced::Lost {
            first_err,
            lan_err: None,
        },
        Err(first_err) => settle(first_err, start_lan(false).await),
    }
}

/// Connects to the host record: `ssh_host`, raced against the LAN host with the same pin when one
/// is configured ([`race_lan`]). `on_try` is called with each host name before it is tried.
/// Returns the result and whether Tailscale was found down.
pub(crate) async fn establish(
    cfg: &HostConfig,
    signer: &Arc<dyn SshSigner>,
    counters: &Arc<SshCounters>,
    events: &SshEventFn,
    on_try: &(dyn Fn(&str) + Send + Sync),
) -> (Result<Established, ConnectError>, bool) {
    let exec_command = match configured_exec_command(cfg) {
        Ok(c) => c,
        Err(e) => return (Err(e), false),
    };
    let exec_command = exec_command.as_deref();
    let ssh_host = cfg.ssh_host.as_str();
    let cause = |err: &ConnectError| {
        if tailscale_down(ssh_host, err) {
            format!("tailscale not connected: {err}")
        } else {
            format!("{ssh_host} unreachable: {err}")
        }
    };
    on_try(ssh_host);
    let ssh_host_reached = AtomicBool::new(false);
    let first = async {
        let tcp = tcp_connect(ssh_host, cfg.port).await?;
        ssh_host_reached.store(true, Ordering::Relaxed);
        connect_over(tcp, cfg, ssh_host, exec_command, signer, counters, events).await
    };
    let Some(lan) = cfg.lan_host.as_deref().filter(|l| !l.is_empty()) else {
        let result = first.await;
        let down = matches!(&result, Err(e) if tailscale_down(ssh_host, e));
        if let (true, Err(e)) = (down, &result) {
            events(format!("{}; no LAN host configured", cause(e)));
        }
        return (result, down);
    };
    let cause = &cause;
    let first = async move {
        let result = first.await;
        if let Err(e) = &result {
            if unreachable(e) {
                events(cause(e));
            }
        }
        result
    };
    let start_lan = |alongside: bool| {
        if alongside {
            events(format!(
                "{ssh_host} has no TCP connection after {} ms; trying LAN host {lan} alongside it",
                LAN_HEAD_START.as_millis()
            ));
        } else {
            events(format!("trying LAN host {lan}"));
        }
        on_try(lan);
        async move {
            let result = connect_host(cfg, lan, exec_command, signer, counters, events).await;
            if let Err(e) = &result {
                events(format!("LAN host {lan} failed: {e}"));
            }
            result
        }
    };
    match race_lan(first, &ssh_host_reached, start_lan, LAN_HEAD_START).await {
        Raced::Won { est, first_err } => {
            let down = first_err.is_some_and(|e| tailscale_down(ssh_host, &e));
            (Ok(est), down)
        }
        Raced::Lost { first_err, lan_err } => {
            let down = tailscale_down(ssh_host, &first_err);
            let err = match lan_err {
                Some(lan_err) => lan_fallback_error(first_err, lan_err),
                None => first_err,
            };
            (Err(err), down)
        }
    }
}

/// Graceful close: SSH_MSG_DISCONNECT (by application), then up to [`CLOSE_TIMEOUT`] for russh's
/// connection task to shut the socket down, so the host's sshd session exits at once instead of
/// after ClientAlive. Past the bound the handle is dropped; the connection task then ends as
/// soon as its last sender is gone.
pub(crate) async fn close(handle: client::Handle<Handler>, events: &SshEventFn, host: &str) {
    let sent = tokio::time::timeout(
        CLOSE_TIMEOUT,
        handle.disconnect(russh::Disconnect::ByApplication, "iwez disconnect", "en"),
    )
    .await;
    match sent {
        Ok(Ok(())) => {
            events(format!("graceful disconnect sent host={host}"));
            if tokio::time::timeout(CLOSE_TIMEOUT, handle).await.is_err() {
                events(format!(
                    "connection still open {} ms after disconnect host={host}",
                    CLOSE_TIMEOUT.as_millis()
                ));
            }
        }
        Ok(Err(e)) => events(format!("graceful disconnect not sent: {e} host={host}")),
        Err(_) => events(format!(
            "graceful disconnect not sent: timed out host={host}"
        )),
    }
}

/// [`close`] for a connection whose handle is shared with side-channel openers. If one still
/// holds it (a side channel opening at this moment), the disconnect is sent without waiting for
/// the socket to close; the connection task ends once the last handle is dropped.
pub(crate) async fn close_shared(
    handle: Arc<client::Handle<Handler>>,
    events: &SshEventFn,
    host: &str,
) {
    match Arc::try_unwrap(handle) {
        Ok(handle) => close(handle, events, host).await,
        Err(shared) => {
            let sent = tokio::time::timeout(
                CLOSE_TIMEOUT,
                shared.disconnect(russh::Disconnect::ByApplication, "iwez disconnect", "en"),
            )
            .await;
            match sent {
                Ok(Ok(())) => events(format!(
                    "graceful disconnect sent host={host} (side channel still opening)"
                )),
                Ok(Err(e)) => events(format!("graceful disconnect not sent: {e} host={host}")),
                Err(_) => events(format!(
                    "graceful disconnect not sent: timed out host={host}"
                )),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::ecdsa::signature::{Signer, Verifier};

    const SOCK: &str = "/run/user/1000/wezterm/sock";
    const WEZ: &str = "/usr/bin/wezterm";

    #[test]
    fn exec_command_is_exactly_the_fallback_form() {
        assert_eq!(
            exec_proxy_command(SOCK, WEZ).unwrap(),
            "env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=/run/user/1000/wezterm/sock /usr/bin/wezterm cli --prefer-mux --no-auto-start proxy"
        );
        assert_eq!(
            exec_proxy_command("/Users/alice/.local/share/wezterm/sock", "/opt/homebrew/bin/wezterm").unwrap(),
            "env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=/Users/alice/.local/share/wezterm/sock /opt/homebrew/bin/wezterm cli --prefer-mux --no-auto-start proxy"
        );
    }

    #[test]
    fn exec_wezterm_path_cannot_change_the_command() {
        // Each would clear or override the environment, add an option or a second command,
        // or reach another binary.
        let bypass = [
            "env -i /usr/bin/wezterm",
            "-",
            "-i",
            "--ignore-environment",
            "/usr/bin/env -i /usr/bin/wezterm",
            "sudo -i /usr/bin/wezterm",
            "/usr/bin/wezterm;rm",
            "/usr/bin/wezterm; /usr/bin/wezterm",
            "/usr/bin/wezterm && true",
            "/usr/bin/wezterm|cat",
            "/usr/bin/wezterm cli",
            "/usr/bin/wez\tterm",
            "/usr/bin/wez\nterm",
            "'/usr/bin/wezterm'",
            "\"/usr/bin/wezterm\"",
            "/usr/bin/$(wezterm)",
            "/usr/bin/`wezterm`",
            "/usr/bin/${HOME}",
            "~/bin/wezterm",
            "/usr/../usr/bin/wezterm",
            "/usr/./bin/wezterm",
            "/usr//bin/wezterm",
            "/usr/bin/wezterm/",
            "/",
            "",
            "usr/bin/wezterm",
            "WEZTERM_UNIX_SOCKET=/x /usr/bin/wezterm",
            "/usr/bin/wézterm",
        ];
        for path in bypass {
            assert!(
                exec_proxy_command(SOCK, path).is_err(),
                "wezterm path accepted: {path:?}"
            );
        }
    }

    #[test]
    fn exec_socket_path_cannot_change_the_command() {
        let bypass = [
            "/tmp/iwez-x/../../run/user/1000/wezterm/sock",
            "/tmp/./sock",
            "/tmp//sock",
            "relative/sock",
            "/tmp/sock -u WEZTERM_UNIX_SOCKET",
            "/tmp/sock;true",
            "/tmp/sock env -i",
            "/tmp/$(id)",
            "/tmp/'sock'",
            "/tmp/sock\"",
            "/tmp/s ock",
            "/tmp/sock=x",
            "",
        ];
        for path in bypass {
            assert!(
                exec_proxy_command(path, WEZ).is_err(),
                "socket path accepted: {path:?}"
            );
        }
    }

    fn test_key() -> p256::ecdsa::SigningKey {
        p256::ecdsa::SigningKey::from_slice(&[7u8; 32]).unwrap()
    }

    fn test_public_key() -> PublicKey {
        let sec1 = test_key().verifying_key().to_sec1_point(false);
        PublicKey::from(EcdsaPublicKey::from_sec1_bytes(sec1.as_bytes()).unwrap())
    }

    #[test]
    fn fingerprint_is_ssh_keygen_format() {
        // `ssh-keygen -lf` of the scalar-7 key's authorized_keys line prints
        // `256 SHA256:ZV2bFitY8/5t39DITy20N/r8HKhvJ0slnPrrTbvzAcQ (ECDSA)`.
        assert_eq!(
            host_key_fingerprint(&test_public_key()),
            "SHA256:ZV2bFitY8/5t39DITy20N/r8HKhvJ0slnPrrTbvzAcQ"
        );
    }

    #[test]
    fn pin_comparison_ignores_padding_and_whitespace_only() {
        let fp = host_key_fingerprint(&test_public_key());
        assert!(pin_matches(&fp, &fp));
        assert!(pin_matches(&format!(" {fp}= \n"), &fp));
        assert!(!pin_matches(&fp.to_lowercase(), &fp));
        assert!(!pin_matches(fp.trim_start_matches("SHA256:"), &fp));
        assert!(!pin_matches(&fp[..fp.len() - 1], &fp));
    }

    #[test]
    fn signature_blob_appends_a_verifiable_ssh_signature() {
        let key = test_key();
        let data = b"session id and userauth request".to_vec();
        let raw: p256::ecdsa::Signature = key.sign(&data);
        let mut blob = data.clone();
        append_ssh_signature(&mut blob, &raw.to_bytes()).unwrap();

        assert_eq!(
            &blob[..data.len()],
            &data[..],
            "the signed data is kept in front"
        );
        let rest = &blob[data.len()..];
        let len = u32::from_be_bytes(rest[..4].try_into().unwrap()) as usize;
        assert_eq!(
            rest.len(),
            4 + len,
            "exactly one length-prefixed signature is appended"
        );
        let inner = &rest[4..];
        assert_eq!(&inner[..4], &19u32.to_be_bytes());
        assert_eq!(&inner[4..23], b"ecdsa-sha2-nistp256");
        let sig = ssh_key::Signature::try_from(inner).unwrap();
        let sig = p256::ecdsa::Signature::try_from(&sig).unwrap();
        key.verifying_key().verify(&data, &sig).unwrap();
        assert!(key.verifying_key().verify(b"other data", &sig).is_err());
    }

    #[test]
    fn signature_blob_rejects_non_r_s_input() {
        let mut blob = vec![1, 2, 3];
        assert!(append_ssh_signature(&mut blob, &[0u8; 63]).is_err());
        assert!(
            append_ssh_signature(&mut blob, &[0u8; 64]).is_err(),
            "r = s = 0 is not a signature"
        );
        assert_eq!(blob, vec![1, 2, 3], "nothing appended on error");
    }

    #[test]
    fn tailnet_names() {
        assert!(is_tailnet_name("devhost.example.ts.net"));
        assert!(is_tailnet_name("Devhost.Example.TS.NET."));
        assert!(!is_tailnet_name("devhost"));
        assert!(!is_tailnet_name("ts.net"));
        assert!(!is_tailnet_name("devhost.ts.network"));
        assert!(!is_tailnet_name("100.64.0.1"));
    }

    #[test]
    fn only_a_dns_failure_of_a_tailnet_name_means_tailscale_down() {
        let dns = ConnectError::Resolve {
            host: "x".into(),
            reason: "nodename nor servname provided".into(),
        };
        let tcp = ConnectError::Tcp {
            detail: "connection refused".into(),
            timed_out: false,
        };
        assert!(tailscale_down("devhost.example.ts.net", &dns));
        assert!(!tailscale_down("devhost.example.ts.net", &tcp));
        assert!(!tailscale_down("devhost", &dns));
    }

    #[tokio::test]
    async fn resolution_failure_and_tcp_failure_are_told_apart() {
        match tcp_connect("iwez-no-such-host.invalid", 22).await {
            Err(ConnectError::Resolve { host, .. }) => {
                assert_eq!(host, "iwez-no-such-host.invalid")
            }
            other => panic!("expected a resolve error, got {:?}", other.map(|_| ())),
        }
        // A port nothing listens on: resolves, then the TCP connect fails.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);
        match tcp_connect("127.0.0.1", port).await {
            // A refusal is an answer: the host keeps retrying.
            Err(ConnectError::Tcp {
                timed_out: false,
                ..
            }) => {}
            other => panic!("expected a TCP error, got {:?}", other.map(|_| ())),
        }
    }

    #[test]
    fn terminal_errors() {
        let unknown = ConnectError::HostKeyUnknown {
            host: "h".into(),
            port: 22,
            offered: "SHA256:a".into(),
        };
        assert_eq!(
            unknown.terminal_state(),
            Some(HostState::HostKeyUnknown {
                host: "h".into(),
                port: 22,
                offered: "SHA256:a".into()
            })
        );
        assert!(matches!(
            ConnectError::Auth("no".into()).terminal_state(),
            Some(HostState::AuthFailed { .. })
        ));
        assert!(matches!(
            ConnectError::Config("bad".into()).terminal_state(),
            Some(HostState::Offline {
                will_retry: false,
                ..
            })
        ));
        assert!(ConnectError::Tcp {
            detail: "refused".into(),
            timed_out: false
        }
        .terminal_state()
        .is_none());
        assert!(matches!(
            ConnectError::Tcp {
                detail: "h:22 (100.64.0.2:22): timed out".into(),
                timed_out: true
            }
            .terminal_state(),
            Some(HostState::Offline {
                will_retry: false,
                ..
            })
        ));
        assert!(ConnectError::Resolve {
            host: "h".into(),
            reason: "r".into()
        }
        .terminal_state()
        .is_none());
        assert!(ConnectError::Channel("refused".into())
            .terminal_state()
            .is_none());
    }

    #[test]
    fn lan_fallback_error_keeps_a_host_that_got_no_answer_stopped() {
        let no_answer = || ConnectError::Tcp {
            detail: "mac.example.ts.net:22 (100.64.0.3:22): timed out".into(),
            timed_out: true,
        };
        let refused = || ConnectError::Tcp {
            detail: "mac.example.ts.net:22 (100.64.0.3:22): Connection refused".into(),
            timed_out: false,
        };
        let lan_no_route = || ConnectError::Tcp {
            detail: "192.168.1.2:22 (192.168.1.2:22): No route to host".into(),
            timed_out: false,
        };
        let stops = |e: &ConnectError| {
            matches!(
                e.terminal_state(),
                Some(HostState::Offline {
                    will_retry: false,
                    ..
                })
            )
        };

        // `ssh_host` got no answer: the host stops whatever the LAN host's failure was, and the
        // reason names both attempts.
        let e = lan_fallback_error(no_answer(), lan_no_route());
        assert!(stops(&e), "{e}");
        assert!(e.to_string().contains("100.64.0.3"), "{e}");
        assert!(e.to_string().contains("192.168.1.2"), "{e}");
        let e = lan_fallback_error(no_answer(), ConnectError::Channel("refused".into()));
        assert!(stops(&e), "{e}");
        assert!(e.to_string().contains("channel: refused"), "{e}");
        // A LAN host with another host key is another machine: no host-key alarm, and the
        // `ssh_host` error stands (here: stopped; after a refusal: retrying).
        let mismatch = || ConnectError::HostKeyMismatch {
            host: "192.168.1.2".into(),
            port: 22,
            expected: "SHA256:a".into(),
            offered: "SHA256:b".into(),
        };
        let e = lan_fallback_error(no_answer(), mismatch());
        assert!(stops(&e), "{e}");
        assert!(e.to_string().contains("offered SHA256:b"), "{e}");
        let e = lan_fallback_error(refused(), mismatch());
        assert!(
            matches!(
                e,
                ConnectError::Tcp {
                    timed_out: false,
                    ..
                }
            ),
            "{e}"
        );

        // `ssh_host` answered or did not resolve: the LAN host's error decides.
        let e = lan_fallback_error(refused(), lan_no_route());
        assert!(e.terminal_state().is_none(), "{e}");
        let dns = ConnectError::Resolve {
            host: "mac.example.ts.net".into(),
            reason: "nodename nor servname provided".into(),
        };
        assert!(stops(&lan_fallback_error(dns, no_answer())));
    }

    type Attempt = Result<u8, ConnectError>;

    fn timed_out() -> ConnectError {
        ConnectError::Tcp {
            detail: "mac.example.ts.net:22 (100.64.0.3:22): timed out".into(),
            timed_out: true,
        }
    }

    async fn after(ms: u64, result: Attempt) -> Attempt {
        tokio::time::sleep(Duration::from_millis(ms)).await;
        result
    }

    fn never_started(_: bool) -> std::future::Ready<Attempt> {
        panic!("the LAN host was started")
    }

    /// `ssh_host` has no TCP connection yet.
    fn no_tcp() -> AtomicBool {
        AtomicBool::new(false)
    }

    #[tokio::test]
    async fn race_lan_tries_the_lan_host_after_the_head_start_and_takes_the_first_to_connect() {
        let head_start = Duration::from_millis(50);
        let started = std::time::Instant::now();
        let alongside = std::cell::Cell::new(None);
        let out = race_lan(
            std::future::pending::<Attempt>(),
            &no_tcp(),
            |a| {
                alongside.set(Some(a));
                std::future::ready(Ok(2))
            },
            head_start,
        )
        .await;
        assert!(matches!(
            out,
            Raced::Won {
                est: 2,
                first_err: None
            }
        ));
        assert_eq!(alongside.get(), Some(true));
        assert!(started.elapsed() >= head_start);

        // `ssh_host` connecting within the head start: the LAN host is never tried.
        let out = race_lan(
            after(10, Ok(1)),
            &no_tcp(),
            never_started,
            Duration::from_secs(10),
        )
        .await;
        assert!(matches!(out, Raced::Won { est: 1, .. }));
        // Both running: `ssh_host` connecting first wins over a LAN host still connecting.
        let out = race_lan(
            after(100, Ok(1)),
            &no_tcp(),
            |_| std::future::pending(),
            Duration::from_millis(10),
        )
        .await;
        assert!(matches!(out, Raced::Won { est: 1, .. }));
    }

    #[tokio::test]
    async fn race_lan_does_not_race_an_ssh_host_that_has_its_tcp_connection() {
        let reached = AtomicBool::new(true);
        let out = race_lan(
            after(100, Ok(1)),
            &reached,
            never_started,
            Duration::from_millis(10),
        )
        .await;
        assert!(matches!(out, Raced::Won { est: 1, .. }));
        let out = race_lan(
            after(100, Err(ConnectError::Ssh("handshake timed out".into()))),
            &reached,
            never_started,
            Duration::from_millis(10),
        )
        .await;
        assert!(matches!(
            out,
            Raced::Lost {
                first_err: ConnectError::Ssh(_),
                lan_err: None
            }
        ));
    }

    #[tokio::test]
    async fn race_lan_tries_the_lan_host_at_once_when_ssh_host_cannot_be_reached() {
        let started = std::time::Instant::now();
        let alongside = std::cell::Cell::new(None);
        let dns = ConnectError::Resolve {
            host: "mac.example.ts.net".into(),
            reason: "nodename nor servname provided".into(),
        };
        let out = race_lan(
            std::future::ready(Err(dns)),
            &no_tcp(),
            |a| {
                alongside.set(Some(a));
                std::future::ready(Ok(2))
            },
            Duration::from_secs(10),
        )
        .await;
        // `ssh_host`'s error is kept: it tells whether Tailscale is down.
        assert!(matches!(
            out,
            Raced::Won {
                est: 2,
                first_err: Some(ConnectError::Resolve { .. })
            }
        ));
        assert_eq!(alongside.get(), Some(false));
        assert!(started.elapsed() < Duration::from_secs(5));

        // Unreachable after the LAN host started: the LAN host still connecting wins, and
        // `ssh_host`'s error is kept.
        let out = race_lan(
            after(20, Err(timed_out())),
            &no_tcp(),
            |_| after(100, Ok(2)),
            Duration::from_millis(10),
        )
        .await;
        assert!(matches!(
            out,
            Raced::Won {
                est: 2,
                first_err: Some(ConnectError::Tcp {
                    timed_out: true,
                    ..
                })
            }
        ));
    }

    #[tokio::test]
    async fn race_lan_lets_an_answer_from_ssh_host_decide() {
        let auth = || ConnectError::Auth("rejected".into());
        // Within the head start: the LAN host is never tried.
        let out = race_lan(
            after(10, Err(auth())),
            &no_tcp(),
            never_started,
            Duration::from_secs(10),
        )
        .await;
        assert!(matches!(
            out,
            Raced::Lost {
                first_err: ConnectError::Auth(_),
                lan_err: None
            }
        ));
        // After it: the LAN host still connecting is dropped.
        let out = race_lan(
            after(100, Err(auth())),
            &no_tcp(),
            |_| std::future::pending(),
            Duration::from_millis(10),
        )
        .await;
        assert!(matches!(
            out,
            Raced::Lost {
                first_err: ConnectError::Auth(_),
                lan_err: None
            }
        ));
    }

    #[tokio::test]
    async fn race_lan_waits_for_ssh_host_after_the_lan_host_fails() {
        let refused = || ConnectError::Tcp {
            detail: "192.168.1.2:22: connection refused".into(),
            timed_out: false,
        };
        let head_start = Duration::from_millis(10);
        let out = race_lan(
            after(100, Ok(1)),
            &no_tcp(),
            |_| std::future::ready(Err(refused())),
            head_start,
        )
        .await;
        assert!(matches!(out, Raced::Won { est: 1, .. }));
        // `ssh_host` then answering with an error: that error alone decides.
        let out = race_lan(
            after(100, Err(ConnectError::Auth("rejected".into()))),
            &no_tcp(),
            |_| std::future::ready(Err(refused())),
            head_start,
        )
        .await;
        assert!(matches!(
            out,
            Raced::Lost {
                first_err: ConnectError::Auth(_),
                lan_err: None
            }
        ));
        // Both fail to be reached: both errors decide, so an `ssh_host` that got no answer keeps
        // the host stopped ([`lan_fallback_error`]).
        let out = race_lan(
            after(100, Err(timed_out())),
            &no_tcp(),
            |_| std::future::ready(Err(refused())),
            head_start,
        )
        .await;
        assert!(matches!(
            out,
            Raced::Lost {
                first_err: ConnectError::Tcp {
                    timed_out: true,
                    ..
                },
                lan_err: Some(ConnectError::Tcp { .. })
            }
        ));
    }
}
