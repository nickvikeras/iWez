//! The socket reader and the coalescing inbox between it and the session (DESIGN §4.4).
//!
//! The reader never waits for the session: it always drains the stream, splits frames itself,
//! and hands them over through [`Inbox`], which it only locks briefly.
//!
//! - Render pushes (serial-0 `GetPaneRenderChangesResponse`) are decoded HeadOnly for panes
//!   nobody watches and fully for watched panes (or for every pane in `DecodeAll`), then
//!   coalesced: the inbox keeps the latest push per pane and notes that earlier ones were lost.
//! - `GetImageCellResponse`s are decoded through mirror types ([`crate::frames::ImageCellReply`]).
//! - Every other PDU goes through a bounded FIFO. If it overflows, the session ends with
//!   `FellBehind`: closing is better than to stop reading (the mux queue is unbounded, F9).
//! - A frame whose payload does not decode is skipped by its length; if it answered a request,
//!   the session fails that request.
//!
//! Each frame gets a wire sequence number, so the session can process pushes and other PDUs in
//! the order they arrived and never let an older reply overwrite newer lines.

use crate::frames::{
    decode_head, decode_image_reply, FrameBuffer, ImageCellReply, RenderHead,
    IDENT_IMAGE_CELL_RESPONSE, IDENT_RENDER_CHANGES_RESPONSE,
};
use crate::{DropMode, Stats};
use codec::{DecodedPdu, GetPaneRenderChangesResponse, Pdu};
use parking_lot::Mutex;
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::ops::Range;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::sync::Notify;

/// Non-push PDUs the session may lag behind by before it is closed.
pub(crate) const QUEUE_CAP: usize = 4096;
const READ_CHUNK: usize = 64 * 1024;
/// Dirty scrollback ranges kept per coalesced push before they are merged into one span.
const MAX_DIRTY_RANGES: usize = 16;

/// Which panes the reader decodes in full.
#[derive(Debug)]
pub(crate) struct Filter {
    pub mode: DropMode,
    pub watched: HashSet<u64>,
}

pub(crate) enum PushData {
    Full(Box<GetPaneRenderChangesResponse>),
    Head(RenderHead),
}

/// The latest push of one pane, plus what coalescing folded into it.
pub(crate) struct PushSlot {
    pub data: PushData,
    /// Earlier pushes of this pane were replaced before the session saw them.
    pub coalesced: bool,
    /// Highest cursor row and `physical_top` over the coalesced pushes (§4.7 new output).
    pub max_cursor_row: i64,
    pub max_top: i64,
    /// Rows the replaced pushes changed: their `dirty_lines` (scrollback rows) and their
    /// changed viewport rows (bonus lines, or the whole viewport of a head-only push).
    pub lost_dirty: Vec<Range<i64>>,
}

impl PushData {
    pub fn cursor_row_and_top(&self) -> (i64, i64) {
        match self {
            PushData::Full(r) => (r.cursor_position.y as i64, r.dimensions.physical_top as i64),
            PushData::Head(h) => (h.cursor_position.y as i64, h.dimensions.physical_top as i64),
        }
    }

    /// Viewport rows the push changed: its bonus lines, or its whole viewport when it was
    /// decoded head-only (bonus lines are not read).
    fn into_changed_viewport_rows(self) -> Vec<Range<i64>> {
        match self {
            PushData::Full(r) => {
                let mut rows: Vec<Range<i64>> = Vec::new();
                for (row, _) in r.bonus_lines.extract_data().0 {
                    let row = row as i64;
                    match rows.last_mut() {
                        Some(last) if last.end == row => last.end += 1,
                        _ => rows.push(row..row + 1),
                    }
                }
                rows
            }
            PushData::Head(h) => {
                let top = h.dimensions.physical_top as i64;
                vec![top..top.saturating_add(h.dimensions.viewport_rows as i64)]
            }
        }
    }

    fn dirty_lines(&self) -> &[Range<isize>] {
        match self {
            PushData::Full(r) => &r.dirty_lines,
            PushData::Head(h) => &h.dirty_lines,
        }
    }
}

