//! §10.5 image paste upload through the real `MuxHost` against an in-process SSH server: the
//! upload runs as one exec channel on the host's existing SSH connection (§6.2), with the fixed,
//! quoted command and the bytes as its stdin; the mux channel sees nothing of it (§4.3). Invalid
//! inputs and a host with no live session fail without opening a channel.

mod common;

use common::{next_request, spawn_sshd, test_keys, wait_for, SoftSigner, TestKeys};
use iwez_core::*;
use iwez_mux::codec::{GetCodecVersionResponse, ListPanesResponse, Pdu, Pong};
use parking_lot::Mutex;
use russh::keys::ssh_key::PublicKey;
use russh::server::{self, Auth, ChannelOpenHandle, Msg, Session};
use russh::{Channel, ChannelId, ChannelMsg};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, Sender};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::watch;

/// How the scripted host answers an upload's exec channel: once its stdin has ended, or, with
/// `skip_stdin`, at once after the exec request, without reading stdin (a command that failed
/// before `cat`).
#[derive(Clone, Default)]
struct ExecReply {
    status: u32,
    stdout: String,
    stderr: String,
    skip_stdin: bool,
}

/// What the in-process server saw, and how it answers.
struct Script {
    connections: AtomicUsize,
    mux_channels: AtomicUsize,
    /// PDU names received on every mux channel.
    mux_pdus: Mutex<Vec<&'static str>>,
    /// Session (exec) channels opened.
    sessions: AtomicUsize,
    /// Each exec channel's command and the stdin it received before EOF.
    execs: Mutex<Vec<(String, Vec<u8>)>>,
    /// Stdin bytes received so far by every exec channel.
    stdin_bytes: AtomicUsize,
    reply: Mutex<ExecReply>,
}

impl Script {
    fn new() -> Self {
        Script {
            connections: AtomicUsize::new(0),
            mux_channels: AtomicUsize::new(0),
            mux_pdus: Mutex::default(),
            sessions: AtomicUsize::new(0),
            execs: Mutex::default(),
            stdin_bytes: AtomicUsize::new(0),
            reply: Mutex::default(),
        }
    }

    fn reply_ok(&self, stdout: &str) {
        *self.reply.lock() = ExecReply {
            stdout: stdout.into(),
            ..Default::default()
        };
    }
}

/// An empty mux: answers the handshake, `ListPanes` and `Ping`; records every PDU's name.
async fn scripted_mux(channel: Channel<Msg>, script: Arc<Script>) {
    let mut stream = channel.into_stream();
    let mut buf = Vec::new();
    loop {
        let Some(req) = next_request(&mut buf) else {
            let mut chunk = [0u8; 4096];
            match stream.read(&mut chunk).await {
                Ok(0) | Err(_) => return,
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
            }
            continue;
        };
        script.mux_pdus.lock().push(req.pdu.pdu_name());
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
            Pdu::Ping(_) => Pdu::Pong(Pong {}),
            _ => continue,
        };
        let mut out = vec![];
        reply.encode(&mut out, req.serial).unwrap();
        if stream.write_all(&out).await.is_err() {
            return;
        }
    }
}

/// One exec channel: records the command and stdin up to EOF (or none, with `skip_stdin`), then
/// answers with the script's reply (stdout, stderr, exit status, EOF, close) and drops the
/// channel, the way sshd reports a finished command.
async fn scripted_exec(mut channel: Channel<Msg>, script: Arc<Script>) {
    let mut command = None;
    let mut stdin = Vec::new();
    while let Some(msg) = channel.wait().await {
        match msg {
            ChannelMsg::Exec { command: c, .. } => {
                command = Some(String::from_utf8(c).unwrap());
                if script.reply.lock().skip_stdin {
                    break;
                }
            }
            ChannelMsg::Data { data } => {
                script.stdin_bytes.fetch_add(data.len(), Ordering::SeqCst);
                stdin.extend_from_slice(&data);
            }
            ChannelMsg::Eof => break,
            _ => {}
        }
    }
    let command = command.expect("an exec request before EOF");
    script.execs.lock().push((command, stdin));
    let ExecReply {
        status,
        stdout,
        stderr,
        ..
    } = script.reply.lock().clone();
    if !stdout.is_empty() {
        channel.data_bytes(stdout.into_bytes()).await.unwrap();
    }
    if !stderr.is_empty() {
        channel
            .extended_data_bytes(1, stderr.into_bytes())
            .await
            .unwrap();
    }
    channel.exit_status(status).await.unwrap();
    channel.eof().await.unwrap();
    channel.close().await.unwrap();
}

