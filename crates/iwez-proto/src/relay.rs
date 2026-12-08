//! Relay protocol types and framing (DESIGN §11.2). No relay is built; these types fix the
//! wire format a relay transport and `iwezd` would share.
//!
//! Framing: `len:u32le | kind:u8 | payload`, where `len` counts `kind` plus `payload`.
//!
//! | kind | payload |
//! |---|---|
//! | 1 [`KIND_JSON`] | a [`ClientMsg`] or [`ServerMsg`] as a JSON object tagged by `"t"` |
//! | 2 [`KIND_FRAME`] | `PaneFrame` v3 bytes |
//! | 3 [`KIND_DEFLATE`] | raw DEFLATE (RFC 1951) of one inner `kind:u8 payload` (kind 1 or 2) |
//! | 4 [`KIND_DEFLATE_STREAM`] | one sync-flushed chunk of a per-connection raw DEFLATE stream holding one inner `kind:u8 payload` |
//!
//! Unknown JSON fields are ignored; `proto` bumps only on an incompatible change and
//! `features` lists optional capabilities.
//!
//! These types do not yet carry everything `iwez-mux` gives the phone's core on Path A: no
//! [`ClientMsg`] clears a pane's marks (`mark_seen`, §4.7) or asks for a resync (§4.6), and no
//! [`ServerMsg`] reports that a restarted mux dropped every mark (`MarksDropped`, §4.7) or
//! carries a host warning such as undecodable-frame skips (§4.3). A relay is built only when a
//! §3.5 trigger fires; that build adds these messages behind a `features` entry or a `proto`
//! bump, since a peer rejects a message type it does not know.

use crate::model::{Alert, Link, Lod, Palette, PaneActivity, Workspace};
use serde::{Deserialize, Serialize};
use std::io::{self, Read, Write};

pub const RELAY_PROTO_VERSION: u32 = 2;
pub const RELAY_MIN_PROTO_VERSION: u32 = 2;
/// First bytes `iwezd serve` writes, so the phone can skip anything shell startup files print.
pub const RELAY_MAGIC: &[u8] = b"IWEZ1\n";

pub const KIND_JSON: u8 = 1;
pub const KIND_FRAME: u8 = 2;
pub const KIND_DEFLATE: u8 = 3;
pub const KIND_DEFLATE_STREAM: u8 = 4;

/// Largest accepted `len` (kind byte plus payload).
pub const MAX_MESSAGE_LEN: usize = 16 << 20;

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Compression {
    None,
    /// Per-message raw DEFLATE (kind 3).
    Deflate,
    /// Streaming raw DEFLATE (kind 4).
    DeflateStream,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Modifier {
    Ctrl,
    Alt,
    Shift,
    Super,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Key {
    /// A single character or a named key (`Enter`, `Escape`, `Tab`, `Backspace`, `Delete`,
    /// `Up`, `Down`, `Left`, `Right`, `Home`, `End`, `PageUp`, `PageDown`, `F1`..`F12`).
    pub key: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mods: Vec<Modifier>,
}

/// Phone → iwezd.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum ClientMsg {
    Hello {
        proto: u32,
        client: String,
        compression: Compression,
        /// Requests an input-capable session.
        input: bool,
    },
    Subscribe {
        pane: u64,
        lod: Lod,
        max_hz: f32,
    },
    Unsubscribe {
        pane: u64,
    },
    AlertsSince {
        cursor: u64,
        epoch: u64,
    },
    Keys {
        pane: u64,
        keys: Vec<Key>,
    },
    Paste {
        pane: u64,
        text: String,
    },
    Text {
        pane: u64,
        text: String,
    },
    /// Requests `count` rows ending just before stable row `before_row`.
    Scrollback {
        pane: u64,
        before_row: i64,
        count: u16,
    },
    Ping {
        id: u64,
    },
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct WatcherStatus {
    pub alive: bool,
    /// Unix time in milliseconds of the watcher's last journal event.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_event_ts: Option<u64>,
}

/// An alert as stored in the host journal; `seq` is the phone's resume cursor.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct AlertRecord {
    pub seq: u64,
    pub alert: Alert,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    Codec,
    Proto,
    Usage,
    MuxUnavailable,
    ReadOnly,
    Mux,
    MuxClosed,
    UnknownMessage,
    BadKey,
    NoPane,
}

/// iwezd → phone.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum ServerMsg {
    Hello {
        proto: u32,
        min_proto: u32,
        iwezd: String,
        host: String,
        wezterm: String,
        codec: u32,
        features: Vec<String>,
        /// Highest alert `seq` in the journal (0 = none).
        alerts_head: u64,
        /// Journal epoch; a cursor from another epoch is void.
        epoch: u64,
        watcher: WatcherStatus,
    },
    Model {
        generation: u64,
        workspaces: Vec<Workspace>,
    },
    PaneStatus {
        pane: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        activity: Option<PaneActivity>,
    },
    Palette {
        pane: u64,
        palette: Palette,
    },
    /// The §5 link side table (`id → url`) for `pane`, sent before the first frame whose runs use
    /// those ids; the relay form of Path A's `Event::Links`.
    Links {
        pane: u64,
        links: Vec<Link>,
    },
    Alert(AlertRecord),
    Alerts {
        items: Vec<AlertRecord>,
        head: u64,
        epoch: u64,
    },
    PaneGone {
        pane: u64,
    },
    Pong {
        id: u64,
    },
    Error {
        code: ErrorCode,
        message: String,
    },
}

/// One message after framing, before any decompression.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Message {
    pub kind: u8,
    pub payload: Vec<u8>,
}

fn invalid(why: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, why.into())
}

