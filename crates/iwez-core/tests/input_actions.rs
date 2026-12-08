//! Input and actions through the real `MuxHost` against an in-process SSH server whose
//! direct-streamlocal channels lead to a scripted mux (§4.3, §6.6, §7.10): typing, a wheel notch
//! and an action go out on the main channel after one `SetClientId`; input is armed per pane
//! (§7.7); "Show on desktop" opens a second channel on the same SSH connection that carries
//! only `GetCodecVersion` and `SetFocusedPane`; every reply reaches `on_action_result`, and the
//! PDU trace marks the side session.

mod common;

use common::{next_request, spawn_sshd, test_keys, wait_for, SoftSigner, TestKeys};
use iwez_core::*;
use iwez_mux::codec::{
    GetCodecVersionResponse, GetPaneRenderChangesResponse, ListPanesResponse, Pdu, SpawnResponse,
    UnitResponse,
};
use parking_lot::Mutex;
use russh::keys::ssh_key::PublicKey;
use russh::server::{self, Auth, ChannelOpenHandle, Msg, Session};
use russh::Channel;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, Sender};
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// TCP connections accepted, and the PDU names each mux channel received, in channel order.
#[derive(Default)]
struct MuxScript {
    connections: AtomicUsize,
    channels: Mutex<Vec<Arc<Mutex<Vec<&'static str>>>>>,
}

/// The pane the scripted mux reports as grabbing the mouse, and the title of that push.
const GRABBING_PANE: u64 = 3;
const GRABBING_TITLE: &str = "grabbed";

/// Answers every request the way `sessionhandler.rs` does for an empty mux that accepts all
/// input and actions, and records each request's name. After its first `ListPanes` reply it
/// pushes one render change of [`GRABBING_PANE`] with `mouse_grabbed`.
async fn scripted_mux(channel: Channel<Msg>, seen: Arc<Mutex<Vec<&'static str>>>) {
    let mut stream = channel.into_stream();
    let mut buf = Vec::new();
    let mut pushed = false;
    loop {
        let Some(req) = next_request(&mut buf) else {
            let mut chunk = [0u8; 4096];
            match stream.read(&mut chunk).await {
                Ok(0) | Err(_) => return,
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
            }
            continue;
        };
        seen.lock().push(req.pdu.pdu_name());
        let list = matches!(req.pdu, Pdu::ListPanes(_));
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
            Pdu::SpawnV2(s) => Pdu::SpawnResponse(SpawnResponse {
                tab_id: 5,
                pane_id: 6,
                window_id: s.window_id.unwrap_or(9),
                size: s.size,
            }),
            _ => Pdu::UnitResponse(UnitResponse {}),
        };
        let mut out = vec![];
        reply.encode(&mut out, req.serial).unwrap();
        if list && !pushed {
            pushed = true;
            let mut push = GetPaneRenderChangesResponse {
                pane_id: GRABBING_PANE as usize,
                mouse_grabbed: true,
                cursor_position: Default::default(),
                dimensions: Default::default(),
                dirty_lines: vec![],
                title: GRABBING_TITLE.into(),
                working_dir: None,
                bonus_lines: Default::default(),
                input_serial: None,
                seqno: 0,
            };
            push.dimensions.cols = 80;
            push.dimensions.viewport_rows = 24;
            Pdu::GetPaneRenderChangesResponse(push)
                .encode(&mut out, 0)
                .unwrap();
        }
        if stream.write_all(&out).await.is_err() {
            return;
        }
    }
}

struct SshServer {
    user_key: PublicKey,
    script: Arc<MuxScript>,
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
        let seen = Arc::new(Mutex::new(Vec::new()));
        self.script.channels.lock().push(Arc::clone(&seen));
        tokio::spawn(scripted_mux(channel, seen));
        Ok(())
    }
}

#[derive(Debug)]
enum Seen {
    State(HostState),
    Action(ActionResult),
    Title(u64, String),
}

struct Recorder(Sender<Seen>);

impl HostObserver for Recorder {
    fn on_state(&self, state: HostState) {
        let _ = self.0.send(Seen::State(state));
    }
    fn on_model(&self, _: u64, _: Vec<MuxWorkspace>) {}
    fn on_title(&self, pane: u64, title: String) {
        let _ = self.0.send(Seen::Title(pane, title));
    }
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
    fn on_ssh_event(&self, _: String) {}
    fn on_action_result(&self, result: ActionResult) {
        let _ = self.0.send(Seen::Action(result));
    }
}

fn action_result(rx: &Receiver<Seen>) -> ActionResult {
    wait_for(rx, "action result", |s| match s {
        Seen::Action(r) => Some(r.clone()),
        _ => None,
    })
}

