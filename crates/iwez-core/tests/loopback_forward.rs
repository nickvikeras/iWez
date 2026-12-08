//! §4.9 browser-login loopback forward through the real `MuxHost` against an in-process SSH
//! server: a connection to one of the device's loopback ports reaches `localhost` on the same port
//! on the host through a `direct-tcpip` channel on the host's existing SSH connection, for every
//! listed port, and only while the forward runs.

mod common;

use common::{next_request, spawn_sshd, test_keys, wait_for, SoftSigner, TestKeys};
use iwez_core::*;
use iwez_mux::codec::{GetCodecVersionResponse, ListPanesResponse, Pdu, Pong};
use parking_lot::Mutex;
use russh::keys::ssh_key::PublicKey;
use russh::server::{self, Auth, ChannelOpenHandle, Msg, Session};
use russh::Channel;
use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, Sender};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// What the in-process server saw, and where its `direct-tcpip` channels lead.
#[derive(Default)]
struct Script {
    connections: AtomicUsize,
    /// Each `direct-tcpip` open: host, port and originator address.
    tcpip_opens: Mutex<Vec<(String, u32, String)>>,
    /// What stands for each port on the host: the port on this machine its channels lead to. A
    /// port not in it is refused, as sshd refuses a channel when nothing listens there.
    callback_ports: Mutex<HashMap<u32, u16>>,
}

/// An empty mux: answers the handshake, `ListPanes` and `Ping`.
async fn scripted_mux(channel: Channel<Msg>) {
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
        tokio::spawn(scripted_mux(channel));
        Ok(())
    }

    async fn channel_open_direct_tcpip(
        &mut self,
        channel: Channel<Msg>,
        host_to_connect: &str,
        port_to_connect: u32,
        originator_address: &str,
        _originator_port: u32,
        reply: ChannelOpenHandle,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        self.script.tcpip_opens.lock().push((
            host_to_connect.to_owned(),
            port_to_connect,
            originator_address.to_owned(),
        ));
        let Some(port) = self.script.callback_ports.lock().get(&port_to_connect).copied() else {
            drop(reply);
            return Ok(());
        };
        reply.accept().await;
        tokio::spawn(async move {
            let Ok(mut target) = tokio::net::TcpStream::connect(("127.0.0.1", port)).await else {
                return;
            };
            let mut stream = channel.into_stream();
            let _ = tokio::io::copy_bidirectional(&mut stream, &mut target).await;
        });
        Ok(())
    }
}

#[derive(Debug)]
enum Seen {
    State(HostState),
    Ssh(String),
    Forward(LoopbackForwardEvent),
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

impl LoopbackForwardObserver for Recorder {
    fn on_forward_event(&self, event: LoopbackForwardEvent) {
        let _ = self.0.send(Seen::Forward(event));
    }
}

fn forward_event(rx: &Receiver<Seen>) -> LoopbackForwardEvent {
    wait_for(rx, "forward event", |s| match s {
        Seen::Forward(event) => Some(event.clone()),
        _ => None,
    })
}

/// A loopback port that was free a moment ago.
fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

/// Makes `host_port` on the in-process host lead to `callback_port` on this machine.
fn route(h: &Harness, host_port: u16, callback_port: u16) {
    h.script
        .callback_ports
        .lock()
        .insert(u32::from(host_port), callback_port);
}

/// Both loopback addresses of `port`, as `Listening` lists them.
fn both_loopbacks(port: u16) -> Vec<String> {
    vec![format!("127.0.0.1:{port}"), format!("[::1]:{port}")]
}

struct Harness {
    rt: tokio::runtime::Runtime,
    script: Arc<Script>,
    host: Arc<MuxHost>,
    seen: Receiver<Seen>,
    tx: Sender<Seen>,
}

impl Harness {
    /// An in-process SSH server and a live `MuxHost` for it.
    fn start() -> Self {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();
        let TestKeys {
            host_key,
            pin,
            user,
            user_key,
        } = test_keys();
        let script = Arc::new(Script::default());
        let accept_script = Arc::clone(&script);
        let port = spawn_sshd(&rt, host_key, move || {
            accept_script.connections.fetch_add(1, Ordering::SeqCst);
            SshServer {
                user_key: user_key.clone(),
                script: Arc::clone(&accept_script),
            }
        });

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
            Arc::new(Recorder(tx.clone())),
        );
        host.connect();
        wait_for(&seen, "Live", |s| {
            matches!(s, Seen::State(HostState::Live { .. })).then_some(())
        });
        Harness {
            rt,
            script,
            host,
            seen,
            tx,
        }
    }

