//! The real `MuxHost` against an in-process SSH server whose direct-streamlocal channel leads to
//! a scripted mux.
//! - §4.6 foreground: a live session whose `Ping` is answered, even seconds late, reports
//!   `Alive` and keeps its connection; one whose `Ping` goes unanswered reports `Reconnecting`
//!   after the 10 s probe timeout and is reconnected at once (attempt 1, no backoff).
//! - §4.6: a resume during a connect attempt lets it finish and cuts the next backoff short.
//! - §6.3: after a terminal state, `resume` and `network_changed` do not reconnect; `connect` does.
//! - §4.6: a connection lost, or stalled, during authentication or the SSH handshake is retried,
//!   and a stalled attempt's socket is closed.
//! - §4.6: an SSH host whose TCP connect fails falls back to the LAN host; one that presents
//!   another host key does not.

mod common;

use common::{next_request, spawn_sshd, test_keys, SoftSigner, TestKeys};
use iwez_core::*;
use iwez_mux::codec::{GetCodecVersionResponse, ListPanesResponse, Pdu, Pong};
use russh::keys::ssh_key::PublicKey;
use russh::server::{self, Auth, ChannelOpenHandle, Msg, Session};
use russh::Channel;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, Sender};
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::runtime::Runtime;

/// Whether the scripted mux answers `Ping`, how long it waits before answering, and how many mux
/// channels were opened.
#[derive(Default)]
struct MuxScript {
    answer_ping: AtomicBool,
    ping_delay_ms: AtomicU64,
    channels: AtomicUsize,
}

/// How the in-process server answers public-key authentication.
#[derive(Default)]
struct AuthScript {
    /// The next this many `auth_publickey` calls end the connection instead of answering.
    drop_connection: AtomicUsize,
    /// `auth_publickey` never answers.
    stall: AtomicBool,
    /// How many `auth_publickey` calls stalled.
    stalled: AtomicUsize,
}

/// Answers the handshake and `ListPanes` the way `sessionhandler.rs` does; `Ping` only while
/// `answer_ping` is set, after `ping_delay_ms`.
async fn scripted_mux(channel: Channel<Msg>, script: Arc<MuxScript>) {
    let mut stream = channel.into_stream();
    let mut buf = Vec::new();
    loop {
        let req = match next_request(&mut buf) {
            Some(req) => req,
            None => {
                let mut chunk = [0u8; 4096];
                match stream.read(&mut chunk).await {
                    Ok(0) | Err(_) => return,
                    Ok(n) => buf.extend_from_slice(&chunk[..n]),
                }
                continue;
            }
        };
        let reply = match req.pdu {
            Pdu::GetCodecVersion(_) => Pdu::GetCodecVersionResponse(GetCodecVersionResponse {
                codec_vers: iwez_mux::CODEC_VERSION,
                version_string: "scripted".into(),
                executable_path: "/scripted".into(),
                config_file_path: None,
            }),
            Pdu::ListPanes(_) => Pdu::ListPanesResponse(ListPanesResponse {
                tabs: vec![],
                tab_titles: vec![],
                window_titles: Default::default(),
            }),
            Pdu::Ping(_) if script.answer_ping.load(Ordering::SeqCst) => {
                let delay = script.ping_delay_ms.load(Ordering::SeqCst);
                tokio::time::sleep(Duration::from_millis(delay)).await;
                Pdu::Pong(Pong {})
            }
            Pdu::Ping(_) => continue,
            other => panic!("the client sent a PDU outside this script: {other:?}"),
        };
        let mut out = vec![];
        reply.encode(&mut out, req.serial).unwrap();
        if stream.write_all(&out).await.is_err() {
            return;
        }
    }
}

struct SshServer {
    user_key: PublicKey,
    script: Arc<MuxScript>,
    auth: Arc<AuthScript>,
}

impl server::Handler for SshServer {
    type Error = russh::Error;

