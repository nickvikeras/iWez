//! The loopback forward of a browser login (DESIGN §4.9). An open-URL request carries the loopback
//! ports on the host where the program that asked waits for the browser's callback (the ports the
//! `open_url` user var listed, or the URL's `redirect_uri=http://127.0.0.1:PORT` or
//! `…localhost:PORT`). While the app shows the login for such a request, the device listens on
//! the same ports of its own loopback addresses and pipes each accepted connection through one
//! `direct-tcpip` channel to `localhost` on that port on the host, over the host's existing SSH
//! connection (§6.2: never a second connection), as the desktop's `ssh -L PORT:…:PORT` does
//! (`bin/wezterm-open-remote-url`).
//!
//! Limits:
//! - The only target is `localhost` on the host, on the port the connection came in on.
//! - The device side binds its loopback interface only (`127.0.0.1` and `::1`, as the browser may
//!   resolve `localhost` to either), so only processes on the device can connect. A port already
//!   taken on the device is skipped whole; the others still listen.
//! - It runs until [`LoopbackForward::stop`] (the app stops it when the login sheet closes), the
//!   host is removed, or [`FORWARD_LIFETIME`] (5 minutes, the desktop forward's lifetime) passes;
//!   then it stops listening and closes every forwarded connection.
//! - Nothing is sent to the mux: no PDU, so the §4.3 allowlist and the PDU trace do not see it.
//!
//! Each forward logs one SSH-event line when it starts listening, one per connection, one when a
//! request was served and one when it ends; the lines never contain the bytes forwarded.

use crate::host::HostInner;
use crate::RUNTIME;
use russh::client;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::{Arc, Weak};
use std::task::Poll;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, watch};
use tokio::task::JoinSet;
use tokio::time::Instant;

/// What each forwarded connection asks the host's sshd to connect to, on the connection's port.
/// The ports come without a host; the host resolves `localhost` its own way.
const TARGET_HOST: &str = "localhost";
/// The longest a forward listens: the desktop forward's `sleep 300`, and how long a CLI's OAuth
/// login waits for its callback.
pub(crate) const FORWARD_LIFETIME: Duration = Duration::from_secs(300);
/// How long an accepted connection waits for a live SSH connection (a reconnect after the app
/// came back from the background) before it is closed.
const CONNECTION_WAIT: Duration = Duration::from_secs(15);
const CONNECTION_POLL: Duration = Duration::from_millis(250);
/// Opening the `direct-tcpip` channel must succeed within this.
const CHANNEL_OPEN_TIMEOUT: Duration = Duration::from_secs(10);
/// A response whose connection stays open (keep-alive) counts as served this long after its first
/// byte.
const SERVED_AFTER_FIRST_BYTE: Duration = Duration::from_secs(2);
/// How long binding keeps retrying an address that is in use, so a forward started while an
/// earlier one on the same port is still stopping waits for that one to let go of it. Every
/// address waits within the same window.
const BIND_RETRY: Duration = Duration::from_secs(1);
const BIND_POLL: Duration = Duration::from_millis(50);
/// Waits after an `accept` error before listening again.
const RELISTEN_DELAY: Duration = Duration::from_millis(200);

/// What one forward reports, from the core's runtime.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum LoopbackForwardEvent {
    /// Listening on `addresses` (e.g. `127.0.0.1:17846`, `[::1]:17846`).
    Listening { addresses: Vec<String> },
    /// The forward never listened: no port, port 0, or no address could be bound. Nothing else
    /// follows.
    Failed { reason: String },
    /// A forwarded request was answered: a response from the host ended, or was still flowing
    /// 2 s after its first byte. Reported once.
    Served,
    /// The forward stopped listening and closed its connections: `stopped`, `expired after 300 s`,
    /// `host removed`, or `could not listen: …` after an `accept` error. Nothing else follows.
    Ended { reason: String },
}

/// Receives one forward's events, from the core's runtime.
#[uniffi::export(with_foreign)]
pub trait LoopbackForwardObserver: Send + Sync {
    fn on_forward_event(&self, event: LoopbackForwardEvent);
}

/// One running forward ([`crate::MuxHost::forward_loopback`]). Dropping it stops it too.
#[derive(uniffi::Object)]
pub struct LoopbackForward {
    stop: watch::Sender<bool>,
}