    fn forward(&self, ports: &[u16]) -> Arc<LoopbackForward> {
        self.host
            .forward_loopback(ports.to_vec(), Arc::new(Recorder(self.tx.clone())))
    }

    /// A one-request HTTP server standing for the program on the host: records the request
    /// head, answers `200` and closes. Returns its port and the recorded heads.
    fn callback_server(&self) -> (u16, Arc<Mutex<Vec<String>>>) {
        let listener = self
            .rt
            .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let heads = Arc::new(Mutex::new(Vec::new()));
        let recorded = Arc::clone(&heads);
        self.rt.spawn(async move {
            while let Ok((mut socket, _)) = listener.accept().await {
                let mut head = Vec::new();
                let mut byte = [0u8; 1];
                while !head.ends_with(b"\r\n\r\n") {
                    match socket.read(&mut byte).await {
                        Ok(1) => head.push(byte[0]),
                        _ => break,
                    }
                }
                recorded
                    .lock()
                    .push(String::from_utf8_lossy(&head).into_owned());
                let _ = socket
                    .write_all(b"HTTP/1.0 200 OK\r\nContent-Length: 9\r\n\r\nlogged in")
                    .await;
            }
        });
        (port, heads)
    }

    /// The device's browser: one request to `127.0.0.1:port`; returns the whole response.
    fn browser_request(&self, port: u16, path: &str) -> std::io::Result<String> {
        self.browser_request_at("127.0.0.1", port, path)
    }

    /// One request to `ip:port` (an IPv4 or IPv6 literal).
    fn browser_request_at(&self, ip: &str, port: u16, path: &str) -> std::io::Result<String> {
        let ip: std::net::IpAddr = ip.parse().map_err(std::io::Error::other)?;
        self.rt.block_on(async {
            let mut socket = tokio::net::TcpStream::connect((ip, port)).await?;
            socket
                .write_all(
                    format!("GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n").as_bytes(),
                )
                .await?;
            let mut response = Vec::new();
            tokio::time::timeout(Duration::from_secs(10), socket.read_to_end(&mut response))
                .await
                .map_err(|_| std::io::Error::other("no response end within 10 s"))??;
            Ok(String::from_utf8_lossy(&response).into_owned())
        })
    }
}

/// Nothing listens on `port` on either loopback address.
fn refuses_connections(port: u16) -> bool {
    std::net::TcpStream::connect(("127.0.0.1", port)).is_err()
        && std::net::TcpStream::connect(("::1", port)).is_err()
}

