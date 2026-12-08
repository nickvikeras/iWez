use iwez_proto::golden::valid_cases;
use iwez_proto::relay::*;
use iwez_proto::{Alert, AlertKind, Link, Lod, PaneFrame, Progress};
use std::io;

fn sample_server_msgs() -> Vec<ServerMsg> {
    vec![
        ServerMsg::Hello {
            proto: RELAY_PROTO_VERSION,
            min_proto: RELAY_MIN_PROTO_VERSION,
            iwezd: "0.1.0".into(),
            host: "devhost".into(),
            wezterm: "20260917-114457-b09b56c2".into(),
            codec: 45,
            features: vec!["frames".into()],
            alerts_head: 12,
            epoch: 3,
            watcher: WatcherStatus {
                alive: true,
                last_event_ts: Some(1_790_000_000_000),
            },
        },
        ServerMsg::Alert(AlertRecord {
            seq: 12,
            alert: Alert {
                pane: 4,
                ts_ms: 1_790_000_000_123,
                kind: AlertKind::Notification {
                    title: None,
                    body: "done ✅".into(),
                },
            },
        }),
        ServerMsg::Alerts {
            items: vec![AlertRecord {
                seq: 11,
                alert: Alert {
                    pane: 2,
                    ts_ms: 1,
                    kind: AlertKind::Progress(Progress::Percent(40)),
                },
            }],
            head: 12,
            epoch: 3,
        },
        ServerMsg::Links {
            pane: 4,
            links: vec![Link {
                id: 1,
                url: "https://example.com/a?b=c".into(),
            }],
        },
        ServerMsg::Error {
            code: ErrorCode::MuxUnavailable,
            message: "no mux".into(),
        },
    ]
}

#[test]
fn framing_round_trips_every_kind_in_order() {
    let frame = valid_cases().remove(0).frame.encode();
    let json = serde_json::to_vec(&sample_server_msgs()[0]).unwrap();
    let mut stream = StreamDeflate::default();
    let mut wire = Vec::new();
    let mut written = 0;
    written += write_message(&mut wire, KIND_JSON, &json).unwrap();
    written += write_message(&mut wire, KIND_FRAME, &frame).unwrap();
    written += write_message(
        &mut wire,
        KIND_DEFLATE,
        &deflate_message(KIND_FRAME, &frame).unwrap(),
    )
    .unwrap();
    written += write_message(
        &mut wire,
        KIND_DEFLATE_STREAM,
        &stream.chunk(KIND_JSON, &json).unwrap(),
    )
    .unwrap();
    written += write_message(
        &mut wire,
        KIND_DEFLATE_STREAM,
        &stream.chunk(KIND_FRAME, &frame).unwrap(),
    )
    .unwrap();
    written += write_message(&mut wire, KIND_FRAME, &[]).unwrap();
    assert_eq!(written, wire.len());
    assert_eq!(
        &wire[..4],
        &((json.len() + 1) as u32).to_le_bytes(),
        "len counts kind + payload"
    );
    assert_eq!(wire[4], KIND_JSON);

    let mut r = &wire[..];
    let mut inflate = StreamInflate::default();
    let m = read_message(&mut r).unwrap().unwrap();
    assert_eq!(
        m,
        Message {
            kind: KIND_JSON,
            payload: json.clone()
        }
    );
    let m = read_message(&mut r).unwrap().unwrap();
    assert_eq!(
        m,
        Message {
            kind: KIND_FRAME,
            payload: frame.clone()
        }
    );
    let m = read_message(&mut r).unwrap().unwrap();
    assert_eq!(m.kind, KIND_DEFLATE);
    assert_eq!(
        inflate_message(&m.payload).unwrap(),
        Message {
            kind: KIND_FRAME,
            payload: frame.clone()
        }
    );
    let m = read_message(&mut r).unwrap().unwrap();
    assert_eq!(m.kind, KIND_DEFLATE_STREAM);
    assert_eq!(
        inflate.inflate(&m.payload).unwrap(),
        Message {
            kind: KIND_JSON,
            payload: json.clone()
        }
    );
    let m = read_message(&mut r).unwrap().unwrap();
    let inner = inflate.inflate(&m.payload).unwrap();
    assert_eq!(
        inner,
        Message {
            kind: KIND_FRAME,
            payload: frame.clone()
        }
    );
    assert!(PaneFrame::decode(&inner.payload).is_ok());
    assert_eq!(
        read_message(&mut r).unwrap().unwrap(),
        Message {
            kind: KIND_FRAME,
            payload: Vec::new()
        }
    );
    assert!(
        read_message(&mut r).unwrap().is_none(),
        "clean EOF at a boundary"
    );
}