    async fn auth_publickey(&mut self, _user: &str, key: &PublicKey) -> Result<Auth, Self::Error> {
        if self.auth.stall.load(Ordering::SeqCst) {
            self.auth.stalled.fetch_add(1, Ordering::SeqCst);
            std::future::pending::<()>().await;
        }
        let dropping =
            self.auth
                .drop_connection
                .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1));
        if dropping.is_ok() {
            return Err(russh::Error::Disconnect);
        }
        Ok(if key == &self.user_key {
            Auth::Accept
        } else {
            Auth::reject()
        })
    }

    async fn channel_open_direct_streamlocal(
        &mut self,
        channel: Channel<Msg>,
        _socket_path: &str,
        reply: ChannelOpenHandle,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        reply.accept().await;
        self.script.channels.fetch_add(1, Ordering::SeqCst);
        tokio::spawn(scripted_mux(channel, Arc::clone(&self.script)));
        Ok(())
    }
}

#[derive(Debug)]
enum Seen {
    State(HostState),
    Resume(ResumeOutcome),
}

struct Recorder(Sender<(Instant, Seen)>);

impl HostObserver for Recorder {
    fn on_state(&self, state: HostState) {
        let _ = self.0.send((Instant::now(), Seen::State(state)));
    }
    fn on_model(&self, _: u64, _: Vec<MuxWorkspace>) {}
    fn on_title(&self, _: u64, _: String) {}
    fn on_activity(&self, _: PaneActivity) {}
    fn on_marks_dropped(&self) {}
    fn on_alert(&self, _: PaneAlert) {}
    fn on_open_url(&self, _: OpenUrlRequest) {}
    fn on_palette(&self, _: PanePalette) {}
    fn on_links(&self, _: u64, _: Vec<PaneLink>) {}
    fn on_image(&self, _: u64, _: iwez_core::PaneImage) {}
    fn on_pane_gone(&self, _: u64) {}
    fn on_warning(&self, _: String) {}
    fn on_ingest(&self, _: IngestSample) {}
    fn on_resume(&self, outcome: ResumeOutcome) {
        let _ = self.0.send((Instant::now(), Seen::Resume(outcome)));
    }
    fn on_ssh_event(&self, _: String) {}
    fn on_action_result(&self, _: ActionResult) {}
}

/// The next observer call that `pick` accepts, skipping others; panics after 20 s (longer than
/// the core's 10 s connect-phase timeout).
fn wait_for<T>(
    rx: &Receiver<(Instant, Seen)>,
    what: &str,
    mut pick: impl FnMut(&Seen) -> Option<T>,
) -> (Instant, T) {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        let (at, seen) = rx
            .recv_timeout(left)
            .unwrap_or_else(|_| panic!("no {what} within 20 s"));
        if let Some(t) = pick(&seen) {
            return (at, t);
        }
    }
}

fn is_live(seen: &Seen) -> Option<()> {
    matches!(seen, Seen::State(HostState::Live { .. })).then_some(())
}

fn is_closed(seen: &Seen) -> Option<()> {
    matches!(seen, Seen::State(HostState::Closed)).then_some(())
}

fn runtime() -> Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
        .unwrap()
}

/// A running in-process SSH server and what a host needs to reach it.
struct Server {
    port: u16,
    /// The server's host key fingerprint.
    pin: String,
    user: p256::ecdsa::SigningKey,
    script: Arc<MuxScript>,
    auth: Arc<AuthScript>,
}

fn start_server(rt: &Runtime) -> Server {
    let TestKeys {
        host_key,
        pin,
        user,
        user_key,
    } = test_keys();
    let script = Arc::new(MuxScript::default());
    script.answer_ping.store(true, Ordering::SeqCst);
    let auth = Arc::new(AuthScript::default());

    let (accept_script, accept_auth) = (Arc::clone(&script), Arc::clone(&auth));
    let port = spawn_sshd(rt, host_key, move || SshServer {
        user_key: user_key.clone(),
        script: Arc::clone(&accept_script),
        auth: Arc::clone(&accept_auth),
    });
    Server {
        port,
        pin,
        user,
        script,
        auth,
    }
}

/// A host for `127.0.0.1:port` with `pin`, signing with `user`, and a weak reference to its
/// observer.
fn new_host(
    port: u16,
    pin: Option<String>,
    user: p256::ecdsa::SigningKey,
) -> (Arc<MuxHost>, Receiver<(Instant, Seen)>, Weak<Recorder>) {
    new_host_at("127.0.0.1", None, port, pin, user)
}