/// Writes `len:u32le | kind:u8 | payload`. Returns the bytes written.
pub fn write_message<W: Write>(w: &mut W, kind: u8, payload: &[u8]) -> io::Result<usize> {
    let len = payload.len() + 1;
    if len > MAX_MESSAGE_LEN {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("message of {len} bytes exceeds {MAX_MESSAGE_LEN}"),
        ));
    }
    w.write_all(&(len as u32).to_le_bytes())?;
    w.write_all(&[kind])?;
    w.write_all(payload)?;
    Ok(len + 4)
}

/// Reads one framed message. `Ok(None)` on a clean EOF at a message boundary; an EOF inside
/// a message is `UnexpectedEof`.
pub fn read_message<R: Read>(r: &mut R) -> io::Result<Option<Message>> {
    let mut len = [0u8; 4];
    let mut filled = 0;
    while filled < len.len() {
        match r.read(&mut len[filled..]) {
            Ok(0) if filled == 0 => return Ok(None),
            Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
            Ok(n) => filled += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    let len = u32::from_le_bytes(len) as usize;
    if len == 0 || len > MAX_MESSAGE_LEN {
        return Err(invalid(format!("bad message length {len}")));
    }
    let mut kind = [0u8; 1];
    r.read_exact(&mut kind)?;
    let mut payload = vec![0u8; len - 1];
    r.read_exact(&mut payload)?;
    Ok(Some(Message {
        kind: kind[0],
        payload,
    }))
}

fn check_inner(kind: u8) -> io::Result<()> {
    match kind {
        KIND_JSON | KIND_FRAME => Ok(()),
        other => Err(invalid(format!("compressed message holds kind {other}"))),
    }
}

/// Builds a kind-3 payload: raw DEFLATE of `kind:u8 payload`.
pub fn deflate_message(kind: u8, payload: &[u8]) -> io::Result<Vec<u8>> {
    check_inner(kind)?;
    let mut enc = flate2::write::DeflateEncoder::new(
        Vec::with_capacity(payload.len() / 2 + 16),
        flate2::Compression::new(3),
    );
    enc.write_all(&[kind])?;
    enc.write_all(payload)?;
    enc.finish()
}

/// Opens a kind-3 payload into its inner message.
pub fn inflate_message(payload: &[u8]) -> io::Result<Message> {
    let mut out = Vec::with_capacity(payload.len() * 4);
    flate2::read::DeflateDecoder::new(payload)
        .take(MAX_MESSAGE_LEN as u64 + 1)
        .read_to_end(&mut out)?;
    split_inner(out)
}

fn split_inner(mut out: Vec<u8>) -> io::Result<Message> {
    if out.is_empty() {
        return Err(invalid("empty compressed message"));
    }
    if out.len() > MAX_MESSAGE_LEN {
        return Err(invalid("compressed message expands beyond the size limit"));
    }
    let kind = out[0];
    check_inner(kind)?;
    out.remove(0);
    Ok(Message { kind, payload: out })
}

/// Sender side of a kind-4 stream: one per connection, compression context carried across
/// messages.
pub struct StreamDeflate {
    compress: flate2::Compress,
}

impl Default for StreamDeflate {
    fn default() -> Self {
        StreamDeflate {
            compress: flate2::Compress::new(flate2::Compression::new(3), false),
        }
    }
}

impl StreamDeflate {
    /// Builds the kind-4 payload for one inner message, ending in a sync flush.
    pub fn chunk(&mut self, kind: u8, payload: &[u8]) -> io::Result<Vec<u8>> {
        check_inner(kind)?;
        let mut input = Vec::with_capacity(payload.len() + 1);
        input.push(kind);
        input.extend_from_slice(payload);
        let mut out = Vec::with_capacity(input.len() / 2 + 64);
        let mut consumed = 0usize;
        loop {
            if out.capacity() - out.len() < 64 {
                out.reserve(out.capacity().max(4096));
            }
            let before = self.compress.total_in();
            self.compress
                .compress_vec(&input[consumed..], &mut out, flate2::FlushCompress::Sync)
                .map_err(io::Error::other)?;
            consumed += (self.compress.total_in() - before) as usize;
            // The sync flush is complete once all input is consumed with output space left over.
            if consumed == input.len() && out.len() < out.capacity() {
                return Ok(out);
            }
        }
    }
}

/// Receiver side of a kind-4 stream.
pub struct StreamInflate {
    decompress: flate2::Decompress,
}

impl Default for StreamInflate {
    fn default() -> Self {
        StreamInflate {
            decompress: flate2::Decompress::new(false),
        }
    }
}

impl StreamInflate {
    /// Opens one kind-4 payload into its inner message.
    pub fn inflate(&mut self, chunk: &[u8]) -> io::Result<Message> {
        let mut out = Vec::with_capacity(chunk.len() * 4 + 64);
        let mut consumed = 0usize;
        loop {
            if out.capacity() - out.len() < 256 {
                out.reserve(out.capacity().max(4096));
            }
            let before_in = self.decompress.total_in();
            let before_out = out.len();
            self.decompress
                .decompress_vec(&chunk[consumed..], &mut out, flate2::FlushDecompress::Sync)
                .map_err(|e| invalid(e.to_string()))?;
            consumed += (self.decompress.total_in() - before_in) as usize;
            if consumed < chunk.len()
                && self.decompress.total_in() == before_in
                && out.len() == before_out
            {
                return Err(invalid(
                    "deflate stream stalled (data after the end of the stream)",
                ));
            }
            if out.len() > MAX_MESSAGE_LEN {
                return Err(invalid("compressed message expands beyond the size limit"));
            }
            if consumed == chunk.len() && out.len() < out.capacity() {
                return split_inner(out);
            }
        }
    }
}