#[uniffi::export]
impl LoopbackForward {
    /// Stops listening and closes every forwarded connection; `Ended { reason: "stopped" }`
    /// follows unless the forward had already ended. Idempotent.
    pub fn stop(&self) {
        self.stop.send_replace(true);
    }
}

impl Drop for LoopbackForward {
    fn drop(&mut self) {
        self.stop.send_replace(true);
    }
}

/// Starts a forward of `ports` on `host`'s connection.
pub(crate) fn start(
    host: Weak<HostInner>,
    ports: Vec<u16>,
    observer: Arc<dyn LoopbackForwardObserver>,
) -> Arc<LoopbackForward> {
    let (stop, stopped) = watch::channel(false);
    // A host already gone gives a receiver whose sender is gone too: the forward ends at once.
    let host_alive = host
        .upgrade()
        .map_or_else(|| watch::channel(()).1, |inner| inner.alive.subscribe());
    RUNTIME.spawn(run(host, ports, observer, stopped, host_alive));
    Arc::new(LoopbackForward { stop })
}

/// The device's addresses for `ports`: both loopback addresses for each port, in the order the
/// ports come, without repeats.
fn local_addresses(ports: &[u16]) -> Result<Vec<SocketAddr>, String> {
    if ports.is_empty() {
        return Err("no callback port".into());
    }
    if ports.contains(&0) {
        return Err("port 0 is not a callback port".into());
    }
    let mut addresses = Vec::new();
    for &port in ports {
        for ip in [
            IpAddr::V4(Ipv4Addr::LOCALHOST),
            IpAddr::V6(Ipv6Addr::LOCALHOST),
        ] {
            let address = SocketAddr::new(ip, port);
            if !addresses.contains(&address) {
                addresses.push(address);
            }
        }
    }
    Ok(addresses)
}

/// What binding `addresses` gave.
struct Bound {
    /// In the order of the addresses.
    listeners: Vec<TcpListener>,
    /// One `address: error` per address not listened on, the skipped ports' bound ones included.
    skipped: Vec<String>,
}

/// Binds every address that can be bound, retrying the ones in use for up to [`BIND_RETRY`]. A
/// port with an address still in use then is taken on the device and skipped whole, so the
/// browser never reaches another program through one of its two addresses; an address that
/// fails otherwise (an unavailable family: no IPv6) is skipped alone. Fails only when nothing is
/// bound.
async fn bind_all(addresses: &[SocketAddr]) -> Result<Bound, String> {
    let give_up = Instant::now() + BIND_RETRY;
    let mut slots: Vec<Option<TcpListener>> = addresses.iter().map(|_| None).collect();
    let mut skipped = Vec::new();
    let mut taken_ports = Vec::new();
    let mut pending: Vec<usize> = (0..addresses.len()).collect();
    while !pending.is_empty() {
        let mut in_use = Vec::new();
        for index in pending {
            let address = addresses[index];
            match TcpListener::bind(address).await {
                Ok(listener) => slots[index] = Some(listener),
                Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                    if Instant::now() < give_up {
                        in_use.push(index);
                    } else {
                        skipped.push(format!("{address}: {e}"));
                        taken_ports.push(address.port());
                    }
                }
                Err(e) => skipped.push(format!("{address}: {e}")),
            }
        }
        if !in_use.is_empty() {
            tokio::time::sleep(BIND_POLL).await;
        }
        pending = in_use;
    }
    let mut listeners = Vec::new();
    for (address, slot) in addresses.iter().zip(slots) {
        let Some(listener) = slot else { continue };
        if taken_ports.contains(&address.port()) {
            skipped.push(format!("{address}: port taken on another address"));
        } else {
            listeners.push(listener);
        }
    }
    if listeners.is_empty() {
        return Err(format!("could not listen: {}", skipped.join("; ")));
    }
    Ok(Bound { listeners, skipped })
}

async fn accept_any(listeners: &[TcpListener]) -> std::io::Result<(TcpStream, SocketAddr)> {
    std::future::poll_fn(|cx| {
        for listener in listeners {
            if let Poll::Ready(accepted) = listener.poll_accept(cx) {
                return Poll::Ready(accepted);
            }
        }
        Poll::Pending
    })
    .await
}