struct SshServer {
    user_key: PublicKey,
    script: Arc<Script>,
}

impl server::Handler for SshServer {
    type Error = russh::Error;

    async fn auth_publickey(&mut self, _user: &str, key: &PublicKey) -> Result<Auth, Self::Error> {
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
        self.script.mux_channels.fetch_add(1, Ordering::SeqCst);
        tokio::spawn(scripted_mux(channel, Arc::clone(&self.script)));
        Ok(())
    }

    async fn channel_open_session(
        &mut self,
        channel: Channel<Msg>,
        reply: ChannelOpenHandle,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        reply.accept().await;
        self.script.sessions.fetch_add(1, Ordering::SeqCst);
        tokio::spawn(scripted_exec(channel, Arc::clone(&self.script)));
        Ok(())
    }

    async fn exec_request(
        &mut self,
        channel: ChannelId,
        _data: &[u8],
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        session.channel_success(channel)
    }
}

#[derive(Debug)]
enum Seen {
    State(HostState),
    Ssh(String),
}

struct Recorder(Sender<Seen>);

impl HostObserver for Recorder {
    fn on_state(&self, state: HostState) {
        let _ = self.0.send(Seen::State(state));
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
    fn on_resume(&self, _: ResumeOutcome) {}
    fn on_ssh_event(&self, message: String) {
        let _ = self.0.send(Seen::Ssh(message));
    }
    fn on_action_result(&self, _: ActionResult) {}
}

struct Harness {
    // Keeps the server running.
    _rt: tokio::runtime::Runtime,
    script: Arc<Script>,
    host: Arc<MuxHost>,
    seen: Receiver<Seen>,
}

impl Harness {
    /// An in-process SSH server and a `MuxHost` for it; with `connect`, the host is Live.
    fn start(connect: bool) -> Self {
        Self::start_with(connect, None)
    }

    /// [`Harness::start`], with the host's connection going through [`gated_relay`] when
    /// `uplink` is given.
    fn start_with(connect: bool, uplink: Option<Arc<Uplink>>) -> Self {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .build()
            .unwrap();
        let TestKeys {
            host_key,
            pin,
            user,
            user_key,
        } = test_keys();
        let script = Arc::new(Script::new());
        let accept_script = Arc::clone(&script);
        let server_port = spawn_sshd(&rt, host_key, move || {
            accept_script.connections.fetch_add(1, Ordering::SeqCst);
            SshServer {
                user_key: user_key.clone(),
                script: Arc::clone(&accept_script),
            }
        });
        let port = match uplink {
            Some(uplink) => {
                let relay = rt
                    .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
                    .unwrap();
                let port = relay.local_addr().unwrap().port();
                rt.spawn(gated_relay(relay, server_port, uplink));
                port
            }
            None => server_port,
        };

        let (tx, seen) = std::sync::mpsc::channel();
        let host = MuxHost::new(
            HostConfig {
                host_id: "scripted".into(),
                ssh_host: "127.0.0.1".into(),
                lan_host: None,
                port,
                user: "tester".into(),
                pinned_host_key: Some(pin),
                socket_path: "/scripted/sock".into(),
                exec_wezterm_path: None,
                pdu_trace_path: None,
                client_name: "iWez (test)".into(),
            },
            Arc::new(SoftSigner(user)),
            Arc::new(Recorder(tx)),
        );
        if connect {
            host.connect();
            wait_for(&seen, "Live", |s| {
                matches!(s, Seen::State(HostState::Live { .. })).then_some(())
            });
        }
        Harness {
            _rt: rt,
            script,
            host,
            seen,
        }
    }

    fn upload(&self, directory: &str, file_name: &str, data: Vec<u8>) -> UploadResult {
        let (tx, rx) = std::sync::mpsc::channel();
        self.host.upload_file(
            directory.into(),
            file_name.into(),
            data,
            Arc::new(ResultTo(tx)),
        );
        rx.recv_timeout(Duration::from_secs(10))
            .expect("an upload result within 10 s")
    }

    /// The next `upload …` line on `on_ssh_event`.
    fn upload_log_line(&self) -> String {
        wait_for(&self.seen, "upload log line", |s| match s {
            Seen::Ssh(line) if line.starts_with("upload ") => Some(line.clone()),
            _ => None,
        })
    }