pub(crate) enum Incoming {
    /// Boxed: some PDUs (a `SetPalette` carries 264 colors) are kilobytes inline.
    Pdu(Box<DecodedPdu>),
    /// A frame whose payload did not decode.
    Skipped {
        serial: u64,
        ident: u64,
    },
    Push {
        pane: u64,
        slot: PushSlot,
    },
    /// The reply to a `GetImageCell`.
    Image {
        serial: u64,
        reply: Box<ImageCellReply>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ReaderEnd {
    Eof(String),
    FellBehind(String),
    Protocol(String),
}

#[derive(Default)]
struct InboxState {
    queue: VecDeque<(u64, Incoming)>,
    pushes: HashMap<u64, (u64, PushSlot)>,
    next_seq: u64,
    ended: Option<ReaderEnd>,
    skipped: BTreeMap<u64, u64>,
    pane_bytes: HashMap<u64, u64>,
}

pub(crate) struct Inbox {
    state: Mutex<InboxState>,
    pub ready: Notify,
    cap: usize,
}

fn merge_ranges(dst: &mut Vec<Range<i64>>, src: impl IntoIterator<Item = Range<i64>>) {
    dst.extend(src);
    if dst.len() > MAX_DIRTY_RANGES {
        let start = dst.iter().map(|r| r.start).min().unwrap_or(0);
        let end = dst.iter().map(|r| r.end).max().unwrap_or(0);
        dst.clear();
        dst.push(start..end);
    }
}

impl Inbox {
    pub fn new(cap: usize) -> Inbox {
        Inbox {
            state: Mutex::new(InboxState::default()),
            ready: Notify::new(),
            cap,
        }
    }

    /// Queues a non-push item; returns false if the queue overflowed (the session has ended).
    pub fn put(&self, item: Incoming) -> bool {
        let ok = {
            let mut s = self.state.lock();
            if s.queue.len() >= self.cap {
                s.ended = Some(ReaderEnd::FellBehind(format!(
                    "{} mux messages waiting for the session (limit {})",
                    s.queue.len(),
                    self.cap
                )));
                false
            } else {
                let seq = s.next_seq;
                s.next_seq += 1;
                s.queue.push_back((seq, item));
                true
            }
        };
        self.ready.notify_one();
        ok
    }

    /// Stores a render push, replacing an undelivered push of the same pane.
    pub fn put_push(&self, pane: u64, data: PushData, frame_len: usize) {
        {
            let mut s = self.state.lock();
            *s.pane_bytes.entry(pane).or_default() += frame_len as u64;
            let seq = s.next_seq;
            s.next_seq += 1;
            let (cursor_row, top) = data.cursor_row_and_top();
            let slot = match s.pushes.remove(&pane) {
                Some((_, old)) => {
                    let PushSlot {
                        data: old_data,
                        max_cursor_row,
                        max_top,
                        mut lost_dirty,
                        ..
                    } = old;
                    let mut lost = old_data
                        .dirty_lines()
                        .iter()
                        .map(|r| r.start as i64..r.end as i64)
                        .collect::<Vec<_>>();
                    lost.extend(old_data.into_changed_viewport_rows());
                    merge_ranges(&mut lost_dirty, lost);
                    PushSlot {
                        data,
                        coalesced: true,
                        max_cursor_row: max_cursor_row.max(cursor_row),
                        max_top: max_top.max(top),
                        lost_dirty,
                    }
                }
                None => PushSlot {
                    data,
                    coalesced: false,
                    max_cursor_row: cursor_row,
                    max_top: top,
                    lost_dirty: vec![],
                },
            };
            s.pushes.insert(pane, (seq, slot));
        }
        self.ready.notify_one();
    }

    pub fn count_skip(&self, ident: u64) {
        *self.state.lock().skipped.entry(ident).or_default() += 1;
    }

    pub fn end(&self, why: ReaderEnd) {
        self.state.lock().ended = Some(why);
        self.ready.notify_one();
    }

    /// Moves everything received so far into `out`, in wire order; with `include_pushes`
    /// false, render pushes stay here and keep coalescing. Returns why the reader ended, once
    /// everything before the end has been drained.
    pub fn drain(&self, out: &mut Vec<(u64, Incoming)>, include_pushes: bool) -> Option<ReaderEnd> {
        let mut s = self.state.lock();
        let start = out.len();
        out.extend(s.queue.drain(..));
        if include_pushes {
            out.extend(
                s.pushes
                    .drain()
                    .map(|(pane, (seq, slot))| (seq, Incoming::Push { pane, slot })),
            );
        }
        out[start..].sort_unstable_by_key(|(seq, _)| *seq);
        s.ended.clone()
    }

    /// Per-ident counts of skipped frames since the last call.
    pub fn take_skips(&self) -> BTreeMap<u64, u64> {
        std::mem::take(&mut self.state.lock().skipped)
    }

    /// Render push bytes per pane since the last call.
    pub fn take_pane_bytes(&self) -> HashMap<u64, u64> {
        std::mem::take(&mut self.state.lock().pane_bytes)
    }
}

enum Decoded {
    /// `lines_failed`: a watched pane's push whose lines did not decode, delivered head-only.
    Push {
        pane: u64,
        data: PushData,
        lines_failed: bool,
    },
    Pdu(Box<DecodedPdu>),
    Image(Box<ImageCellReply>),
    Skipped,
}

/// Decodes one whole frame, honouring the drop mode (§4.4 early drop).
fn decode_frame(
    frame: &[u8],
    payload: &[u8],
    serial: u64,
    ident: u64,
    compressed: bool,
    filter: &Mutex<Filter>,
    stats: &Stats,
) -> Decoded {
    if ident == IDENT_RENDER_CHANGES_RESPONSE && serial == 0 {
        let head = match filter.lock().mode {
            DropMode::DecodeAll => None,
            DropMode::HeadOnly => match decode_head(payload, compressed) {
                Ok(h) => Some(h),
                Err(_) => return Decoded::Skipped,
            },
        };
        let watched = head
            .as_ref()
            .is_none_or(|h| filter.lock().watched.contains(&(h.pane_id as u64)));
        if watched {
            if let Ok(DecodedPdu {
                pdu: Pdu::GetPaneRenderChangesResponse(r),
                ..
            }) = Pdu::decode(frame)
            {
                stats.pushes_full.fetch_add(1, Ordering::Relaxed);
                return Decoded::Push {
                    pane: r.pane_id as u64,
                    data: PushData::Full(Box::new(r)),
                    lines_failed: false,
                };
            }
        }
        // Unwatched, or a watched push whose lines did not decode: the head still carries the
        // title, cursor and dimensions.
        let head = match head {
            Some(h) => h,
            None => match decode_head(payload, compressed) {
                Ok(h) => h,
                Err(_) => return Decoded::Skipped,
            },
        };
        stats.pushes_head.fetch_add(1, Ordering::Relaxed);
        return Decoded::Push {
            pane: head.pane_id as u64,
            data: PushData::Head(head),
            lines_failed: watched,
        };
    }
    if ident == IDENT_IMAGE_CELL_RESPONSE && serial != 0 {
        return match decode_image_reply(payload, compressed) {
            Ok(reply) => Decoded::Image(Box::new(reply)),
            Err(_) => Decoded::Skipped,
        };
    }
    match Pdu::decode(frame) {
        Ok(DecodedPdu {
            pdu: Pdu::Invalid { .. },
            ..
        })
        | Err(_) => Decoded::Skipped,
        Ok(d) => Decoded::Pdu(Box::new(d)),
    }
}

/// Reads the codec stream until EOF, an I/O error, a framing error or an inbox overflow.
pub(crate) async fn reader_task<R: AsyncRead + Unpin>(
    mut r: R,
    inbox: Arc<Inbox>,
    filter: Arc<Mutex<Filter>>,
    stats: Arc<Stats>,
) {
    let mut buf = FrameBuffer::with_capacity(READ_CHUNK);
    loop {
        loop {
            let (header, frame) = match buf.next_frame() {
                Ok(Some(f)) => f,
                Ok(None) => break,
                Err(e) => return inbox.end(ReaderEnd::Protocol(e.to_string())),
            };
            stats
                .bytes_in
                .fetch_add(header.total_len as u64, Ordering::Relaxed);
            stats.pdus_in.fetch_add(1, Ordering::Relaxed);
            if header.oversized {
                // An image reply too large to hold: its bytes are being discarded, and the
                // request fails like one whose reply does not decode.
                stats.skipped_frames.fetch_add(1, Ordering::Relaxed);
                inbox.count_skip(header.ident);
                if !inbox.put(Incoming::Skipped {
                    serial: header.serial,
                    ident: header.ident,
                }) {
                    stats.fell_behind.fetch_add(1, Ordering::Relaxed);
                    return;
                }
                continue;
            }
            let payload = &frame[header.header_len..];
            let delivered = match decode_frame(
                frame,
                payload,
                header.serial,
                header.ident,
                header.compressed,
                &filter,
                &stats,
            ) {
                Decoded::Push {
                    pane,
                    data,
                    lines_failed,
                } => {
                    if lines_failed {
                        stats.skipped_frames.fetch_add(1, Ordering::Relaxed);
                        inbox.count_skip(header.ident);
                    }
                    inbox.put_push(pane, data, frame.len());
                    true
                }
                Decoded::Pdu(d) => inbox.put(Incoming::Pdu(d)),
                Decoded::Image(reply) => inbox.put(Incoming::Image {
                    serial: header.serial,
                    reply,
                }),
                Decoded::Skipped => {
                    stats.skipped_frames.fetch_add(1, Ordering::Relaxed);
                    inbox.count_skip(header.ident);
                    header.serial == 0
                        || inbox.put(Incoming::Skipped {
                            serial: header.serial,
                            ident: header.ident,
                        })
                }
            };
            if !delivered {
                stats.fell_behind.fetch_add(1, Ordering::Relaxed);
                return;
            }
        }
        match r.read_buf(buf.space(READ_CHUNK)).await {
            Ok(0) => return inbox.end(ReaderEnd::Eof("mux closed the stream".into())),
            Ok(n) => {
                stats.bytes_read.fetch_add(n as u64, Ordering::Relaxed);
            }
            Err(e) => return inbox.end(ReaderEnd::Eof(format!("reading from mux: {e}"))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use codec::{GetLinesResponse, NotifyAlert, Pdu};
    use mux::renderable::{RenderableDimensions, StableCursorPosition};

    pub(crate) fn render_push(pane: usize, cursor_row: isize, top: isize, title: &str) -> Pdu {
        Pdu::GetPaneRenderChangesResponse(GetPaneRenderChangesResponse {
            pane_id: pane,
            mouse_grabbed: false,
            cursor_position: StableCursorPosition {
                y: cursor_row,
                ..Default::default()
            },
            dimensions: RenderableDimensions {
                cols: 80,
                viewport_rows: 24,
                physical_top: top,
                ..Default::default()
            },
            dirty_lines: vec![0..1],
            title: title.to_string(),
            working_dir: None,
            bonus_lines: Default::default(),
            input_serial: None,
            seqno: 0,
        })
    }

    fn encode(pdu: &Pdu, serial: u64) -> Vec<u8> {
        let mut out = vec![];
        pdu.encode(&mut out, serial).unwrap();
        out
    }

    fn filter(mode: DropMode, watched: &[u64]) -> Arc<Mutex<Filter>> {
        Arc::new(Mutex::new(Filter {
            mode,
            watched: watched.iter().copied().collect(),
        }))
    }

    async fn run(
        stream: Vec<u8>,
        filter: Arc<Mutex<Filter>>,
        cap: usize,
    ) -> (
        Vec<(u64, Incoming)>,
        Option<ReaderEnd>,
        Arc<Inbox>,
        Arc<Stats>,
    ) {
        let inbox = Arc::new(Inbox::new(cap));
        let stats = Arc::new(Stats::default());
        reader_task(&stream[..], Arc::clone(&inbox), filter, Arc::clone(&stats)).await;
        let mut out = vec![];
        let end = inbox.drain(&mut out, true);
        (out, end, inbox, stats)
    }

    /// A frame with a valid header whose payload is not a valid encoding of its ident.
    fn garbage_frame(serial: u64, ident: u64) -> Vec<u8> {
        let payload = [0xffu8; 6];
        let len = 1 + 1 + payload.len();
        assert!(serial < 128 && ident < 128);
        let mut f = vec![len as u8, serial as u8, ident as u8];
        f.extend_from_slice(&payload);
        f
    }

    #[tokio::test]
    async fn undecodable_frames_are_skipped_by_length_and_counted() {
        let mut stream = garbage_frame(101, 23);
        stream.extend(garbage_frame(0, 99));
        stream.extend(encode(&Pdu::Pong(codec::Pong {}), 102));
        let (items, end, inbox, stats) = run(stream, filter(DropMode::HeadOnly, &[]), 16).await;
        assert_eq!(end, Some(ReaderEnd::Eof("mux closed the stream".into())));
        assert_eq!(items.len(), 2, "the serial-0 skip needs no session action");
        assert!(matches!(
            items[0].1,
            Incoming::Skipped {
                serial: 101,
                ident: 23
            }
        ));
        assert!(matches!(&items[1].1, Incoming::Pdu(d) if d.serial == 102));
        assert_eq!(inbox.take_skips(), BTreeMap::from([(23, 1), (99, 1)]));
        assert_eq!(stats.skipped_frames.load(Ordering::Relaxed), 2);
    }

    #[tokio::test]
    async fn pushes_coalesce_per_pane_and_keep_wire_order() {
        let mut first = render_push(1, 10, 0, "a");
        let Pdu::GetPaneRenderChangesResponse(r) = &mut first else {
            unreachable!()
        };
        let line = || wezterm_term::Line::from_text("x", &Default::default(), 0, None);
        r.bonus_lines = vec![(5isize, line()), (6, line()), (9, line())].into();
        let mut stream = encode(&first, 0);
        stream.extend(encode(
            &Pdu::GetLinesResponse(GetLinesResponse {
                pane_id: 1,
                lines: Default::default(),
            }),
            100,
        ));
        stream.extend(encode(&render_push(1, 12, 3, "b"), 0));
        stream.extend(encode(&render_push(1, 11, 2, "c"), 0));
        stream.extend(encode(&render_push(2, 1, 0, "x"), 0));
        let (items, _, inbox, stats) = run(stream, filter(DropMode::HeadOnly, &[1]), 16).await;
        assert_eq!(items.len(), 3);
        assert!(
            matches!(items[0].1, Incoming::Pdu(_)),
            "the reply precedes the surviving push of pane 1"
        );
        let Incoming::Push { pane: 1, slot } = &items[1].1 else {
            panic!()
        };
        assert!(slot.coalesced);
        assert_eq!((slot.max_cursor_row, slot.max_top), (12, 3));
        // Each replaced push leaves its dirty rows and the viewport rows it changed (its bonus
        // lines: rows 5, 6 and 9 in the first, none in the second).
        assert_eq!(slot.lost_dirty, vec![0..1, 5..7, 9..10, 0..1]);
        let PushData::Full(r) = &slot.data else {
            panic!("watched pane decodes fully")
        };
        assert_eq!(r.title, "c");
        let Incoming::Push { pane: 2, slot } = &items[2].1 else {
            panic!()
        };
        assert!(!slot.coalesced);
        assert!(
            matches!(&slot.data, PushData::Head(h) if h.title == "x"),
            "unwatched pane is head-only"
        );
        assert_eq!(stats.pushes_full.load(Ordering::Relaxed), 3);
        assert_eq!(stats.pushes_head.load(Ordering::Relaxed), 1);
        let bytes = inbox.take_pane_bytes();
        assert!(bytes[&1] > bytes[&2]);
    }

    #[tokio::test]
    async fn decode_all_decodes_unwatched_panes_fully() {
        let stream = encode(&render_push(4, 1, 0, "t"), 0);
        let (items, ..) = run(stream, filter(DropMode::DecodeAll, &[]), 16).await;
        let Incoming::Push { slot, .. } = &items[0].1 else {
            panic!()
        };
        assert!(matches!(slot.data, PushData::Full(_)));
    }

    #[tokio::test]
    async fn queue_overflow_ends_with_fell_behind_but_pushes_never_overflow() {
        let mut stream = vec![];
        for _ in 0..50 {
            stream.extend(encode(&render_push(1, 1, 0, "t"), 0));
        }
        for _ in 0..5 {
            stream.extend(encode(
                &Pdu::NotifyAlert(NotifyAlert {
                    pane_id: 1,
                    alert: wezterm_term::Alert::Bell,
                }),
                0,
            ));
        }
        let (items, end, _, stats) = run(stream, filter(DropMode::HeadOnly, &[]), 4).await;
        assert!(matches!(end, Some(ReaderEnd::FellBehind(_))), "{end:?}");
        assert_eq!(items.len(), 5, "one coalesced push + 4 queued alerts");
        assert_eq!(stats.fell_behind.load(Ordering::Relaxed), 1);
    }

    #[tokio::test]
    async fn framing_errors_end_the_reader() {
        let (_, end, ..) = run(vec![1, 0, 0], filter(DropMode::HeadOnly, &[]), 4).await;
        assert!(matches!(end, Some(ReaderEnd::Protocol(_))));
    }

    #[tokio::test]
    async fn head_only_matches_full_decode_head_fields() {
        let pdu = render_push(9, 1234, 1200, "title ⠋");
        let bytes = encode(&pdu, 0);
        let h = crate::frames::parse_header(&bytes).unwrap().unwrap();
        let head = decode_head(&bytes[h.header_len..], h.compressed).unwrap();
        let Pdu::GetPaneRenderChangesResponse(full) = pdu else {
            unreachable!()
        };
        assert_eq!(head.pane_id, full.pane_id);
        assert_eq!(head.cursor_position, full.cursor_position);
        assert_eq!(head.dimensions, full.dimensions);
        assert_eq!(head.title, full.title);
    }
}