/// [`new_host`] with its SSH host and LAN fallback host.
fn new_host_at(
    ssh_host: &str,
    lan_host: Option<&str>,
    port: u16,
    pin: Option<String>,
    user: p256::ecdsa::SigningKey,
) -> (Arc<MuxHost>, Receiver<(Instant, Seen)>, Weak<Recorder>) {
    let (tx, rx) = std::sync::mpsc::channel();
    let observer = Arc::new(Recorder(tx));
    let weak = Arc::downgrade(&observer);
    let host = MuxHost::new(
        HostConfig {
            host_id: "scripted".into(),
            ssh_host: ssh_host.into(),
            lan_host: lan_host.map(str::to_string),
            port,
            user: "tester".into(),
            pinned_host_key: pin,
            socket_path: "/scripted/sock".into(),
            exec_wezterm_path: None,
            pdu_trace_path: None,
            client_name: "iWez (test)".into(),
        },
        Arc::new(SoftSigner(user)),
        observer,
    );
    (host, rx, weak)
}

/// §4.6: an SSH host that resolves but refuses the TCP connect is reached on its LAN host.
#[test]
fn an_ssh_host_that_refuses_falls_back_to_the_lan_host() {
    let rt = runtime();
    let server = start_server(&rt);
    // The server listens on 127.0.0.1 only: `::1` refuses the connect (or has no address).
    let (host, rx, _) = new_host_at(
        "::1",
        Some("127.0.0.1"),
        server.port,
        Some(server.pin.clone()),
        server.user.clone(),
    );
    host.connect();
    let mut tried = Vec::new();
    let (_, via) = wait_for(&rx, "Live", |s| match s {
        Seen::State(HostState::Connecting { via, .. }) => {
            tried.push(via.clone());
            None
        }
        Seen::State(HostState::Live { via, .. }) => Some(via.clone()),
        Seen::State(HostState::Offline { .. }) => panic!("expected the LAN host, got {s:?}"),
        _ => None,
    });
    assert_eq!(tried, ["::1", "127.0.0.1"]);
    assert_eq!(via, "127.0.0.1");
    host.disconnect();
    wait_for(&rx, "Closed", is_closed);
}

/// §4.6, D2k: a host key mismatch on the SSH host is the host-key alarm; the LAN host is not
/// tried, since the SSH host answered.
#[test]
fn a_host_key_mismatch_on_the_ssh_host_does_not_fall_back() {
    let rt = runtime();
    let server = start_server(&rt);
    let wrong_pin = format!("SHA256:{}", "A".repeat(43));
    let (host, rx, _) = new_host_at(
        "127.0.0.1",
        Some("localhost"),
        server.port,
        Some(wrong_pin),
        server.user.clone(),
    );
    host.connect();
    let mut tried = Vec::new();
    let (_, offered) = wait_for(&rx, "HostKeyMismatch", |s| match s {
        Seen::State(HostState::Connecting { via, .. }) => {
            tried.push(via.clone());
            None
        }
        Seen::State(HostState::HostKeyMismatch { offered, .. }) => Some(offered.clone()),
        Seen::State(HostState::Live { .. } | HostState::Offline { .. }) => {
            panic!("expected HostKeyMismatch, got {s:?}")
        }
        _ => None,
    });
    assert_eq!(offered, server.pin);
    assert_eq!(tried, ["127.0.0.1"]);
    host.disconnect();
    wait_for(&rx, "Closed", is_closed);
}

