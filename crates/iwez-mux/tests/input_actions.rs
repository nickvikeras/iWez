//! Input (§6.6) and actions (§7.10) through `MuxClient::run_session` against a scripted mux that
//! records every PDU outside the read allowlist; and the `SetFocusedPane` side session (§4.3).

mod common;

use codec::*;
use common::next_request;
use config::keyassignment::SpawnTabDomain;
use iwez_mux::{
    show_on_desktop, ActionOutcome, ActionRequest, ClientConfig, Event, InputRequest, KeyMods,
    KeyName, MuxClient, SessionEnd, SplitDirection, WheelDirection, CODEC_VERSION, FIRST_SERIAL,
};
use mux::renderable::{RenderableDimensions, StableCursorPosition};
use mux::tab::{
    PaneEntry, PaneNode, SplitDirection as MuxSplit, SplitDirectionAndSize, SplitRequest,
    SplitSize,
};
use parking_lot::Mutex;
use std::sync::Arc;
use std::time::Duration;
use termwiz::input::{KeyCode, KeyEvent, Modifiers};
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream, ReadHalf, WriteHalf};
use wezterm_term::TerminalSize;

const PANE: u64 = 3;
/// Input to this pane gets an `ErrorResponse`, as for a pane that has gone.
const DEAD_PANE: u64 = 404;
/// `TabTitleChanged` with this title is never answered.
const UNANSWERED: &str = "unanswered";

fn size(cols: usize, rows: usize) -> TerminalSize {
    TerminalSize {
        rows,
        cols,
        pixel_width: 0,
        pixel_height: 0,
        dpi: 0,
    }
}

fn entry() -> PaneEntry {
    PaneEntry {
        window_id: 1,
        tab_id: 2,
        pane_id: PANE as usize,
        title: "shell".into(),
        size: size(80, 24),
        working_dir: None,
        is_active_pane: true,
        is_zoomed_pane: false,
        workspace: "default".into(),
        cursor_pos: StableCursorPosition::default(),
        physical_top: 0,
        top_row: 0,
        left_col: 0,
        tty_name: None,
    }
}

fn is_read(pdu: &Pdu) -> bool {
    matches!(
        pdu,
        Pdu::GetCodecVersion(_)
            | Pdu::ListPanes(_)
            | Pdu::GetLines(_)
            | Pdu::GetPaneRenderChanges(_)
            | Pdu::GetPaneRenderableDimensions(_)
            | Pdu::GetImageCell(_)
            | Pdu::Ping(_)
    )
}

fn error(reason: &str) -> Option<Pdu> {
    Some(Pdu::ErrorResponse(ErrorResponse {
        reason: reason.into(),
    }))
}

fn spawned(tab_id: usize, pane_id: usize, window_id: usize) -> Option<Pdu> {
    Some(Pdu::SpawnResponse(SpawnResponse {
        tab_id,
        pane_id,
        window_id,
        size: size(80, 24),
    }))
}

/// The reply `sessionhandler.rs` gives to a PDU outside the read allowlist; None: no reply. An
/// error carries the mux's own text: `format!("Error: {err:#}")` around the handler's
/// `anyhow!("no such pane {}", pane_id)` (sessionhandler.rs `send_response`). A zoom
/// (`SetPaneZoomed` with `zoomed: true`) and a `Resize` get no automatic reply: the test feeds
/// theirs ([`Conn::reply`]).
fn answer(pdu: &Pdu) -> Option<Pdu> {
    let unit = Some(Pdu::UnitResponse(UnitResponse {}));
    match pdu {
        Pdu::SendKeyDown(SendKeyDown { pane_id, .. })
        | Pdu::SendPaste(SendPaste { pane_id, .. })
        | Pdu::WriteToPane(WriteToPane { pane_id, .. })
            if *pane_id as u64 == DEAD_PANE =>
        {
            error(&format!("Error: no such pane {pane_id}"))
        }
        Pdu::KillPane(KillPane { pane_id }) if *pane_id as u64 == DEAD_PANE => {
            error(&format!("Error: no such pane {pane_id}"))
        }
        Pdu::TabTitleChanged(t) if t.title == UNANSWERED => None,
        Pdu::SetPaneZoomed(SetPaneZoomed { zoomed: true, .. }) | Pdu::Resize(_) => None,
        Pdu::SpawnV2(_) => spawned(11, 12, 13),
        Pdu::SplitPane(_) => spawned(21, 22, 23),
        _ => unit,
    }
}

/// The one-pane listing: `PANE` alone in tab 2.
fn one_pane() -> ListPanesResponse {
    ListPanesResponse {
        tabs: vec![PaneNode::Leaf(entry())],
        tab_titles: vec!["tab".into()],
        window_titles: Default::default(),
    }
}