#[test]
fn stream_chunks_depend_on_earlier_context() {
    let frame = valid_cases().remove(0).frame.encode();
    let mut stream = StreamDeflate::default();
    let first = stream.chunk(KIND_FRAME, &frame).unwrap();
    let second = stream.chunk(KIND_FRAME, &frame).unwrap();
    assert!(
        second.len() * 3 < first.len(),
        "repeat {} vs first {}",
        second.len(),
        first.len()
    );
    // A fresh receiver cannot open the second chunk without the first.
    let mut fresh = StreamInflate::default();
    assert!(fresh
        .inflate(&second)
        .map(|m| m.payload != frame)
        .unwrap_or(true));
}

#[test]
fn read_message_rejects_bad_framing() {
    let mut wire = Vec::new();
    write_message(&mut wire, KIND_JSON, b"{}").unwrap();
    for cut in [2, 5, wire.len() - 1] {
        let err = read_message(&mut &wire[..cut]).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::UnexpectedEof, "cut at {cut}");
    }
    let err = read_message(&mut &0u32.to_le_bytes()[..]).unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    let too_big = ((MAX_MESSAGE_LEN + 1) as u32).to_le_bytes();
    assert_eq!(
        read_message(&mut &too_big[..]).unwrap_err().kind(),
        io::ErrorKind::InvalidData
    );
}

#[test]
fn compressed_messages_cannot_nest() {
    assert!(deflate_message(KIND_DEFLATE, b"x").is_err());
    let nested = {
        use std::io::Write;
        let mut enc =
            flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
        enc.write_all(&[KIND_DEFLATE_STREAM, 1, 2, 3]).unwrap();
        enc.finish().unwrap()
    };
    assert_eq!(
        inflate_message(&nested).unwrap_err().kind(),
        io::ErrorKind::InvalidData
    );
    assert!(inflate_message(b"not deflate at all").is_err());
}

#[test]
fn control_messages_use_the_t_tag_and_snake_case() {
    let sub = ClientMsg::Subscribe {
        pane: 7,
        lod: Lod::Thumb,
        max_hz: 1.0,
    };
    let v = serde_json::to_value(&sub).unwrap();
    assert_eq!(
        v,
        serde_json::json!({"t": "subscribe", "pane": 7, "lod": "thumb", "max_hz": 1.0})
    );
    let hello: ClientMsg =
        serde_json::from_str(r#"{"t":"hello","proto":2,"client":"iwez","compression":"deflate_stream","input":false,"future":1}"#).unwrap();
    assert_eq!(
        hello,
        ClientMsg::Hello {
            proto: 2,
            client: "iwez".into(),
            compression: Compression::DeflateStream,
            input: false
        }
    );
    let err = serde_json::to_value(ServerMsg::Error {
        code: ErrorCode::UnknownMessage,
        message: "?".into(),
    })
    .unwrap();
    assert_eq!(err["code"], "unknown_message");
    for msg in sample_server_msgs() {
        let text = serde_json::to_string(&msg).unwrap();
        assert_eq!(
            serde_json::from_str::<ServerMsg>(&text).unwrap(),
            msg,
            "{text}"
        );
    }
}

#[test]
fn links_message_carries_the_link_side_table() {
    let msg = ServerMsg::Links {
        pane: 9,
        links: vec![
            Link {
                id: 1,
                url: "https://wezterm.org/".into(),
            },
            Link {
                id: 65535,
                url: "file:///tmp/ünïcode path".into(),
            },
        ],
    };
    let v = serde_json::to_value(&msg).unwrap();
    assert_eq!(
        v,
        serde_json::json!({"t": "links", "pane": 9, "links": [
            {"id": 1, "url": "https://wezterm.org/"},
            {"id": 65535, "url": "file:///tmp/ünïcode path"}
        ]})
    );
    assert_eq!(serde_json::from_value::<ServerMsg>(v).unwrap(), msg);
    let empty: ServerMsg = serde_json::from_str(r#"{"t":"links","pane":2,"links":[]}"#).unwrap();
    assert_eq!(
        empty,
        ServerMsg::Links {
            pane: 2,
            links: vec![]
        }
    );
}