#[test]
fn resume_probe_waits_for_a_late_pong_then_reconnects_an_unanswered_ping_at_once() {
    let rt = runtime();
    let server = start_server(&rt);
    let script = &server.script;
    let (host, rx, _) = new_host(server.port, Some(server.pin.clone()), server.user.clone());
    host.connect();
    wait_for(&rx, "first Live", is_live);

    // Answered Ping: Alive, the session stays.
    host.resume();
    let (_, rtt_ms) = wait_for(&rx, "resume outcome", |s| match s {
        Seen::Resume(ResumeOutcome::Alive { rtt_ms }) => Some(*rtt_ms),
        Seen::Resume(other) => panic!("expected Alive, got {other:?}"),
        _ => None,
    });
    assert!(rtt_ms < 1500.0, "{rtt_ms}");
    assert_eq!(script.channels.load(Ordering::SeqCst), 1);

    // A Pong 2.5 s late: still Alive on the same connection.
    script.ping_delay_ms.store(2500, Ordering::SeqCst);
    host.resume();
    let (_, rtt_ms) = wait_for(&rx, "late resume outcome", |s| match s {
        Seen::Resume(ResumeOutcome::Alive { rtt_ms }) => Some(*rtt_ms),
        Seen::Resume(other) => panic!("expected a late Alive, got {other:?}"),
        Seen::State(HostState::Offline { .. } | HostState::Connecting { .. }) => {
            panic!("the session should stay, got {s:?}")
        }
        Seen::State(_) => None,
    });
    assert!(rtt_ms >= 2400.0, "{rtt_ms}");
    assert_eq!(script.channels.load(Ordering::SeqCst), 1);

    // Unanswered Ping: Reconnecting after the 10 s timeout, then attempt 1 at once.
    script.answer_ping.store(false, Ordering::SeqCst);
    script.ping_delay_ms.store(0, Ordering::SeqCst);
    let resumed_at = Instant::now();
    host.resume();
    let (reconnecting_at, reason) = wait_for(&rx, "resume outcome", |s| match s {
        Seen::Resume(ResumeOutcome::Reconnecting { reason }) => Some(reason.clone()),
        Seen::Resume(other) => panic!("expected Reconnecting, got {other:?}"),
        _ => None,
    });
    let waited = reconnecting_at - resumed_at;
    assert!(
        waited >= Duration::from_millis(9900),
        "gave up after only {waited:?}"
    );
    assert!(reason.contains("no Pong"), "{reason}");
    let (_, attempt) = wait_for(&rx, "reconnect attempt", |s| match s {
        Seen::State(HostState::Connecting { attempt, .. }) => Some(*attempt),
        Seen::State(HostState::Offline {
            will_retry: true, ..
        }) => None,
        Seen::State(other) => panic!("expected Offline then Connecting, got {other:?}"),
        _ => None,
    });
    // Attempt 1 is only ever made with a zero delay (`Backoff`): the reconnect was immediate.
    assert_eq!(
        attempt, 1,
        "a live session that misses its probe is reconnected at once"
    );
    wait_for(&rx, "second Live", is_live);
    assert_eq!(
        script.channels.load(Ordering::SeqCst),
        2,
        "a new mux channel"
    );

    host.disconnect();
    wait_for(&rx, "Closed", is_closed);
}

/// §6.3: a terminal state (here: an unpinned host key) waits for `connect()`.
#[test]
fn resume_after_a_terminal_state_does_not_reconnect() {
    let rt = runtime();
    let server = start_server(&rt);
    let (host, rx, _) = new_host(server.port, None, server.user.clone());
    let host_key_unknown = |s: &Seen| match s {
        Seen::State(HostState::HostKeyUnknown { offered, .. }) => Some(offered.clone()),
        Seen::State(HostState::Connecting { attempt: 1, .. }) => None,
        other => panic!("expected Connecting then HostKeyUnknown, got {other:?}"),
    };
    host.connect();
    let (_, offered) = wait_for(&rx, "HostKeyUnknown", host_key_unknown);
    assert_eq!(offered, server.pin);

    host.resume();
    host.network_changed();
    let after: Vec<Seen> = std::iter::from_fn(|| rx.recv_timeout(Duration::from_millis(800)).ok())
        .map(|(_, seen)| seen)
        .collect();
    assert!(
        after.is_empty(),
        "resume and network_changed left the terminal state alone: {after:?}"
    );

    host.connect();
    wait_for(&rx, "HostKeyUnknown after connect()", host_key_unknown);
}

/// §4.6: a connection that ends mid-authentication is a network failure, retried with backoff,
/// not a rejected key.
#[test]
fn connection_lost_during_authentication_is_retried() {
    let rt = runtime();
    let server = start_server(&rt);
    server.auth.drop_connection.store(1, Ordering::SeqCst);
    let (host, rx, _) = new_host(server.port, Some(server.pin.clone()), server.user.clone());
    host.connect();
    let (_, reason) = wait_for(&rx, "Offline", |s| match s {
        Seen::State(HostState::Offline {
            will_retry: true,
            reason,
            ..
        }) => Some(reason.clone()),
        Seen::State(HostState::Connecting { attempt: 1, .. }) => None,
        Seen::State(other) => panic!("expected Offline (will retry), got {other:?}"),
        _ => None,
    });
    assert!(reason.contains("during authentication"), "{reason}");
    wait_for(&rx, "Live after the retry", |s| match s {
        Seen::State(HostState::Connecting { attempt: 2, .. }) => None,
        Seen::State(HostState::Live { .. }) => Some(()),
        Seen::State(other) => panic!("expected Connecting then Live, got {other:?}"),
        _ => None,
    });
    host.disconnect();
    wait_for(&rx, "Closed", is_closed);
}