/// A scripted mux: answers the read PDUs (`ListPanes` with `list`), records every other PDU in
/// order with the serial of the latest one, and answers it with [`answer`]; writes each
/// `(serial, pdu)` from `outgoing` with that serial (0: an unsolicited push).
async fn fake_mux(
    mut r: ReadHalf<DuplexStream>,
    mut w: WriteHalf<DuplexStream>,
    list: fn() -> ListPanesResponse,
    seen: Arc<Mutex<Vec<Pdu>>>,
    last_serial: Arc<Mutex<u64>>,
    mut outgoing: tokio::sync::mpsc::UnboundedReceiver<(u64, Pdu)>,
) {
    let mut buf = Vec::new();
    loop {
        let Some(req) = next_request(&mut buf) else {
            let mut chunk = [0u8; 4096];
            tokio::select! {
                Some((serial, pdu)) = outgoing.recv() => {
                    let mut out = vec![];
                    pdu.encode(&mut out, serial).unwrap();
                    if w.write_all(&out).await.is_err() {
                        return;
                    }
                }
                read = r.read(&mut chunk) => match read {
                    Ok(0) | Err(_) => return,
                    Ok(n) => buf.extend_from_slice(&chunk[..n]),
                },
            }
            continue;
        };
        let reply = match &req.pdu {
            Pdu::GetCodecVersion(_) => Some(Pdu::GetCodecVersionResponse(GetCodecVersionResponse {
                codec_vers: CODEC_VERSION,
                version_string: "fake".into(),
                executable_path: "/fake".into(),
                config_file_path: None,
            })),
            Pdu::ListPanes(_) => Some(Pdu::ListPanesResponse(list())),
            Pdu::Ping(_) => Some(Pdu::Pong(Pong {})),
            pdu if is_read(pdu) => panic!("unscripted read {pdu:?}"),
            pdu => answer(pdu),
        };
        if !is_read(&req.pdu) {
            *last_serial.lock() = req.serial;
            seen.lock().push(req.pdu);
        }
        if let Some(reply) = reply {
            let mut out = vec![];
            reply.encode(&mut out, req.serial).unwrap();
            if w.write_all(&out).await.is_err() {
                return;
            }
        }
    }
}

struct Rig {
    client: Arc<MuxClient>,
    trace: Arc<Mutex<Vec<String>>>,
}

/// One connection of `client` to a fresh fake mux.
struct Conn {
    seen: Arc<Mutex<Vec<Pdu>>>,
    /// Serial of the latest PDU in `seen`.
    last_serial: Arc<Mutex<u64>>,
    outgoing: tokio::sync::mpsc::UnboundedSender<(u64, Pdu)>,
    session: tokio::task::JoinHandle<SessionEnd>,
}

impl Rig {
    fn new() -> Rig {
        let trace = Arc::new(Mutex::new(Vec::new()));
        let sink = Arc::clone(&trace);
        let client = MuxClient::new(ClientConfig {
            pdu_trace: Some(Arc::new(move |l: &str| sink.lock().push(l.to_string()))),
            client_hostname: "iWez (test)".into(),
            client_username: "tester".into(),
            ..Default::default()
        });
        Rig { client, trace }
    }

    /// Connects to a mux listing [`one_pane`] and waits until the session is live (its first
    /// model is out).
    async fn connect(&self) -> Conn {
        self.connect_listing(one_pane).await
    }

    /// Connects to a mux whose `ListPanes` replies are `list()` and waits until the session is
    /// live (its first model is out).
    async fn connect_listing(&self, list: fn() -> ListPanesResponse) -> Conn {
        let (client_end, mux_end) = tokio::io::duplex(256 * 1024);
        let (mr, mw) = tokio::io::split(mux_end);
        let seen = Arc::new(Mutex::new(Vec::new()));
        let last_serial = Arc::new(Mutex::new(0));
        let (outgoing, outgoing_rx) = tokio::sync::mpsc::unbounded_channel();
        tokio::spawn(fake_mux(
            mr,
            mw,
            list,
            Arc::clone(&seen),
            Arc::clone(&last_serial),
            outgoing_rx,
        ));
        let (cr, cw) = tokio::io::split(client_end);
        let c = Arc::clone(&self.client);
        let session = tokio::spawn(async move { c.run_session(cr, cw).await });
        next_matching(&self.client, |e| matches!(e, Event::Model { .. })).await;
        Conn {
            seen,
            last_serial,
            outgoing,
            session,
        }
    }
}

impl Conn {
    /// Waits until the mux has recorded `n` PDUs, then returns them.
    async fn wait_seen(&self, n: usize) -> Vec<Pdu> {
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                if self.seen.lock().len() >= n {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap_or_else(|_| panic!("{n} PDUs within 10 s, got {:?}", self.seen.lock()));
        std::mem::take(&mut *self.seen.lock())
    }

    /// Nothing more reaches the mux within 200 ms.
    async fn assert_quiet(&self) {
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(*self.seen.lock(), vec![], "unexpected PDUs");
    }

    /// Answers the latest PDU the mux recorded with `reply`.
    fn reply(&self, reply: Pdu) {
        let serial = *self.last_serial.lock();
        self.outgoing.send((serial, reply)).unwrap();
    }

    /// Pushes a render change of `PANE` with `mouse_grabbed` and a new `title`, and waits until
    /// the client published that title (the push was handled).
    async fn push_mouse_grabbed(&self, client: &MuxClient, mouse_grabbed: bool, title: &str) {
        let push = Pdu::GetPaneRenderChangesResponse(GetPaneRenderChangesResponse {
            pane_id: PANE as usize,
            mouse_grabbed,
            cursor_position: StableCursorPosition::default(),
            dimensions: RenderableDimensions {
                cols: 80,
                viewport_rows: 24,
                ..Default::default()
            },
            dirty_lines: vec![],
            title: title.into(),
            working_dir: None,
            bonus_lines: Default::default(),
            input_serial: None,
            seqno: 0,
        });
        self.outgoing.send((0, push)).unwrap();
        next_matching(client, |e| {
            matches!(e, Event::Title { pane, title: t } if *pane == PANE && t == title)
        })
        .await;
    }

    async fn close(self, client: &MuxClient) {
        client.close();
        let end = tokio::time::timeout(Duration::from_secs(10), self.session)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(end, SessionEnd::Closed);
    }
}

/// The next event `want` accepts, within 10 s in all: the session publishes other events (an
/// ingest sample every second), so a per-event timeout would never fire.
async fn next_matching(client: &MuxClient, want: impl Fn(&Event) -> bool) -> Event {
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let e = client.next_event().await;
            if want(&e) {
                return e;
            }
        }
    })
    .await
    .expect("a matching event within 10 s")
}