#[test]
fn typing_actions_and_show_on_desktop_share_one_ssh_connection() {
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
    let script = Arc::new(MuxScript::default());
    let accept_script = Arc::clone(&script);
    let port = spawn_sshd(&rt, host_key, move || {
        accept_script.connections.fetch_add(1, Ordering::SeqCst);
        SshServer {
            user_key: user_key.clone(),
            script: Arc::clone(&accept_script),
        }
    });

    let trace_path = std::env::temp_dir().join(format!(
        "iwez-core-input-actions-{}.trace",
        std::process::id()
    ));
    let _ = std::fs::remove_file(&trace_path);
    let (tx, rx) = std::sync::mpsc::channel();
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
            pdu_trace_path: Some(trace_path.to_string_lossy().into_owned()),
            client_name: "iWez (test)".into(),
        },
        Arc::new(SoftSigner(user)),
        Arc::new(Recorder(tx)),
    );

    // No session yet: actions fail at once, input is refused.
    let id = host.show_on_desktop(3);
    let r = action_result(&rx);
    assert_eq!((r.id, r.ok, r.message.as_deref()), (id, false, Some("not connected")));
    host.arm_input(3);
    assert!(!host.send_input(3, InputItem::Paste { text: "x".into() }));

    host.connect();
    // Live, and the scripted push of the grabbing pane was handled.
    let (mut live, mut grabbed) = (false, false);
    wait_for(&rx, "Live and the grabbing pane's push", |s| {
        match s {
            Seen::State(HostState::Live { .. }) => live = true,
            Seen::Title(pane, title) if *pane == GRABBING_PANE && title == GRABBING_TITLE => {
                grabbed = true
            }
            _ => {}
        }
        (live && grabbed).then_some(())
    });
    let no_mods = KeyMods {
        shift: false,
        ctrl: false,
        alt: false,
        sup: false,
    };
    let wheel = |direction| InputItem::Wheel {
        direction,
        column: 2,
        row: 7,
        mods: no_mods,
    };
    let key = |c: &str| InputItem::Key {
        key: KeyName::Char { text: c.into() },
        mods: no_mods,
    };
    assert!(host.send_input(
        3,
        InputItem::Key {
            key: KeyName::Char { text: "q".into() },
            mods: KeyMods {
                shift: false,
                ctrl: true,
                alt: false,
                sup: false
            },
        }
    ));
    assert!(!host.send_input(
        3,
        InputItem::Key {
            key: KeyName::Char { text: "qq".into() },
            mods: KeyMods {
                shift: false,
                ctrl: false,
                alt: false,
                sup: false
            },
        }
    ));

    // A second armed pane (§7.7): its own grant; it never pushed, so it has no mouse grab.
    host.arm_input(4);
    assert!(host.send_input(GRABBING_PANE, wheel(WheelDirection::Up)));
    assert!(!host.send_input(4, wheel(WheelDirection::Up)), "not grabbed");
    assert!(
        !host.send_input_once(GRABBING_PANE, vec![wheel(WheelDirection::Down)]),
        "a wheel is never one-shot"
    );
    assert!(host.send_input(4, key("r")));
    let spawn = host.spawn_tab(1, "default".into(), Some("/src".into()), 100, 30);
    assert_eq!(spawn, id + 1, "one id sequence for every action");
    let r = action_result(&rx);
    assert_eq!(
        (r.id, r.ok, r.pane_id, r.tab_id, r.window_id),
        (spawn, true, Some(6), Some(5), Some(1))
    );
    // The session sends queued input before queued actions, so pane 4's key is out.
    host.disarm_input(4);
    assert!(!host.send_input(4, key("x")), "pane 4 was disarmed");
    assert!(host.send_input(3, key("s")), "pane 3 is still armed");
    // A main-session action result: the key queued before it is out.
    let rename = host.rename_tab(5, "synced".into());
    let r = action_result(&rx);
    assert_eq!((r.id, r.ok), (rename, true));

    let show = host.show_on_desktop(3);
    assert_eq!(show, rename + 1);
    let r = action_result(&rx);
    assert_eq!((r.id, r.ok, r.message), (show, true, None));

    host.disarm_all_input();
    assert!(!host.send_input(3, key("x")), "every pane was disarmed");

    host.disconnect();
    wait_for(&rx, "Closed", |s| {
        matches!(s, Seen::State(HostState::Closed)).then_some(())
    });

    assert_eq!(script.connections.load(Ordering::SeqCst), 1, "one SSH connection");
    let channels: Vec<Vec<&str>> = script
        .channels
        .lock()
        .iter()
        .map(|c| c.lock().clone())
        .collect();
    assert_eq!(channels.len(), 2, "the main channel and one side channel");
    assert_eq!(
        channels[0]
            .iter()
            .filter(|n| !matches!(**n, "GetCodecVersion" | "ListPanes" | "Ping"))
            .copied()
            .collect::<Vec<_>>(),
        [
            "SetClientId",
            "SendKeyDown",
            "SendMouseEvent",
            "SendKeyDown",
            "SpawnV2",
            "SendKeyDown",
            "TabTitleChanged"
        ]
    );
    assert_eq!(channels[1], ["GetCodecVersion", "SetFocusedPane"]);

    let trace = std::fs::read_to_string(&trace_path).unwrap();
    let _ = std::fs::remove_file(&trace_path);
    let side_header = trace
        .lines()
        .position(|l| l.starts_with("# session start ") && l.contains(" side=show-on-desktop "))
        .expect("a side session header");
    let side: Vec<&str> = trace
        .lines()
        .filter(|l| l.ends_with(" session=side"))
        .collect();
    assert_eq!(side.len(), 2, "{trace}");
    assert!(side[0].contains(" pdu=GetCodecVersion class=read "), "{trace}");
    assert!(side[1].contains(" pdu=SetFocusedPane class=action "), "{trace}");
    assert!(
        trace.lines().position(|l| l == side[0]).unwrap() > side_header,
        "the header comes first"
    );
    let main_non_read: Vec<&str> = trace
        .lines()
        .filter(|l| !l.starts_with('#') && !l.ends_with(" session=side"))
        .filter(|l| !l.ends_with(" class=read"))
        .map(|l| l.split(' ').nth(2).unwrap())
        .collect();
    assert_eq!(
        main_non_read,
        [
            "pdu=SetClientId",
            "pdu=SendKeyDown",
            "pdu=SendMouseEvent",
            "pdu=SendKeyDown",
            "pdu=SpawnV2",
            "pdu=SendKeyDown",
            "pdu=TabTitleChanged"
        ]
    );
}