    fn stop(self) {
        self.host.disconnect();
        wait_for(&self.seen, "Closed", |s| {
            matches!(s, Seen::State(HostState::Closed)).then_some(())
        });
    }
}

/// The client-to-server direction of [`gated_relay`]: open or stalled, and how many more bytes
/// may pass before it stalls by itself.
struct Uplink {
    open: watch::Sender<bool>,
    /// `usize::MAX`: no limit.
    budget: AtomicUsize,
}

impl Uplink {
    fn new() -> Arc<Uplink> {
        Arc::new(Uplink {
            open: watch::channel(true).0,
            budget: AtomicUsize::new(usize::MAX),
        })
    }

    /// Lets `bytes` more through, then stalls.
    fn stall_after(&self, bytes: usize) {
        self.budget.store(bytes, Ordering::SeqCst);
    }

    fn is_open(&self) -> bool {
        *self.open.borrow()
    }

    /// Moves again, with no limit.
    fn resume(&self) {
        self.budget.store(usize::MAX, Ordering::SeqCst);
        self.open.send_replace(true);
    }

    /// How many of `wanted` bytes may pass now; stalls once the budget is spent.
    fn take(&self, wanted: usize) -> usize {
        let mut allowed = 0;
        let _ = self
            .budget
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |budget| {
                allowed = wanted.min(budget);
                (budget != usize::MAX).then(|| budget - allowed)
            });
        if allowed < wanted || self.budget.load(Ordering::SeqCst) == 0 {
            self.open.send_replace(false);
        }
        allowed
    }
}

/// A TCP relay to the server on `server_port` whose client-to-server direction follows
/// `uplink`. While it is stalled the relay reads nothing more from the client, so the client's
/// bytes wait in the socket buffers, as on a stalled uplink.
async fn gated_relay(listener: tokio::net::TcpListener, server_port: u16, uplink: Arc<Uplink>) {
    while let Ok((client, _)) = listener.accept().await {
        let uplink = Arc::clone(&uplink);
        tokio::spawn(async move {
            let Ok(server) = tokio::net::TcpStream::connect(("127.0.0.1", server_port)).await
            else {
                return;
            };
            let (mut client_read, mut client_write) = client.into_split();
            let (mut server_read, mut server_write) = server.into_split();
            let mut open = uplink.open.subscribe();
            let to_server = async {
                let mut buf = vec![0u8; 16 * 1024];
                // Bytes read from the client that the stall holds back.
                let mut held = Vec::new();
                loop {
                    if open.wait_for(|open| *open).await.is_err() {
                        return;
                    }
                    if held.is_empty() {
                        // A read waiting when the uplink stalls is dropped (cancel-safe).
                        tokio::select! {
                            read = client_read.read(&mut buf) => match read {
                                Ok(0) | Err(_) => return,
                                Ok(n) => held.extend_from_slice(&buf[..n]),
                            },
                            _ = open.wait_for(|open| !*open) => continue,
                        }
                    }
                    let allowed = uplink.take(held.len());
                    if server_write.write_all(&held[..allowed]).await.is_err() {
                        return;
                    }
                    held.drain(..allowed);
                }
            };
            let to_client = tokio::io::copy(&mut server_read, &mut client_write);
            tokio::select! {
                _ = to_server => {}
                _ = to_client => {}
            }
        });
    }
}

struct ResultTo(Sender<UploadResult>);

impl UploadObserver for ResultTo {
    fn on_upload_result(&self, result: UploadResult) {
        let _ = self.0.send(result);
    }
}