#[test]
fn a_loopback_connection_reaches_the_callback_port_on_the_host_until_stopped() {
    let h = Harness::start();
    let (callback_port, heads) = h.callback_server();
    let port = free_port();
    route(&h, port, callback_port);
    let forward = h.forward(&[port]);
    assert_eq!(
        forward_event(&h.seen),
        LoopbackForwardEvent::Listening {
            addresses: both_loopbacks(port)
        }
    );

    let response = h
        .browser_request(port, "/callback?code=abc&state=s")
        .unwrap();
    assert!(response.ends_with("logged in"), "{response:?}");
    assert_eq!(heads.lock().len(), 1);
    assert!(
        heads.lock()[0].starts_with("GET /callback?code=abc&state=s HTTP/1.1\r\n"),
        "{:?}",
        heads.lock()
    );
    // `localhost` on the same port, on the existing connection.
    assert_eq!(
        *h.script.tcpip_opens.lock(),
        [(
            "localhost".to_owned(),
            u32::from(port),
            "127.0.0.1".to_owned()
        )]
    );
    assert_eq!(h.script.connections.load(Ordering::SeqCst), 1);
    // `Served` and the connection's log line come on different paths, in either order.
    let (mut served, mut line) = (false, None);
    while !served || line.is_none() {
        wait_for(&h.seen, "Served and the connection log line", |s| {
            match s {
                Seen::Forward(LoopbackForwardEvent::Served) => served = true,
                Seen::Forward(other) => panic!("unexpected forward event {other:?}"),
                Seen::Ssh(l) if l.starts_with("forward connection ") => line = Some(l.clone()),
                _ => return None,
            }
            Some(())
        });
    }
    let line = line.unwrap();
    assert!(line.contains(" ok=true"), "{line}");
    assert!(
        !line.contains("code=abc"),
        "the log names no forwarded bytes: {line}"
    );

    forward.stop();
    assert_eq!(
        forward_event(&h.seen),
        LoopbackForwardEvent::Ended {
            reason: "stopped".into()
        }
    );
    assert!(refuses_connections(port), "still listening after stop");
}

#[test]
fn no_port_or_port_0_is_forwarded() {
    let h = Harness::start();
    let port = free_port();
    for ports in [vec![], vec![0], vec![port, 0]] {
        let _forward = h.forward(&ports);
        assert!(
            matches!(forward_event(&h.seen), LoopbackForwardEvent::Failed { .. }),
            "{ports:?} was forwarded"
        );
        assert!(refuses_connections(port), "{ports:?}: something listens");
    }
    assert!(h.script.tcpip_opens.lock().is_empty());
}

#[test]
fn two_ports_are_forwarded_at_once_each_to_its_own_port_on_the_host() {
    // Pulumi's `cli-login` lists two ports; a browser may resolve `localhost` to either address.
    let h = Harness::start();
    let (first_callback, first_heads) = h.callback_server();
    let (second_callback, second_heads) = h.callback_server();
    let (first, second) = (free_port(), free_port());
    route(&h, first, first_callback);
    route(&h, second, second_callback);
    let _forward = h.forward(&[first, second]);
    assert_eq!(
        forward_event(&h.seen),
        LoopbackForwardEvent::Listening {
            addresses: [both_loopbacks(first), both_loopbacks(second)].concat()
        }
    );
    for (ip, port, path) in [
        ("127.0.0.1", first, "/first-v4"),
        ("::1", second, "/second-v6"),
        ("::1", first, "/first-v6"),
        ("127.0.0.1", second, "/second-v4"),
    ] {
        let response = h.browser_request_at(ip, port, path).unwrap();
        assert!(response.ends_with("logged in"), "{ip} {port}: {response:?}");
    }
    let paths = |heads: &Mutex<Vec<String>>| -> Vec<String> {
        heads
            .lock()
            .iter()
            .map(|head| head.split(' ').nth(1).unwrap_or_default().to_owned())
            .collect()
    };
    assert_eq!(paths(&first_heads), ["/first-v4", "/first-v6"]);
    assert_eq!(paths(&second_heads), ["/second-v6", "/second-v4"]);
    let targets: Vec<(String, u32)> = h
        .script
        .tcpip_opens
        .lock()
        .iter()
        .map(|(host, port, _)| (host.clone(), *port))
        .collect();
    let localhost = |port: u16| ("localhost".to_owned(), u32::from(port));
    assert_eq!(
        targets,
        [localhost(first), localhost(second), localhost(first), localhost(second)]
    );
    assert_eq!(h.script.connections.load(Ordering::SeqCst), 1);
}

