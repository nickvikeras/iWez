//! `MuxClient::run_session` against a scripted in-process mux over a byte pipe: handshake,
//! resync, subscriptions, backpressure with a stalled consumer, close and EOF.

mod common;

use codec::*;
use common::next_request;
use iwez_mux::iwez_proto as p;
use iwez_mux::{ClientConfig, Event, MuxClient, SessionEnd, CODEC_VERSION, FIRST_SERIAL};
use mux::renderable::{RenderableDimensions, StableCursorPosition};
use mux::tab::{PaneEntry, PaneNode};
use parking_lot::Mutex;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream, ReadHalf, WriteHalf};
use wezterm_term::{Line, TerminalSize};

const PANE: usize = 0;

fn entry() -> PaneEntry {
    PaneEntry {
        window_id: 0,
        tab_id: 0,
        pane_id: PANE,
        title: "shell".into(),
        size: TerminalSize {
            rows: 2,
            cols: 20,
            pixel_width: 0,
            pixel_height: 0,
            dpi: 0,
        },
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

fn render_push(title: &str, lines: Vec<(isize, Line)>) -> Pdu {
    Pdu::GetPaneRenderChangesResponse(GetPaneRenderChangesResponse {
        pane_id: PANE,
        mouse_grabbed: false,
        cursor_position: StableCursorPosition {
            y: 1,
            ..Default::default()
        },
        dimensions: RenderableDimensions {
            cols: 20,
            viewport_rows: 2,
            ..Default::default()
        },
        dirty_lines: vec![],
        title: title.into(),
        working_dir: None,
        bonus_lines: lines.into(),
        input_serial: None,
        seqno: 0,
    })
}

fn line(text: &str) -> Line {
    Line::from_text(text, &Default::default(), 0, None)
}

/// A scripted mux: answers the read requests the way `sessionhandler.rs` does. The tab title is
/// `tab <n>` for the n-th `ListPanes` of the connection, so every answer is a new model.
async fn fake_mux(
    mut r: ReadHalf<DuplexStream>,
    w: Arc<tokio::sync::Mutex<WriteHalf<DuplexStream>>>,
    codec_vers: usize,
) {
    let mut buf = Vec::new();
    let mut lists = 0;
    loop {
        let req = match next_request(&mut buf) {
            Some(req) => req,
            None => {
                let mut chunk = [0u8; 4096];
                match r.read(&mut chunk).await {
                    Ok(0) | Err(_) => return,
                    Ok(n) => buf.extend_from_slice(&chunk[..n]),
                }
                continue;
            }
        };
        let mut out = vec![];
        let mut send = |pdu: Pdu, serial: u64| pdu.encode(&mut out, serial).unwrap();
        match req.pdu {
            Pdu::GetCodecVersion(_) => send(
                Pdu::GetCodecVersionResponse(GetCodecVersionResponse {
                    codec_vers,
                    version_string: "fake".into(),
                    executable_path: "/fake".into(),
                    config_file_path: None,
                }),
                req.serial,
            ),
            Pdu::ListPanes(_) => {
                lists += 1;
                send(
                    Pdu::ListPanesResponse(ListPanesResponse {
                        tabs: vec![PaneNode::Leaf(entry())],
                        tab_titles: vec![format!("tab {lists}")],
                        window_titles: Default::default(),
                    }),
                    req.serial,
                )
            }
            Pdu::GetPaneRenderChanges(_) => {
                send(
                    render_push("shell", vec![(0, line("hello")), (1, line("$ "))]),
                    0,
                );
                send(
                    Pdu::SetPalette(SetPalette {
                        pane_id: PANE,
                        palette: Default::default(),
                    }),
                    0,
                );
                send(
                    Pdu::LivenessResponse(LivenessResponse {
                        pane_id: PANE,
                        is_alive: true,
                    }),
                    req.serial,
                );
            }
            Pdu::GetLines(g) => send(
                Pdu::GetLinesResponse(GetLinesResponse {
                    pane_id: g.pane_id,
                    lines: g
                        .lines
                        .iter()
                        .flat_map(|r| r.clone())
                        .map(|row| (row, line("x")))
                        .collect::<Vec<_>>()
                        .into(),
                }),
                req.serial,
            ),
            Pdu::Ping(_) => send(Pdu::Pong(Pong {}), req.serial),
            other => panic!("the client sent a PDU outside the read allowlist: {other:?}"),
        }
        if w.lock().await.write_all(&out).await.is_err() {
            return;
        }
    }
}

struct Rig {
    client: Arc<MuxClient>,
    trace: Arc<Mutex<Vec<String>>>,
    to_client: Arc<tokio::sync::Mutex<WriteHalf<DuplexStream>>>,
    session: tokio::task::JoinHandle<SessionEnd>,
}

fn rig(codec_vers: usize, pipe_bytes: usize) -> Rig {
    let trace = Arc::new(Mutex::new(Vec::new()));
    let sink = Arc::clone(&trace);
    let client = MuxClient::new(ClientConfig {
        pdu_trace: Some(Arc::new(move |l: &str| sink.lock().push(l.to_string()))),
        ..Default::default()
    });
    let (client_end, mux_end) = tokio::io::duplex(pipe_bytes);
    let (mr, mw) = tokio::io::split(mux_end);
    let to_client = Arc::new(tokio::sync::Mutex::new(mw));
    tokio::spawn(fake_mux(mr, Arc::clone(&to_client), codec_vers));
    let (cr, cw) = tokio::io::split(client_end);
    let c = Arc::clone(&client);
    let session = tokio::spawn(async move { c.run_session(cr, cw).await });
    Rig {
        client,
        trace,
        to_client,
        session,
    }
}

async fn next(client: &MuxClient) -> Event {
    tokio::time::timeout(Duration::from_secs(10), client.next_event())
        .await
        .expect("event within 10 s")
}

async fn next_matching(client: &MuxClient, want: impl Fn(&Event) -> bool) -> (Event, Vec<Event>) {
    let mut before = vec![];
    loop {
        let e = next(client).await;
        if want(&e) {
            return (e, before);
        }
        before.push(e);
    }
}

fn assert_read_only_trace(trace: &[String]) {
    assert!(!trace.is_empty());
    for l in trace {
        let fields: Vec<&str> = l.split(' ').collect();
        assert_eq!(fields.len(), 4, "{l}");
        let serial: u64 = fields[1].strip_prefix("serial=").unwrap().parse().unwrap();
        assert!(serial >= FIRST_SERIAL, "{l}");
        let pdu = fields[2].strip_prefix("pdu=").unwrap();
        assert!(
            [
                "GetCodecVersion",
                "ListPanes",
                "GetLines",
                "GetPaneRenderChanges",
                "GetPaneRenderableDimensions",
                "GetImageCell",
                "Ping"
            ]
            .contains(&pdu),
            "{l}"
        );
        assert_eq!(fields[3], "class=read", "{l}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn handshake_model_subscription_and_close() {
    let rig = rig(CODEC_VERSION, 64 * 1024);
    let c = &rig.client;
    assert!(
        matches!(next(c).await, Event::Handshake { codec, .. } if codec as usize == CODEC_VERSION)
    );
    let Event::Model {
        generation: 1,
        workspaces,
    } = next(c).await
    else {
        panic!("model second")
    };
    assert_eq!(workspaces[0].name, "default");

    c.subscribe(PANE as u64, p::Lod::Full, 30.0);
    let (frame, before) = next_matching(c, |e| matches!(e, Event::Frame { .. })).await;
    assert!(
        before.iter().any(|e| matches!(e, Event::Palette { .. })),
        "palette before the first FULL frame: {before:?}"
    );
    let Event::Frame { bytes, .. } = frame else {
        unreachable!()
    };
    let f = p::PaneFrame::decode(&bytes).unwrap();
    assert_eq!(f.flags, p::FRAME_FULL);
    assert_eq!(
        f.rows_data
            .iter()
            .map(|r| r.text.as_str())
            .collect::<Vec<_>>(),
        ["hello", "$"]
    );

    c.probe(7);
    let (reply, _) = next_matching(c, |e| matches!(e, Event::ProbeReply { .. })).await;
    assert!(matches!(reply, Event::ProbeReply { id: 7, .. }));

    c.close();
    let end = tokio::time::timeout(Duration::from_secs(10), rig.session)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(end, SessionEnd::Closed);
    assert_read_only_trace(&rig.trace.lock());
    assert!(c.stats().frames_out >= 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn codec_mismatch_is_typed_and_publishes_no_model() {
    let rig = rig(CODEC_VERSION + 1, 64 * 1024);
    let end = tokio::time::timeout(Duration::from_secs(10), rig.session)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        end,
        SessionEnd::CodecMismatch {
            server_version: CODEC_VERSION as u32 + 1
        }
    );
    let events: Vec<Event> = std::iter::from_fn(|| rig.client.try_next_event()).collect();
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, Event::Model { .. } | Event::Handshake { .. })),
        "{events:?}"
    );
}

/// The tab title and generation of a Model event.
fn model_tab(e: &Event) -> Option<(u64, String)> {
    match e {
        Event::Model {
            generation,
            workspaces,
        } => Some((*generation, workspaces[0].tabs[0].title.clone())),
        _ => None,
    }
}

fn list_panes_sent(trace: &[String]) -> usize {
    trace
        .iter()
        .filter(|l| l.contains(" pdu=ListPanes "))
        .count()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn resync_and_resync_trigger_pushes_send_list_panes_and_publish_new_generations() {
    let rig = rig(CODEC_VERSION, 64 * 1024);
    let c = &rig.client;
    let (first, _) = next_matching(c, |e| matches!(e, Event::Model { .. })).await;
    assert_eq!(model_tab(&first), Some((1, "tab 1".into())));
    assert_eq!(list_panes_sent(&rig.trace.lock()), 1);

    // An explicit resync (the embedder's foreground path, §4.6).
    c.resync();
    let (second, _) = next_matching(c, |e| matches!(e, Event::Model { .. })).await;
    assert_eq!(model_tab(&second), Some((2, "tab 2".into())));
    assert_eq!(list_panes_sent(&rig.trace.lock()), 2);

    // A §4.4 resync trigger pushed by the mux.
    let mut push = vec![];
    Pdu::TabTitleChanged(TabTitleChanged {
        tab_id: 0,
        title: "renamed".into(),
    })
    .encode(&mut push, 0)
    .unwrap();
    rig.to_client.lock().await.write_all(&push).await.unwrap();
    let (third, _) = next_matching(c, |e| matches!(e, Event::Model { .. })).await;
    assert_eq!(model_tab(&third), Some((3, "tab 3".into())));
    assert_eq!(list_panes_sent(&rig.trace.lock()), 3);

    c.close();
    let end = tokio::time::timeout(Duration::from_secs(10), rig.session)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(end, SessionEnd::Closed);
    assert_read_only_trace(&rig.trace.lock());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stalled_consumer_never_stalls_the_reader_and_outputs_stay_bounded() {
    // A small pipe: if the reader stopped draining, the flood below could not be written.
    let rig = rig(CODEC_VERSION, 16 * 1024);
    let c = &rig.client;
    assert!(matches!(next(c).await, Event::Handshake { .. }));
    let pushes = 20_000;
    let mut flood = vec![];
    for i in 0..pushes {
        render_push(&format!("title {i}"), vec![(1, line(&format!("line {i}")))])
            .encode(&mut flood, 0)
            .unwrap();
        if i % 100 == 0 {
            Pdu::NotifyAlert(NotifyAlert {
                pane_id: PANE,
                alert: wezterm_term::Alert::Bell,
            })
            .encode(&mut flood, 0)
            .unwrap();
        }
    }
    // Nobody calls next_event() while the flood is written.
    tokio::time::timeout(Duration::from_secs(60), async {
        rig.to_client.lock().await.write_all(&flood).await.unwrap()
    })
    .await
    .expect("the reader keeps draining the stream");
    tokio::time::timeout(Duration::from_secs(30), async {
        while c.stats().pdus_in < pushes + pushes / 100 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("every pushed frame was read");
    tokio::time::sleep(Duration::from_millis(200)).await;

    let events: Vec<Event> = std::iter::from_fn(|| c.try_next_event()).collect();
    assert!(
        events.len() < 200,
        "outbox is bounded, got {} events",
        events.len()
    );
    let titles: Vec<&Event> = events
        .iter()
        .filter(|e| matches!(e, Event::Title { .. }))
        .collect();
    assert!(titles.len() <= 1, "titles coalesce: {titles:?}");
    assert!(!rig.session.is_finished(), "the session is still live");
    rig.client.close();
    assert_eq!(rig.session.await.unwrap(), SessionEnd::Closed);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn peer_eof_ends_the_session_and_queued_events_remain() {
    let rig = rig(CODEC_VERSION, 64 * 1024);
    let c = &rig.client;
    let (_, _) = next_matching(c, |e| matches!(e, Event::Model { .. })).await;
    // Subscribed during the first session, so the second session must re-issue it.
    c.subscribe(PANE as u64, p::Lod::Thumb, 5.0);
    // A bell the consumer has not taken yet, then EOF: the pipe delivers them in this order.
    {
        let mut w = rig.to_client.lock().await;
        let mut bell = vec![];
        Pdu::NotifyAlert(NotifyAlert {
            pane_id: PANE,
            alert: wezterm_term::Alert::Bell,
        })
        .encode(&mut bell, 0)
        .unwrap();
        w.write_all(&bell).await.unwrap();
        w.shutdown().await.unwrap();
    }
    let end = tokio::time::timeout(Duration::from_secs(10), rig.session)
        .await
        .unwrap()
        .unwrap();
    assert!(matches!(end, SessionEnd::Eof(_)), "{end:?}");
    let queued: Vec<Event> = std::iter::from_fn(|| c.try_next_event()).collect();
    assert!(
        queued
            .iter()
            .any(|e| matches!(e, Event::Alert(a) if a.pane == PANE as u64)),
        "the bell queued before EOF is still delivered after the session ended: {queued:?}"
    );

    let (client_end, mux_end) = tokio::io::duplex(64 * 1024);
    let (mr, mw) = tokio::io::split(mux_end);
    tokio::spawn(fake_mux(
        mr,
        Arc::new(tokio::sync::Mutex::new(mw)),
        CODEC_VERSION,
    ));
    let (cr, cw) = tokio::io::split(client_end);
    let c2 = Arc::clone(c);
    let session = tokio::spawn(async move { c2.run_session(cr, cw).await });
    let (frame, before) = next_matching(c, |e| matches!(e, Event::Frame { .. })).await;
    assert!(before.iter().any(|e| matches!(e, Event::Handshake { .. })));
    let Event::Frame { bytes, .. } = frame else {
        unreachable!()
    };
    assert_eq!(
        p::PaneFrame::decode(&bytes).unwrap().flags,
        p::FRAME_FULL | p::FRAME_TEXT_ONLY
    );
    c.close();
    assert_eq!(session.await.unwrap(), SessionEnd::Closed);
}

// The current-thread runtime runs the session only while the test awaits, so nothing of the
// session runs between the unsubscribe and the subscribe below.
#[tokio::test(flavor = "current_thread")]
async fn unsubscribe_and_subscribe_back_to_back_restart_with_palette_and_full() {
    let rig = rig(CODEC_VERSION, 64 * 1024);
    let c = &rig.client;
    let (_, _) = next_matching(c, |e| matches!(e, Event::Model { .. })).await;
    c.subscribe(PANE as u64, p::Lod::Full, 30.0);
    let (_, before) = next_matching(c, |e| matches!(e, Event::Frame { .. })).await;
    assert!(before.iter().any(|e| matches!(e, Event::Palette { .. })));

    c.unsubscribe(PANE as u64);
    c.subscribe(PANE as u64, p::Lod::Full, 30.0);
    // Ingest samples arrive every second, so bound the whole wait, not each event.
    let (frame, before) = tokio::time::timeout(
        Duration::from_secs(10),
        next_matching(c, |e| matches!(e, Event::Frame { .. })),
    )
    .await
    .expect("a frame within 10 s of the resubscribe");
    assert!(
        before.iter().any(|e| matches!(e, Event::Palette { .. })),
        "palette before the restarted subscription's first frame: {before:?}"
    );
    let Event::Frame { bytes, .. } = frame else {
        unreachable!()
    };
    assert_eq!(p::PaneFrame::decode(&bytes).unwrap().flags, p::FRAME_FULL);
    c.close();
    assert_eq!(rig.session.await.unwrap(), SessionEnd::Closed);
}