#[test]
fn upload_runs_the_fixed_quoted_command_on_the_existing_connection() {
    let h = Harness::start(true);
    // The login shell runs only `exec /bin/sh -c <script>`; the script is one single-quoted word
    // in which each `'` is `'\''` and each `\` is `'\\'`.
    let cases = [
        (
            "/srv/uploads",
            "shot.png",
            concat!(
                r#"exec /bin/sh -c 'umask 077 && mkdir -p -- '\''/srv/uploads'\'' "#,
                r#"&& cd -- '\''/srv/uploads'\'' && trap "rm -f -- '\''shot.png.part'\''" EXIT "#,
                r#"&& cat > '\''shot.png.part'\'' "#,
                r#"&& n=$(wc -c < '\''shot.png.part'\'') && if [ $n -ne 8 ]; then "#,
                r#"echo "short upload: $n of 8 bytes" >&2; "#,
                r#"exit 1; fi && mv -f -- '\''shot.png.part'\'' '\''shot.png'\'' "#,
                r#"&& trap - EXIT && printf '\''%s/%s'\\'n'\'' "$(pwd -P)" '\''shot.png'\'''"#,
            ),
        ),
        (
            "~/Pictures/iWez",
            "a.png",
            concat!(
                r#"exec /bin/sh -c 'umask 077 && mkdir -p -- "$HOME"'\''/Pictures/iWez'\'' "#,
                r#"&& cd -- "$HOME"'\''/Pictures/iWez'\'' && trap "rm -f -- '\''a.png.part'\''" EXIT "#,
                r#"&& cat > '\''a.png.part'\'' "#,
                r#"&& n=$(wc -c < '\''a.png.part'\'') && if [ $n -ne 8 ]; then "#,
                r#"echo "short upload: $n of 8 bytes" >&2; "#,
                r#"exit 1; fi && mv -f -- '\''a.png.part'\'' '\''a.png'\'' "#,
                r#"&& trap - EXIT && printf '\''%s/%s'\\'n'\'' "$(pwd -P)" '\''a.png'\'''"#,
            ),
        ),
        (
            "/tmp/it's a dir",
            "b.jpg",
            concat!(
                r#"exec /bin/sh -c 'umask 077 && mkdir -p -- "#,
                r#"'\''/tmp/it'\'''\\''\'''\''s a dir'\'' "#,
                r#"&& cd -- '\''/tmp/it'\'''\\''\'''\''s a dir'\'' "#,
                r#"&& trap "rm -f -- '\''b.jpg.part'\''" EXIT && cat > '\''b.jpg.part'\'' "#,
                r#"&& n=$(wc -c < '\''b.jpg.part'\'') && if [ $n -ne 8 ]; then "#,
                r#"echo "short upload: $n of 8 bytes" >&2; "#,
                r#"exit 1; fi && mv -f -- '\''b.jpg.part'\'' '\''b.jpg'\'' "#,
                r#"&& trap - EXIT && printf '\''%s/%s'\\'n'\'' "$(pwd -P)" '\''b.jpg'\'''"#,
            ),
        ),
    ];
    for (i, (directory, name, command)) in cases.into_iter().enumerate() {
        let remote_path = format!("/resolved/{i}/{name}");
        h.script.reply_ok(&format!("{remote_path}\n"));
        let result = h.upload(directory, name, b"\x89PNG\r\n\x1a\n".to_vec());
        assert_eq!(
            result,
            UploadResult {
                ok: true,
                path: remote_path,
                message: String::new()
            }
        );
        assert_eq!(h.script.execs.lock()[i].0, command);
        let line = h.upload_log_line();
        assert!(
            line.starts_with(&format!("upload bytes=8 dir={directory:?} ok=true elapsed_ms=")),
            "{line}"
        );
    }
    // One SSH connection, one mux channel that saw only the handshake and resyncs; each upload
    // was its own exec channel.
    assert_eq!(h.script.connections.load(Ordering::SeqCst), 1);
    assert_eq!(h.script.mux_channels.load(Ordering::SeqCst), 1);
    assert_eq!(h.script.sessions.load(Ordering::SeqCst), 3);
    let pdus = h.script.mux_pdus.lock().clone();
    assert!(
        pdus.iter()
            .all(|p| matches!(*p, "GetCodecVersion" | "ListPanes" | "Ping")),
        "{pdus:?}"
    );
    h.stop();
}

#[test]
fn binary_stdin_arrives_intact() {
    let h = Harness::start(true);
    // 5 MiB covering every byte value: more than twice the server's 2 MiB channel window, so the
    // sender has to wait for window adjustments and resume after each.
    let mut x = 0x2545_f491_u32;
    let data: Vec<u8> = (0..5 * 1024 * 1024)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            (x >> 24) as u8
        })
        .collect();
    h.script.reply_ok("/home/tester/up/big.bin\n");
    let result = h.upload("/home/tester/up", "big.bin", data.clone());
    assert!(result.ok, "{result:?}");
    let execs = h.script.execs.lock();
    assert_eq!(execs.len(), 1);
    assert!(execs[0].1 == data, "stdin differs ({} bytes)", execs[0].1.len());
    drop(execs);
    h.stop();
}