#[test]
fn a_port_taken_on_the_device_is_skipped_and_the_others_listen() {
    // Another program on the device holds the first port on one address: that port is skipped
    // whole, so the browser never reaches that program through the forward's other address.
    let h = Harness::start();
    let (callback_port, heads) = h.callback_server();
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let taken_port = taken.local_addr().unwrap().port();
    let free = free_port();
    route(&h, taken_port, callback_port);
    route(&h, free, callback_port);
    let _forward = h.forward(&[taken_port, free]);
    assert_eq!(
        forward_event(&h.seen),
        LoopbackForwardEvent::Listening {
            addresses: both_loopbacks(free)
        }
    );
    assert!(
        std::net::TcpStream::connect(("::1", taken_port)).is_err(),
        "the taken port listens on ::1"
    );
    let response = h.browser_request(free, "/callback").unwrap();
    assert!(response.ends_with("logged in"), "{response:?}");
    assert_eq!(heads.lock().len(), 1);
    drop(taken);
}

#[test]
fn dropping_the_host_ends_its_forward() {
    // The host record was removed (or replaced) while its login was up: the forward stops
    // listening then, not at the next connection, and the app closes the sheet on `Ended`.
    let Harness {
        rt: _rt,
        script: _script,
        host,
        seen,
        tx,
    } = Harness::start();
    let port = free_port();
    let _forward = host.forward_loopback(vec![port], Arc::new(Recorder(tx)));
    assert!(matches!(
        forward_event(&seen),
        LoopbackForwardEvent::Listening { .. }
    ));
    drop(host);
    assert_eq!(
        forward_event(&seen),
        LoopbackForwardEvent::Ended {
            reason: "host removed".into()
        }
    );
    assert!(
        refuses_connections(port),
        "still listening after the host went"
    );
}

#[test]
fn a_refused_channel_closes_the_connection_and_serves_nothing() {
    // Nothing listens on the host's port: sshd refuses the channel, the browser's connection
    // closes, and the login stays open.
    let h = Harness::start();
    let port = free_port();
    let forward = h.forward(&[port]);
    assert!(matches!(
        forward_event(&h.seen),
        LoopbackForwardEvent::Listening { .. }
    ));
    let response = h.browser_request(port, "/callback").unwrap_or_default();
    assert_eq!(response, "");
    let line = wait_for(&h.seen, "connection log line", |s| match s {
        Seen::Ssh(line) if line.starts_with("forward connection ") => Some(line.clone()),
        _ => None,
    });
    assert!(line.contains("ok=false reason=direct-tcpip"), "{line}");
    std::thread::sleep(Duration::from_millis(2500));
    forward.stop();
    assert_eq!(
        forward_event(&h.seen),
        LoopbackForwardEvent::Ended {
            reason: "stopped".into()
        },
        "no Served before the stop"
    );
}

#[test]
fn a_new_forward_on_the_same_port_listens_once_the_old_one_stops() {
    // The same program asks again (the user re-ran it) while the previous login's forward still
    // holds the port: the new forward listens as soon as the old one lets go of it.
    let h = Harness::start();
    let (callback_port, heads) = h.callback_server();
    let port = free_port();
    route(&h, port, callback_port);
    let first = h.forward(&[port]);
    assert!(matches!(
        forward_event(&h.seen),
        LoopbackForwardEvent::Listening { .. }
    ));
    let _second = h.forward(&[port]);
    std::thread::sleep(Duration::from_millis(300));
    first.stop();
    let mut events = vec![forward_event(&h.seen), forward_event(&h.seen)];
    events.sort_by_key(|e| matches!(e, LoopbackForwardEvent::Listening { .. }));
    assert_eq!(
        events,
        [
            LoopbackForwardEvent::Ended {
                reason: "stopped".into()
            },
            LoopbackForwardEvent::Listening {
                addresses: both_loopbacks(port)
            },
        ]
    );
    assert!(h
        .browser_request(port, "/again")
        .unwrap()
        .ends_with("logged in"));
    assert_eq!(heads.lock().len(), 1);
}