/// What a forwarded connection tells the forward.
enum Note {
    /// The host sent the first byte of its response.
    ResponseStarted,
    /// The host's side of the connection ended after `bytes` of response.
    ResponseEnded { bytes: u64 },
}

async fn run(
    host: Weak<HostInner>,
    ports: Vec<u16>,
    observer: Arc<dyn LoopbackForwardObserver>,
    mut stopped: watch::Receiver<bool>,
    mut host_alive: watch::Receiver<()>,
) {
    let log = |line: String| {
        if let Some(host) = host.upgrade() {
            host.ssh_event(line);
        }
    };
    let port_list: Vec<String> = ports.iter().map(u16::to_string).collect();
    let target = format!("{TARGET_HOST}:{}", port_list.join(","));
    let addresses = match local_addresses(&ports) {
        Ok(addresses) => addresses,
        Err(reason) => {
            log(format!("forward failed target={target} reason={reason}"));
            observer.on_forward_event(LoopbackForwardEvent::Failed { reason });
            return;
        }
    };
    let mut listeners = match bind_all(&addresses).await {
        Ok(bound) => {
            if !bound.skipped.is_empty() {
                log(format!(
                    "forward skipped target={target} {}",
                    bound.skipped.join("; ")
                ));
            }
            bound.listeners
        }
        Err(reason) => {
            log(format!("forward failed target={target} reason={reason}"));
            observer.on_forward_event(LoopbackForwardEvent::Failed { reason });
            return;
        }
    };
    let listening: Vec<String> = listeners
        .iter()
        .filter_map(|l| l.local_addr().ok())
        .map(|a| a.to_string())
        .collect();
    log(format!(
        "forward listening {} target={target} on the host",
        listening.join(",")
    ));
    observer.on_forward_event(LoopbackForwardEvent::Listening {
        addresses: listening,
    });

    let deadline = Instant::now() + FORWARD_LIFETIME;
    let (notes_tx, mut notes) = mpsc::unbounded_channel();
    let mut connections = JoinSet::new();
    let mut next_id = 0u64;
    let mut served = false;
    let mut served_at: Option<Instant> = None;
    let reason = loop {
        let mut now_served = false;
        tokio::select! {
            // The value only ever changes to true; a dropped handle sent it before it went.
            _ = stopped.changed() => break "stopped".to_string(),
            _ = tokio::time::sleep_until(deadline) => {
                break format!("expired after {} s", FORWARD_LIFETIME.as_secs());
            }
            // The host never sends on it; this resolves only when the host is dropped.
            _ = host_alive.changed() => break "host removed".to_string(),
            accepted = accept_any(&listeners) => match accepted {
                Ok((socket, peer)) => {
                    next_id += 1;
                    connections.spawn(forward_connection(
                        host.clone(),
                        socket,
                        peer,
                        next_id,
                        notes_tx.clone(),
                    ));
                }
                Err(e) => {
                    // iOS can take a suspended app's listening sockets away; listen again.
                    log(format!("forward accept error={e}; listening again"));
                    drop(std::mem::take(&mut listeners));
                    tokio::time::sleep(RELISTEN_DELAY).await;
                    match bind_all(&addresses).await {
                        Ok(again) => listeners = again.listeners,
                        Err(reason) => break reason,
                    }
                }
            },
            Some(note) = notes.recv() => match note {
                Note::ResponseStarted => {
                    served_at.get_or_insert(Instant::now() + SERVED_AFTER_FIRST_BYTE);
                }
                Note::ResponseEnded { bytes } => now_served = bytes > 0,
            },
            _ = tokio::time::sleep_until(served_at.unwrap_or(deadline)), if served_at.is_some() && !served => {
                now_served = true;
            }
            Some(_) = connections.join_next() => {}
        }
        if now_served && !served {
            served = true;
            log(format!("forward served target={target}"));
            observer.on_forward_event(LoopbackForwardEvent::Served);
        }
    };
    drop(listeners);
    connections.abort_all();
    log(format!("forward ended target={target} reason={reason}"));
    observer.on_forward_event(LoopbackForwardEvent::Ended { reason });
}