/// The mux session sends a Ping 15 s after its handshake and ends if no Pong comes within 10 s;
/// a mux write that makes no progress for 10 s ends it too. Here the uplink stalls after the
/// upload's first 256 KiB until 27 s after the handshake, with most of the upload still to send:
/// its queued bytes hold the Ping and the mux channel's writes back past both limits. The
/// session must stay up and the upload finish once the uplink moves again.
#[test]
fn an_upload_behind_a_stalled_uplink_keeps_the_mux_session() {
    let uplink = Uplink::new();
    let h = Harness::start_with(true, Some(Arc::clone(&uplink)));
    // The handshake, which starts the Ping clock, came before this.
    let live_at = Instant::now();
    h.script.reply_ok("/home/tester/up/slow.bin\n");
    let data: Vec<u8> = (0..4 * 1024 * 1024).map(|i| (i % 251) as u8).collect();
    uplink.stall_after(256 * 1024);
    let (tx, rx) = std::sync::mpsc::channel();
    h.host.upload_file(
        "/home/tester/up".into(),
        "slow.bin".into(),
        data.clone(),
        Arc::new(ResultTo(tx)),
    );
    std::thread::sleep((live_at + Duration::from_secs(27)).saturating_duration_since(Instant::now()));
    let arrived_during_the_stall = h.script.stdin_bytes.load(Ordering::SeqCst);
    assert!(
        !uplink.is_open() && arrived_during_the_stall < data.len() / 2,
        "the uplink never stalled mid-upload ({arrived_during_the_stall} bytes arrived)"
    );
    uplink.resume();
    let result = rx
        .recv_timeout(Duration::from_secs(20))
        .expect("an upload result within 20 s of the uplink moving");
    let seen: Vec<String> = h.seen.try_iter().map(|seen| format!("{seen:?}")).collect();
    assert!(result.ok, "{result:?}; host events: {seen:#?}");
    let execs = h.script.execs.lock();
    assert!(execs.len() == 1 && execs[0].1 == data, "stdin differs");
    drop(execs);
    assert!(
        !seen.iter().any(|seen| seen.starts_with("State")),
        "the host left Live: {seen:#?}"
    );
    assert_eq!(h.script.connections.load(Ordering::SeqCst), 1);
    assert_eq!(h.script.mux_channels.load(Ordering::SeqCst), 1);
    h.stop();
}

#[test]
fn a_command_that_exits_without_reading_stdin_fails_at_once() {
    let h = Harness::start(true);
    *h.script.reply.lock() = ExecReply {
        status: 1,
        stderr: "cd: /nope: Permission denied\n".into(),
        skip_stdin: true,
        ..Default::default()
    };
    // Twice the server's 2 MiB channel window: the sender would wait for window forever.
    let started = Instant::now();
    let result = h.upload("/nope", "a.png", vec![0x55; 4 * 1024 * 1024]);
    assert_eq!(
        result.message, "exit status 1: cd: /nope: Permission denied",
        "{result:?}"
    );
    assert!(!result.ok);
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "took {:?}",
        started.elapsed()
    );
    h.stop();
}

#[test]
fn invalid_uploads_open_no_channel() {
    let h = Harness::start(true);
    let png = || vec![0u8; 16];
    let cases: [(&str, &str, Vec<u8>); 10] = [
        ("", "a.png", png()),
        ("uploads", "a.png", png()),
        ("~other/uploads", "a.png", png()),
        ("/tmp/a\nb", "a.png", png()),
        ("/tmp/a\0b", "a.png", png()),
        ("/tmp", ".hidden", png()),
        ("/tmp", "../a.png", png()),
        ("/tmp", "a b.png", png()),
        ("/tmp", "a.png", Vec::new()),
        ("/tmp", "a.png", vec![0u8; 25 * 1024 * 1024 + 1]),
    ];
    for (directory, name, data) in cases {
        let result = h.upload(directory, name, data);
        assert!(!result.ok && result.path.is_empty(), "{result:?}");
        assert!(!result.message.is_empty());
    }
    assert_eq!(h.script.sessions.load(Ordering::SeqCst), 0);
    h.stop();
}

#[test]
fn not_connected_fails_without_connecting() {
    let h = Harness::start(false);
    let result = h.upload("/tmp", "a.png", vec![1]);
    assert_eq!(
        result,
        UploadResult {
            ok: false,
            path: String::new(),
            message: "not connected".into()
        }
    );
    std::thread::sleep(Duration::from_millis(200));
    assert_eq!(h.script.connections.load(Ordering::SeqCst), 0);
    h.stop();
}