/// A TCP proxy in front of `127.0.0.1:target`. Reports when a client closes its side of a
/// connection.
fn eof_watching_proxy(rt: &Runtime, target: u16) -> (u16, Receiver<Instant>) {
    let listener = rt
        .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
        .unwrap();
    let port = listener.local_addr().unwrap().port();
    let (eof_tx, eof_rx) = std::sync::mpsc::channel();
    rt.spawn(async move {
        while let Ok((client, _)) = listener.accept().await {
            let Ok(server) = tokio::net::TcpStream::connect(("127.0.0.1", target)).await else {
                return;
            };
            let (mut client_read, mut client_write) = client.into_split();
            let (mut server_read, mut server_write) = server.into_split();
            tokio::spawn(async move {
                let _ = tokio::io::copy(&mut server_read, &mut client_write).await;
            });
            let eof_tx = eof_tx.clone();
            tokio::spawn(async move {
                let _ = tokio::io::copy(&mut client_read, &mut server_write).await;
                let _ = eof_tx.send(Instant::now());
            });
        }
    });
    (port, eof_rx)
}

/// A server that sends its SSH identification and then stalls the key exchange. Reports when
/// the client's key exchange has started (russh's connection task runs from then on), and when
/// the client closes the socket.
fn stalled_kex_server(rt: &Runtime) -> (u16, Receiver<()>, Receiver<Instant>) {
    let listener = rt
        .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
        .unwrap();
    let port = listener.local_addr().unwrap().port();
    let (kex_tx, kex_rx) = std::sync::mpsc::channel();
    let (eof_tx, eof_rx) = std::sync::mpsc::channel();
    rt.spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            let (kex_tx, eof_tx) = (kex_tx.clone(), eof_tx.clone());
            tokio::spawn(async move {
                if socket.write_all(b"SSH-2.0-stalled\r\n").await.is_err() {
                    return;
                }
                let mut received = Vec::new();
                let mut chunk = [0u8; 4096];
                let mut kex_started = false;
                while let Ok(n @ 1..) = socket.read(&mut chunk).await {
                    received.extend_from_slice(&chunk[..n]);
                    // Anything after the client's identification line is its key exchange.
                    let after_ident = received
                        .iter()
                        .position(|&b| b == b'\n')
                        .is_some_and(|end| end + 1 < received.len());
                    if after_ident && !std::mem::replace(&mut kex_started, true) {
                        let _ = kex_tx.send(());
                    }
                }
                let _ = eof_tx.send(Instant::now());
            });
        }
    });
    (port, kex_rx, eof_rx)
}

fn assert_closed_soon_after(eofs: &Receiver<Instant>, after: Instant) {
    let closed_at = eofs
        .recv_timeout(Duration::from_secs(3))
        .expect("the attempt's socket closed within 3 s");
    let late = closed_at.saturating_duration_since(after);
    assert!(late < Duration::from_secs(3), "closed {late:?} after");
}

/// §4.6: authentication that never completes is bounded by the connect timeout and retried,
/// and the attempt's socket is closed then.
#[test]
fn stalled_authentication_times_out_and_is_retried() {
    let rt = runtime();
    let server = start_server(&rt);
    server.auth.stall.store(true, Ordering::SeqCst);
    let (port, eofs) = eof_watching_proxy(&rt, server.port);
    let (host, rx, _) = new_host(port, Some(server.pin.clone()), server.user.clone());
    host.connect();
    let (timed_out_at, reason) = wait_for(&rx, "Offline", |s| match s {
        Seen::State(HostState::Offline {
            will_retry: true,
            reason,
            ..
        }) => Some(reason.clone()),
        Seen::State(HostState::Connecting { attempt: 1, .. }) => None,
        Seen::State(other) => panic!("expected Offline (will retry), got {other:?}"),
        _ => None,
    });
    assert!(reason.contains("timed out"), "{reason}");
    assert_closed_soon_after(&eofs, timed_out_at);
    host.disconnect();
    wait_for(&rx, "Closed", is_closed);
}