/// The host's live SSH connection, waiting up to [`CONNECTION_WAIT`] for one.
async fn live_connection(
    host: &Weak<HostInner>,
) -> Result<Arc<client::Handle<crate::ssh::Handler>>, String> {
    let give_up = Instant::now() + CONNECTION_WAIT;
    loop {
        let Some(inner) = host.upgrade() else {
            return Err("host removed".into());
        };
        if let Some(handle) = inner.live_connection() {
            return Ok(handle);
        }
        drop(inner);
        if Instant::now() >= give_up {
            return Err(format!(
                "not connected within {} s",
                CONNECTION_WAIT.as_secs()
            ));
        }
        tokio::time::sleep(CONNECTION_POLL).await;
    }
}

/// Pipes one accepted connection through its own `direct-tcpip` channel to `localhost` on the
/// port it came in on, then logs it.
async fn forward_connection(
    host: Weak<HostInner>,
    socket: TcpStream,
    peer: SocketAddr,
    id: u64,
    notes: mpsc::UnboundedSender<Note>,
) {
    let started = Instant::now();
    let mut up = 0u64;
    let mut down = 0u64;
    let port = socket.local_addr().map(|a| a.port());
    let result = async {
        let port = port.as_ref().map_err(|e| format!("local address: {e}"))?;
        let handle = live_connection(&host).await?;
        let channel = tokio::time::timeout(
            CHANNEL_OPEN_TIMEOUT,
            handle.channel_open_direct_tcpip(
                TARGET_HOST,
                u32::from(*port),
                peer.ip().to_string(),
                u32::from(peer.port()),
            ),
        )
        .await
        .map_err(|_| {
            format!(
                "direct-tcpip: no answer within {} s",
                CHANNEL_OPEN_TIMEOUT.as_secs()
            )
        })?
        .map_err(|e| format!("direct-tcpip: {e}"))?;
        // Only the supervisor keeps the handle, so it can close the connection in full.
        drop(handle);
        pipe(socket, channel.into_stream(), &notes, &mut up, &mut down).await
    }
    .await;
    let elapsed_ms = started.elapsed().as_millis();
    let outcome = match result {
        Ok(()) => "ok=true".to_string(),
        Err(reason) => format!("ok=false reason={reason}"),
    };
    let port = port.map_or_else(|_| "?".to_string(), |p| p.to_string());
    if let Some(host) = host.upgrade() {
        host.ssh_event(format!(
            "forward connection n={id} target={TARGET_HOST}:{port} bytes_up={up} bytes_down={down} elapsed_ms={elapsed_ms} {outcome}"
        ));
    }
}

/// Copies both ways until both have ended, half-closing each side as its peer finishes; counts
/// the bytes and reports the response's first byte and its end.
async fn pipe(
    socket: TcpStream,
    channel: russh::ChannelStream<client::Msg>,
    notes: &mpsc::UnboundedSender<Note>,
    up: &mut u64,
    down: &mut u64,
) -> Result<(), String> {
    let (mut local_read, mut local_write) = socket.into_split();
    let (mut remote_read, mut remote_write) = tokio::io::split(channel);
    let upstream = async {
        let copied = tokio::io::copy(&mut local_read, &mut remote_write).await;
        let _ = remote_write.shutdown().await;
        copied
    };
    let downstream = async {
        let mut buf = vec![0u8; 16 * 1024];
        let mut total = 0u64;
        let copied = loop {
            let n = match remote_read.read(&mut buf).await {
                Ok(0) => break Ok(total),
                Ok(n) => n,
                Err(e) => break Err(e),
            };
            if total == 0 {
                let _ = notes.send(Note::ResponseStarted);
            }
            if let Err(e) = local_write.write_all(&buf[..n]).await {
                break Err(e);
            }
            total += n as u64;
        };
        let _ = local_write.shutdown().await;
        let _ = notes.send(Note::ResponseEnded { bytes: total });
        copied.map_err(|e| (e, total))
    };
    let (upstream, downstream) = tokio::join!(upstream, downstream);
    *up = *upstream.as_ref().unwrap_or(&0);
    *down = match &downstream {
        Ok(total) | Err((_, total)) => *total,
    };
    match (upstream, downstream) {
        (Ok(_), Ok(_)) => Ok(()),
        (Err(e), _) => Err(format!("from the device: {e}")),
        (_, Err((e, _))) => Err(format!("from the host: {e}")),
    }
}