async fn action_result(client: &MuxClient, id: u64) -> Result<ActionOutcome, String> {
    match next_matching(client, |e| matches!(e, Event::ActionResult { id: i, .. } if *i == id))
        .await
    {
        Event::ActionResult { result, .. } => result,
        _ => unreachable!(),
    }
}

fn key(c: char) -> InputRequest {
    InputRequest::Key {
        key: KeyName::Char(c),
        mods: KeyMods::default(),
    }
}

fn assert_client_id(pdu: &Pdu) {
    let Pdu::SetClientId(SetClientId {
        client_id,
        is_proxy,
    }) = pdu
    else {
        panic!("SetClientId first, got {pdu:?}")
    };
    assert!(!is_proxy);
    assert_eq!(client_id.hostname, "iWez (test)");
    assert_eq!(client_id.username, "tester");
    assert_eq!(client_id.pid, std::process::id());
    assert_eq!(client_id.ssh_auth_sock, None);
}

fn key_event(pdu: &Pdu) -> (u64, KeyEvent) {
    match pdu {
        Pdu::SendKeyDown(k) => (k.pane_id as u64, k.event.clone()),
        other => panic!("SendKeyDown, got {other:?}"),
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn input_needs_an_armed_pane_and_set_client_id_goes_first_once() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect().await;

    assert!(!c.send_input(PANE, key('x')), "not armed: nothing queued");
    conn.assert_quiet().await;

    c.arm_input(PANE);
    assert_eq!(c.armed_panes(), vec![PANE]);
    assert!(!c.send_input(PANE + 1, key('x')), "armed for another pane");
    assert!(c.send_input(
        PANE,
        InputRequest::Key {
            key: KeyName::Left,
            mods: KeyMods {
                ctrl: true,
                alt: true,
                ..Default::default()
            },
        }
    ));
    let seen = conn.wait_seen(2).await;
    assert_client_id(&seen[0]);
    assert_eq!(
        key_event(&seen[1]),
        (
            PANE,
            KeyEvent {
                key: KeyCode::LeftArrow,
                modifiers: Modifiers::CTRL | Modifiers::ALT,
            }
        )
    );

    assert!(c.send_input(PANE, InputRequest::Paste("two\nlines".into())));
    assert!(c.send_input(PANE, InputRequest::Write(b"\x1b[A".to_vec())));
    assert_eq!(
        conn.wait_seen(2).await,
        vec![
            Pdu::SendPaste(SendPaste {
                pane_id: PANE as usize,
                data: "two\nlines".into()
            }),
            Pdu::WriteToPane(WriteToPane {
                pane_id: PANE as usize,
                data: b"\x1b[A".to_vec()
            }),
        ],
        "no second SetClientId"
    );

    // A second armed pane has its own grant; disarming it leaves PANE armed.
    c.arm_input(PANE + 1);
    assert_eq!(c.armed_panes(), vec![PANE, PANE + 1]);
    assert!(c.send_input(PANE + 1, key('y')));
    assert!(c.send_input(PANE, key('z')));
    let seen = conn.wait_seen(2).await;
    assert_eq!(
        (key_event(&seen[0]), key_event(&seen[1])),
        (
            (
                PANE + 1,
                KeyEvent {
                    key: KeyCode::Char('y'),
                    modifiers: Modifiers::NONE
                }
            ),
            (
                PANE,
                KeyEvent {
                    key: KeyCode::Char('z'),
                    modifiers: Modifiers::NONE
                }
            )
        )
    );
    c.disarm_input(PANE + 1);
    assert_eq!(c.armed_panes(), vec![PANE]);
    assert!(!c.send_input(PANE + 1, key('x')), "disarmed");
    assert!(c.send_input(PANE, key('w')), "still armed");
    assert_eq!(key_event(&conn.wait_seen(1).await[0]).0, PANE);

    c.disarm_all_input();
    assert_eq!(c.armed_panes(), Vec::<u64>::new());
    assert!(!c.send_input(PANE, key('x')), "disarmed");
    conn.assert_quiet().await;

    let trace = rig.trace.lock().clone();
    let classes: Vec<(&str, &str)> = trace
        .iter()
        .map(|l| {
            let f: Vec<&str> = l.split(' ').collect();
            assert_eq!(f.len(), 4, "main-session lines have no suffix: {l}");
            (f[2], f[3])
        })
        .filter(|(_, class)| *class != "class=read")
        .collect();
    assert_eq!(
        classes,
        [
            ("pdu=SetClientId", "class=input"),
            ("pdu=SendKeyDown", "class=input"),
            ("pdu=SendPaste", "class=input"),
            ("pdu=WriteToPane", "class=input"),
            ("pdu=SendKeyDown", "class=input"),
            ("pdu=SendKeyDown", "class=input"),
            ("pdu=SendKeyDown", "class=input"),
        ]
    );
    conn.close(c).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_wheel_goes_out_as_send_mouse_event_only_while_the_armed_pane_grabs_the_mouse() {
    use wezterm_term::input::{MouseButton, MouseEvent, MouseEventKind};
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect().await;
    let wheel = |direction| InputRequest::Wheel {
        direction,
        column: 3,
        row: 4,
        mods: KeyMods {
            alt: true,
            ..Default::default()
        },
    };
    c.arm_input(PANE);
    assert!(!c.send_input(PANE, wheel(WheelDirection::Up)), "no push yet");
    conn.push_mouse_grabbed(c, false, "plain").await;
    assert!(!c.send_input(PANE, wheel(WheelDirection::Up)), "not grabbed");
    conn.assert_quiet().await;

    conn.push_mouse_grabbed(c, true, "grabbed").await;
    assert!(
        !c.send_input_once(PANE, vec![wheel(WheelDirection::Up)]),
        "never one-shot"
    );
    assert!(c.send_input(PANE, wheel(WheelDirection::Down)));
    let seen = conn.wait_seen(2).await;
    assert_client_id(&seen[0]);
    assert_eq!(
        seen[1],
        Pdu::SendMouseEvent(SendMouseEvent {
            pane_id: PANE as usize,
            event: MouseEvent {
                kind: MouseEventKind::Press,
                x: 3,
                y: 4,
                x_pixel_offset: 0,
                y_pixel_offset: 0,
                button: MouseButton::WheelDown(1),
                modifiers: Modifiers::ALT,
            },
        })
    );

    conn.push_mouse_grabbed(c, false, "released").await;
    assert!(!c.send_input(PANE, wheel(WheelDirection::Up)), "released");
    conn.assert_quiet().await;
    let traced: Vec<String> = rig
        .trace
        .lock()
        .iter()
        .filter(|l| !l.ends_with(" class=read"))
        .map(|l| l.split_once(' ').unwrap().1.split_once(' ').unwrap().1.to_owned())
        .collect();
    assert_eq!(
        traced,
        [
            "pdu=SetClientId class=input",
            "pdu=SendMouseEvent class=input"
        ]
    );
    conn.close(c).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn one_shot_input_sends_exactly_its_requests_and_leaves_input_unarmed() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect().await;
    assert!(!c.send_input_once(PANE, vec![]), "nothing to send");
    assert!(c.send_input_once(
        PANE,
        vec![
            InputRequest::Key {
                key: KeyName::Enter,
                mods: KeyMods::default()
            },
            InputRequest::Key {
                key: KeyName::Function(5),
                mods: KeyMods {
                    shift: true,
                    sup: true,
                    ..Default::default()
                }
            },
        ]
    ));
    let seen = conn.wait_seen(3).await;
    assert_eq!(seen.len(), 3, "SetClientId and the two keys: {seen:?}");
    assert_client_id(&seen[0]);
    assert_eq!(key_event(&seen[1]).1.key, KeyCode::Enter);
    assert_eq!(
        key_event(&seen[2]).1,
        KeyEvent {
            key: KeyCode::Function(5),
            modifiers: Modifiers::SHIFT | Modifiers::SUPER,
        }
    );
    assert_eq!(c.armed_panes(), Vec::<u64>::new());
    assert!(!c.send_input(PANE, key('x')), "the one-shot grant is gone");
    conn.assert_quiet().await;
    conn.close(c).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn keystrokes_keep_call_order_across_armed_and_one_shot_input() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect().await;
    c.arm_input(PANE);
    // Every 25th request is a paste, every 40th goes through a one-shot grant.
    let requests: Vec<InputRequest> = (0..150u32)
        .map(|i| match i % 25 {
            24 => InputRequest::Paste(format!("paste {i}")),
            _ => key(char::from(b'a' + (i % 26) as u8)),
        })
        .collect();
    for (i, req) in requests.iter().enumerate() {
        if i % 40 == 39 {
            assert!(c.send_input_once(PANE, vec![req.clone()]));
        } else {
            assert!(c.send_input(PANE, req.clone()));
        }
    }
    let seen = conn.wait_seen(requests.len() + 1).await;
    assert_client_id(&seen[0]);
    assert_eq!(seen.len(), requests.len() + 1);
    for (i, (got, sent)) in seen[1..].iter().zip(&requests).enumerate() {
        match sent {
            InputRequest::Paste(text) => assert_eq!(
                got,
                &Pdu::SendPaste(SendPaste {
                    pane_id: PANE as usize,
                    data: text.clone()
                }),
                "request {i}"
            ),
            InputRequest::Key {
                key: KeyName::Char(ch),
                ..
            } => assert_eq!(key_event(got).1.key, KeyCode::Char(*ch), "request {i}"),
            other => unreachable!("{other:?}"),
        }
    }
    conn.assert_quiet().await;
    conn.close(c).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn input_error_replies_become_warnings() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect().await;
    c.arm_input(DEAD_PANE);
    assert!(c.send_input(DEAD_PANE, key('q')));
    let warning = next_matching(c, |e| matches!(e, Event::Warning(_))).await;
    assert_eq!(
        warning,
        Event::Warning("input to pane 404 failed: Error: no such pane 404".into())
    );
    conn.close(c).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn each_action_sends_exactly_its_cli_pdu_and_reports_the_reply() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect().await;

    let id = c.action(ActionRequest::SpawnTab {
        window_id: 1,
        workspace: "work".into(),
        cwd: Some("/src".into()),
        cols: 120,
        rows: 40,
    });
    assert_eq!(id, 1);
    let seen = conn.wait_seen(2).await;
    assert_client_id(&seen[0]);
    assert_eq!(
        seen[1],
        Pdu::SpawnV2(SpawnV2 {
            domain: SpawnTabDomain::DefaultDomain,
            window_id: Some(1),
            command: None,
            command_dir: Some("/src".into()),
            size: TerminalSize {
                rows: 40,
                cols: 120,
                pixel_width: 960,
                pixel_height: 640,
                dpi: 0,
            },
            workspace: "work".into(),
        })
    );
    assert_eq!(
        action_result(c, id).await,
        Ok(ActionOutcome::Spawned {
            pane: 12,
            tab: 11,
            window: 13
        })
    );

    let cases: Vec<(ActionRequest, Pdu, Result<ActionOutcome, String>)> = vec![
        (
            ActionRequest::SpawnWorkspace {
                workspace: "new".into(),
                cwd: None,
                cols: 80,
                rows: 24,
            },
            Pdu::SpawnV2(SpawnV2 {
                domain: SpawnTabDomain::DefaultDomain,
                window_id: None,
                command: None,
                command_dir: None,
                size: TerminalSize {
                    rows: 24,
                    cols: 80,
                    pixel_width: 640,
                    pixel_height: 384,
                    dpi: 0,
                },
                workspace: "new".into(),
            }),
            Ok(ActionOutcome::Spawned {
                pane: 12,
                tab: 11,
                window: 13,
            }),
        ),
        (
            ActionRequest::SplitPane {
                pane: PANE,
                direction: SplitDirection::Right,
            },
            split(MuxSplit::Horizontal),
            Ok(ActionOutcome::Spawned {
                pane: 22,
                tab: 21,
                window: 23,
            }),
        ),
        (
            ActionRequest::SplitPane {
                pane: PANE,
                direction: SplitDirection::Down,
            },
            split(MuxSplit::Vertical),
            Ok(ActionOutcome::Spawned {
                pane: 22,
                tab: 21,
                window: 23,
            }),
        ),
        (
            ActionRequest::KillPane { pane: PANE },
            Pdu::KillPane(KillPane {
                pane_id: PANE as usize,
            }),
            Ok(ActionOutcome::Done),
        ),
        (
            ActionRequest::KillPane { pane: DEAD_PANE },
            Pdu::KillPane(KillPane {
                pane_id: DEAD_PANE as usize,
            }),
            Err("Error: no such pane 404".into()),
        ),
        (
            ActionRequest::RenameTab {
                tab_id: 2,
                title: "logs".into(),
            },
            Pdu::TabTitleChanged(TabTitleChanged {
                tab_id: 2,
                title: "logs".into(),
            }),
            Ok(ActionOutcome::Done),
        ),
        (
            ActionRequest::RenameWorkspace {
                old: "default".into(),
                new: "main".into(),
            },
            Pdu::RenameWorkspace(RenameWorkspace {
                old_workspace: "default".into(),
                new_workspace: "main".into(),
            }),
            Ok(ActionOutcome::Done),
        ),
    ];
    for (n, (req, pdu, result)) in cases.into_iter().enumerate() {
        let id = c.action(req);
        assert_eq!(id, n as u64 + 2, "ids are one monotonic sequence");
        assert_eq!(conn.wait_seen(1).await, vec![pdu], "one PDU, no SetClientId");
        assert_eq!(action_result(c, id).await, result);
    }
    conn.assert_quiet().await;

    let trace = rig.trace.lock().clone();
    let actions = trace
        .iter()
        .filter(|l| l.ends_with(" class=action"))
        .count();
    assert_eq!(actions, 8);
    conn.close(c).await;
}

fn split(direction: MuxSplit) -> Pdu {
    Pdu::SplitPane(SplitPane {
        pane_id: PANE as usize,
        split_request: SplitRequest {
            direction,
            target_is_second: true,
            size: SplitSize::Percent(50),
            top_level: false,
        },
        command: None,
        command_dir: None,
        domain: SpawnTabDomain::CurrentPaneDomain,
        move_pane_id: None,
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn set_client_id_goes_once_per_session_and_again_after_a_reconnect() {
    let rig = Rig::new();
    let c = &rig.client;

    let first = rig.connect().await;
    first.assert_quiet().await;
    c.arm_input(PANE);
    assert!(c.send_input(PANE, key('a')));
    let seen = first.wait_seen(2).await;
    assert_client_id(&seen[0]);
    let id = c.action(ActionRequest::KillPane { pane: PANE });
    assert_eq!(
        first.wait_seen(1).await,
        vec![Pdu::KillPane(KillPane {
            pane_id: PANE as usize
        })]
    );
    action_result(c, id).await.unwrap();
    first.close(c).await;

    // Arming survives the reconnect; the new session sends SetClientId at its own first grant.
    assert!(!c.send_input(PANE, key('b')), "no live session");
    let second = rig.connect().await;
    second.assert_quiet().await;
    assert_eq!(c.armed_panes(), vec![PANE]);
    let id = c.action(ActionRequest::RenameTab {
        tab_id: 2,
        title: "t".into(),
    });
    let seen = second.wait_seen(2).await;
    assert_client_id(&seen[0]);
    assert!(matches!(seen[1], Pdu::TabTitleChanged(_)));
    action_result(c, id).await.unwrap();
    assert!(c.send_input(PANE, key('c')));
    assert_eq!(key_event(&second.wait_seen(1).await[0]).1.key, KeyCode::Char('c'));
    second.close(c).await;

    let client_ids = rig
        .trace
        .lock()
        .iter()
        .filter(|l| l.contains(" pdu=SetClientId "))
        .count();
    assert_eq!(client_ids, 2);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn actions_fail_without_a_session_and_when_it_ends_unanswered() {
    let rig = Rig::new();
    let c = &rig.client;
    let id = c.action(ActionRequest::KillPane { pane: PANE });
    assert_eq!(action_result(c, id).await, Err("not connected".into()));

    let conn = rig.connect().await;
    let id = c.action(ActionRequest::RenameTab {
        tab_id: 2,
        title: UNANSWERED.into(),
    });
    assert_eq!(conn.wait_seen(2).await.len(), 2);
    conn.close(c).await;
    assert_eq!(action_result(c, id).await, Err("session ended".into()));
}

/// A pane that is not the active pane of its tab.
const INACTIVE_PANE: u64 = 5;
/// The active and zoomed pane of [`ZOOMED_TAB`].
const ZOOMED_PANE: u64 = 7;
const ZOOMED_TAB: u64 = 6;
/// The active pane of [`PLAIN_TAB`]; its size has no pixel dimensions.
const PLAIN_PANE: u64 = 10;
const PLAIN_TAB: u64 = 9;

fn listed(tab_id: u64, pane: u64, active: bool, zoomed: bool, size: TerminalSize) -> PaneNode {
    PaneNode::Leaf(PaneEntry {
        tab_id: tab_id as usize,
        pane_id: pane as usize,
        is_active_pane: active,
        is_zoomed_pane: zoomed,
        size,
        ..entry()
    })
}

/// Tab 2: `PANE` (active; 10×20-pixel cells at 144 dpi) split with `INACTIVE_PANE`; tab
/// `ZOOMED_TAB`: `ZOOMED_PANE`, active and zoomed; tab `PLAIN_TAB`: `PLAIN_PANE`, active, with
/// no pixel size.
fn phone_panes() -> ListPanesResponse {
    let hidpi = TerminalSize {
        rows: 24,
        cols: 80,
        pixel_width: 800,
        pixel_height: 480,
        dpi: 144,
    };
    ListPanesResponse {
        tabs: vec![
            PaneNode::Split {
                left: Box::new(listed(2, PANE, true, false, hidpi)),
                right: Box::new(listed(2, INACTIVE_PANE, false, false, hidpi)),
                node: SplitDirectionAndSize {
                    direction: MuxSplit::Horizontal,
                    first: hidpi,
                    second: hidpi,
                },
            },
            listed(ZOOMED_TAB, ZOOMED_PANE, true, true, size(80, 24)),
            listed(PLAIN_TAB, PLAIN_PANE, true, false, size(80, 24)),
        ],
        tab_titles: vec!["split".into(), "zoomed".into(), "plain".into()],
        window_titles: Default::default(),
    }
}

fn zoom(tab_id: u64, pane: u64, zoomed: bool) -> Pdu {
    Pdu::SetPaneZoomed(SetPaneZoomed {
        containing_tab_id: tab_id as usize,
        pane_id: pane as usize,
        zoomed,
    })
}

fn unit() -> Pdu {
    Pdu::UnitResponse(UnitResponse {})
}

/// Trace lines outside the read class, without their time and serial.
fn traced_writes(trace: &Mutex<Vec<String>>) -> Vec<String> {
    trace
        .lock()
        .iter()
        .filter(|l| !l.ends_with(" class=read"))
        .map(|l| l.splitn(3, ' ').nth(2).unwrap().to_owned())
        .collect()
}

/// No `ActionResult` is out yet.
fn assert_no_action_result(client: &MuxClient) {
    while let Some(e) = client.try_next_event() {
        assert!(!matches!(e, Event::ActionResult { .. }), "early {e:?}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn resize_to_phone_zooms_the_active_pane_then_resizes_it_after_the_zoom_reply() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect_listing(phone_panes).await;
    let id = c.action(ActionRequest::ResizeToPhone {
        tab_id: 2,
        pane: PANE,
        cols: 40,
        rows: 30,
    });
    let seen = conn.wait_seen(2).await;
    assert_eq!(seen.len(), 2, "nothing but SetClientId and the zoom: {seen:?}");
    assert_client_id(&seen[0]);
    assert_eq!(seen[1], zoom(2, PANE, true));
    // Past the 500 ms hold: a hold timed from the zoom's send would show a Resize here.
    tokio::time::sleep(Duration::from_millis(800)).await;
    conn.assert_quiet().await;
    assert_no_action_result(c);

    conn.reply(unit());
    assert_eq!(
        conn.wait_seen(1).await,
        vec![Pdu::Resize(Resize {
            containing_tab_id: 2,
            pane_id: PANE as usize,
            size: TerminalSize {
                rows: 30,
                cols: 40,
                pixel_width: 400,
                pixel_height: 600,
                dpi: 144,
            },
        })]
    );
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_no_action_result(c);
    conn.reply(unit());
    assert_eq!(action_result(c, id).await, Ok(ActionOutcome::Done));
    conn.assert_quiet().await;
    assert_eq!(
        traced_writes(&rig.trace),
        [
            "pdu=SetClientId class=input",
            "pdu=SetPaneZoomed class=action zoomed=true",
            "pdu=Resize class=action",
        ]
    );
    conn.close(c).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_failed_zoom_fails_the_resize_to_phone_and_sends_no_resize() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect_listing(phone_panes).await;
    let id = c.action(ActionRequest::ResizeToPhone {
        tab_id: PLAIN_TAB,
        pane: PLAIN_PANE,
        cols: 40,
        rows: 30,
    });
    let seen = conn.wait_seen(2).await;
    assert_eq!(seen[1], zoom(PLAIN_TAB, PLAIN_PANE, true));
    conn.reply(error("Error: no such tab 9").unwrap());
    assert_eq!(action_result(c, id).await, Err("Error: no such tab 9".into()));
    // Past the 500 ms hold after which a held Resize would go out.
    tokio::time::sleep(Duration::from_millis(800)).await;
    conn.assert_quiet().await;
    assert!(!traced_writes(&rig.trace).iter().any(|l| l.contains("pdu=Resize")));
    conn.close(c).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn resize_to_phone_is_refused_unsent_unless_it_targets_an_unzoomed_tab_s_active_pane() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect_listing(phone_panes).await;
    // Each case fails exactly one check; the reason names it.
    let refused = [
        (2, INACTIVE_PANE, 40, 30, "is not the active pane of tab 2"),
        (ZOOMED_TAB, ZOOMED_PANE, 40, 30, "tab 6 already has a zoomed pane"),
        (PLAIN_TAB, PANE, 40, 30, "pane 3 is in tab 2, not tab 9"),
        (2, DEAD_PANE, 40, 30, "is not listed by the mux"),
        (2, PANE, 0, 30, "needs a non-zero size"),
        (2, PANE, 40, 0, "needs a non-zero size"),
    ];
    for (tab_id, pane, cols, rows, why) in refused {
        let id = c.action(ActionRequest::ResizeToPhone {
            tab_id,
            pane,
            cols,
            rows,
        });
        let result = action_result(c, id).await;
        assert!(
            result.as_ref().is_err_and(|reason| reason.contains(why)),
            "tab {tab_id} pane {pane} {cols}x{rows}: {result:?}"
        );
    }
    conn.assert_quiet().await;
    assert_eq!(traced_writes(&rig.trace), Vec::<String>::new());
    conn.close(c).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_failed_resize_leaves_the_pane_zoomed_and_says_so() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect_listing(phone_panes).await;
    let id = c.action(ActionRequest::ResizeToPhone {
        tab_id: PLAIN_TAB,
        pane: PLAIN_PANE,
        cols: 40,
        rows: 30,
    });
    conn.wait_seen(2).await;
    conn.reply(unit());
    // No pixel size listed: 8×16-pixel cells, as for a spawn.
    assert_eq!(
        conn.wait_seen(1).await,
        vec![Pdu::Resize(Resize {
            containing_tab_id: PLAIN_TAB as usize,
            pane_id: PLAIN_PANE as usize,
            size: TerminalSize {
                rows: 30,
                cols: 40,
                pixel_width: 320,
                pixel_height: 480,
                dpi: 0,
            },
        })]
    );
    conn.reply(error("Error: resize failed").unwrap());
    let reason = action_result(c, id).await.unwrap_err();
    assert!(reason.contains("Error: resize failed"), "{reason}");
    assert!(reason.contains("stays zoomed"), "{reason}");
    conn.assert_quiet().await;
    conn.close(c).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn restore_pane_size_sends_only_the_unzoom() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect_listing(phone_panes).await;
    // Always sent: the mux itself ignores an unzoom of a pane that is not zoomed.
    let id = c.action(ActionRequest::RestorePaneSize {
        tab_id: 2,
        pane: PANE,
    });
    let seen = conn.wait_seen(2).await;
    assert_client_id(&seen[0]);
    assert_eq!(seen[1], zoom(2, PANE, false));
    assert_eq!(action_result(c, id).await, Ok(ActionOutcome::Done));
    conn.assert_quiet().await;
    assert_eq!(
        traced_writes(&rig.trace),
        [
            "pdu=SetClientId class=input",
            "pdu=SetPaneZoomed class=action zoomed=false",
        ]
    );
    conn.close(c).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_restore_during_the_hold_fails_the_resize_to_phone_and_no_resize_follows() {
    let rig = Rig::new();
    let c = &rig.client;
    let conn = rig.connect_listing(phone_panes).await;
    let id = c.action(ActionRequest::ResizeToPhone {
        tab_id: 2,
        pane: PANE,
        cols: 40,
        rows: 30,
    });
    conn.wait_seen(2).await;
    conn.reply(unit());
    let restore = c.action(ActionRequest::RestorePaneSize {
        tab_id: 2,
        pane: PANE,
    });
    assert_eq!(conn.wait_seen(1).await, vec![zoom(2, PANE, false)]);
    assert_eq!(
        action_result(c, id).await,
        Err("restored before the resize went out; pane 3 was not resized".into())
    );
    conn.reply(unit());
    assert_eq!(action_result(c, restore).await, Ok(ActionOutcome::Done));
    // Past the 500 ms hold after which the held Resize would have gone out.
    tokio::time::sleep(Duration::from_millis(800)).await;
    conn.assert_quiet().await;
    assert_eq!(
        traced_writes(&rig.trace),
        [
            "pdu=SetClientId class=input",
            "pdu=SetPaneZoomed class=action zoomed=true",
            "pdu=SetPaneZoomed class=action zoomed=false",
        ]
    );
    conn.close(c).await;
}

/// The side session's mux: answers the codec request with `codec_vers` and records every PDU.
async fn side_mux(stream: DuplexStream, codec_vers: usize, seen: Arc<Mutex<Vec<Pdu>>>) {
    let (mut r, mut w) = tokio::io::split(stream);
    let mut buf = Vec::new();
    loop {
        let Some(req) = next_request(&mut buf) else {
            let mut chunk = [0u8; 4096];
            match r.read(&mut chunk).await {
                Ok(0) | Err(_) => return,
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
            }
            continue;
        };
        let reply = match &req.pdu {
            Pdu::GetCodecVersion(_) => Pdu::GetCodecVersionResponse(GetCodecVersionResponse {
                codec_vers,
                version_string: "fake".into(),
                executable_path: "/fake".into(),
                config_file_path: None,
            }),
            // sessionhandler.rs's `SetFocusedPane` handler, wrapped by `send_response`.
            Pdu::SetFocusedPane(SetFocusedPane { pane_id }) if *pane_id as u64 == DEAD_PANE => {
                Pdu::ErrorResponse(ErrorResponse {
                    reason: format!("Error: pane {pane_id} not found"),
                })
            }
            _ => Pdu::UnitResponse(UnitResponse {}),
        };
        seen.lock().push(req.pdu);
        let mut out = vec![];
        // A push ahead of the reply, which the side session skips.
        Pdu::PaneFocused(PaneFocused { pane_id: 1 })
            .encode(&mut out, 0)
            .unwrap();
        reply.encode(&mut out, req.serial).unwrap();
        if w.write_all(&out).await.is_err() {
            return;
        }
    }
}

async fn run_side(
    codec_vers: usize,
    pane: u64,
) -> (Result<(), String>, Vec<Pdu>, Vec<String>) {
    let (ours, theirs) = tokio::io::duplex(64 * 1024);
    let seen = Arc::new(Mutex::new(Vec::new()));
    let mux = tokio::spawn(side_mux(theirs, codec_vers, Arc::clone(&seen)));
    let trace = Arc::new(Mutex::new(Vec::new()));
    let sink = Arc::clone(&trace);
    let (r, w) = tokio::io::split(ours);
    let result = tokio::time::timeout(
        Duration::from_secs(10),
        show_on_desktop(
            r,
            w,
            pane,
            Some(Arc::new(move |l: &str| sink.lock().push(l.to_string()))),
        ),
    )
    .await
    .expect("the side session returns");
    // It shut its write half down, so the mux sees EOF.
    tokio::time::timeout(Duration::from_secs(10), mux)
        .await
        .expect("the side mux sees the stream end")
        .unwrap();
    let seen = std::mem::take(&mut *seen.lock());
    let trace = trace.lock().clone();
    (result, seen, trace)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn show_on_desktop_sends_only_the_codec_check_and_set_focused_pane() {
    let (result, seen, trace) = run_side(CODEC_VERSION, PANE).await;
    assert_eq!(result, Ok(()));
    assert_eq!(
        seen,
        vec![
            Pdu::GetCodecVersion(GetCodecVersion {}),
            Pdu::SetFocusedPane(SetFocusedPane {
                pane_id: PANE as usize
            }),
        ]
    );
    let fields: Vec<Vec<String>> = trace
        .iter()
        .map(|l| l.split(' ').skip(1).map(str::to_string).collect())
        .collect();
    assert_eq!(
        fields,
        [
            [
                format!("serial={FIRST_SERIAL}"),
                "pdu=GetCodecVersion".into(),
                "class=read".into(),
                "session=side".into()
            ],
            [
                format!("serial={}", FIRST_SERIAL + 1),
                "pdu=SetFocusedPane".into(),
                "class=action".into(),
                "session=side".into()
            ],
        ]
    );

    let (result, _, _) = run_side(CODEC_VERSION, DEAD_PANE).await;
    assert_eq!(result, Err("Error: pane 404 not found".into()));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn show_on_desktop_refuses_another_codec_before_focusing() {
    let (result, seen, _) = run_side(CODEC_VERSION + 1, PANE).await;
    assert!(result.unwrap_err().contains("codec"));
    assert_eq!(seen, vec![Pdu::GetCodecVersion(GetCodecVersion {})]);
}