/// §4.6 "Reconnect now" during a connect attempt: the attempt runs to its end (here the connect
/// timeout of a stalled authentication), and the next attempt follows at once instead of after
/// the 250 ms backoff.
#[test]
fn a_resume_during_a_connect_attempt_lets_it_finish_then_retries_at_once() {
    let rt = runtime();
    let server = start_server(&rt);
    server.auth.stall.store(true, Ordering::SeqCst);
    let (host, rx, _) = new_host(server.port, Some(server.pin.clone()), server.user.clone());
    host.connect();
    wait_for(&rx, "attempt 1", |s| match s {
        Seen::State(HostState::Connecting { attempt: 1, .. }) => Some(()),
        _ => None,
    });
    let deadline = Instant::now() + Duration::from_secs(5);
    while server.auth.stalled.load(Ordering::SeqCst) == 0 {
        assert!(
            Instant::now() < deadline,
            "attempt 1 never reached authentication"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
    host.resume();
    wait_for(&rx, "resume outcome", |s| match s {
        Seen::Resume(ResumeOutcome::Connecting) => Some(()),
        other => panic!("expected Connecting with attempt 1 still running, got {other:?}"),
    });
    server.auth.stall.store(false, Ordering::SeqCst);
    let (failed_at, reason) = wait_for(&rx, "attempt 1's end", |s| match s {
        Seen::State(HostState::Offline {
            will_retry: true,
            reason,
            ..
        }) => Some(reason.clone()),
        other => panic!("expected attempt 1 to run to its timeout, got {other:?}"),
    });
    assert!(reason.contains("timed out"), "{reason}");
    let (retried_at, ()) = wait_for(&rx, "attempt 2", |s| match s {
        Seen::State(HostState::Connecting { attempt: 2, .. }) => Some(()),
        other => panic!("expected attempt 2, got {other:?}"),
    });
    let gap = retried_at - failed_at;
    assert!(
        gap < Duration::from_millis(200),
        "attempt 2 came {gap:?} after attempt 1: the backoff was not cut short"
    );
    wait_for(&rx, "Live", is_live);
    host.disconnect();
    wait_for(&rx, "Closed", is_closed);
}

/// The handshake times out, and the attempt's socket is closed then, not left to russh's
/// connection task.
#[test]
fn a_stalled_handshake_times_out_and_closes_the_socket() {
    let rt = runtime();
    let (port, _, eofs) = stalled_kex_server(&rt);
    let user = p256::ecdsa::SigningKey::from_slice(&[7u8; 32]).unwrap();
    let (host, rx, _) = new_host(port, None, user);
    host.connect();
    let (timed_out_at, reason) = wait_for(&rx, "Offline", |s| match s {
        Seen::State(HostState::Offline {
            will_retry: true,
            reason,
            ..
        }) => Some(reason.clone()),
        Seen::State(HostState::Connecting { attempt: 1, .. }) => None,
        Seen::State(other) => panic!("expected Offline (will retry), got {other:?}"),
        _ => None,
    });
    assert!(reason.contains("handshake timed out"), "{reason}");
    assert_closed_soon_after(&eofs, timed_out_at);
    host.disconnect();
    wait_for(&rx, "Closed", is_closed);
}

/// Once the app drops its `MuxHost`, the core lets go of the observer, even with a connect
/// attempt under way: nothing the attempt leaves behind (russh's connection task holds the
/// host's SSH event callback) keeps the observer, and whatever it owns, alive.
#[test]
fn a_dropped_host_releases_its_observer() {
    let rt = runtime();
    let (port, kex_started, eofs) = stalled_kex_server(&rt);
    let user = p256::ecdsa::SigningKey::from_slice(&[7u8; 32]).unwrap();
    let (host, rx, observer) = new_host(port, None, user);
    host.connect();
    kex_started
        .recv_timeout(Duration::from_secs(10))
        .expect("the key exchange started");
    let dropped_at = Instant::now();
    drop(host);
    wait_for(&rx, "Closed", is_closed);
    let deadline = Instant::now() + Duration::from_secs(5);
    while observer.strong_count() > 0 {
        assert!(
            Instant::now() < deadline,
            "the observer is still held 5 s after the drop"
        );
        std::thread::sleep(Duration::from_millis(20));
    }
    assert_closed_soon_after(&eofs, dropped_at);
}
