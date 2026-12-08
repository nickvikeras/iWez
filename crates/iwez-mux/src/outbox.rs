//! Bounded, ordered outputs to the embedder (DESIGN §4.4 backpressure, §4.8 ordering).
//!
//! The session never waits for the consumer: it pushes into this outbox, which keeps a bounded
//! amount of state however slowly `next_event()` is called.
//!
//! - State that only needs its latest value (model, titles, activity snapshots, ingest samples)
//!   is coalesced: an update replaces the undelivered value and moves it to the back of the
//!   queue, so it is never delivered before an event that was queued earlier.
//! - Live frames are coalesced per subscription with [`p::PaneFrame::absorb`] and also move to
//!   the back, which keeps them after the palette and links queued for them.
//! - A palette update replaces an undelivered palette in place and new links merge into
//!   undelivered links in place: both stay ahead of every frame queued after them.
//! - Alerts, open-URL requests, warnings, probe replies, action results, images and scrollback
//!   replies are rings that drop their oldest entry when full; drops are reported as warnings.
//! - A session's handshake discards undelivered per-subscription events of earlier sessions
//!   (the new session re-sends the palette and a FULL frame) and older handshakes, so it
//!   precedes everything the new session produces.

use crate::Event;
use iwez_proto as p;
use std::collections::{HashMap, VecDeque};

pub(crate) const ALERT_RING: usize = 64;
pub(crate) const WARNING_RING: usize = 32;
pub(crate) const PROBE_RING: usize = 16;
/// Each action is one user gesture, so this ring fills only when the embedder stops draining.
pub(crate) const ACTION_RING: usize = 64;
/// Each request comes from one command a user typed, so this ring fills only when the embedder
/// stops draining or a pane floods the user var.
pub(crate) const OPEN_URL_RING: usize = 8;
/// Images are large (up to `images::MAX_IMAGE_BYTES` each) and the client asks again for one it
/// still needs, so few wait.
pub(crate) const IMAGE_RING: usize = 4;
pub(crate) const SCROLLBACK_PER_PANE: usize = 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Key {
    Handshake(u64),
    Model,
    Title(u64),
    Activity(u64),
    Alert(u64),
    OpenUrl(u64),
    Palette(u64),
    Links(u64),
    Frame(u64),
    Image(u64),
    Scrollback { pane: u64, id: u64 },
    PaneGone(u64),
    Warning(u64),
    Ingest,
    Probe(u64),
    ActionResult(u64),
    MarksDropped,
}

impl Key {
    /// Entries that belong to one session's subscription of `pane`.
    fn subscription_pane(&self) -> Option<u64> {
        match *self {
            Key::Palette(p) | Key::Links(p) | Key::Frame(p) | Key::Scrollback { pane: p, .. } => {
                Some(p)
            }
            _ => None,
        }
    }
}

enum Payload {
    Event(Event),
    /// Encoded when delivered, so absorbed frames are encoded once.
    Frame(p::PaneFrame),
}

/// One delivered event, with the encoded size when it is a frame.
pub(crate) struct Delivered {
    pub event: Event,
    pub frame_bytes: Option<usize>,
}

#[derive(Default)]
pub(crate) struct Outbox {
    order: VecDeque<(u64, Key)>,
    live: HashMap<Key, (u64, Payload)>,
    next_seq: u64,
    next_id: u64,
    alerts: VecDeque<Key>,
    open_urls: VecDeque<Key>,
    warnings: VecDeque<Key>,
    probes: VecDeque<Key>,
    action_results: VecDeque<Key>,
    images: VecDeque<Key>,
    scrollback: HashMap<u64, VecDeque<Key>>,
    dropped_warnings: u64,
}

impl Outbox {
    #[cfg(test)]
    pub fn is_empty(&self) -> bool {
        self.live.is_empty()
    }

    fn append(&mut self, key: Key, payload: Payload) {
        let seq = self.next_seq;
        self.next_seq += 1;
        self.order.push_back((seq, key));
        self.live.insert(key, (seq, payload));
        // Coalescing leaves stale markers behind in `order`; drop them once they dominate.
        if self.order.len() > 2 * self.live.len() + 64 {
            let live = &self.live;
            self.order
                .retain(|(seq, key)| live.get(key).is_some_and(|(s, _)| s == seq));
        }
    }

    fn remove(&mut self, key: &Key) -> Option<Payload> {
        self.live.remove(key).map(|(_, payload)| payload)
    }

    fn next_id(&mut self) -> u64 {
        self.next_id += 1;
        self.next_id
    }

    /// First event of a session.
    pub fn handshake(&mut self, event: Event) {
        let stale: Vec<Key> = self
            .live
            .keys()
            .filter(|k| matches!(k, Key::Handshake(_)) || k.subscription_pane().is_some())
            .copied()
            .collect();
        for key in stale {
            self.remove(&key);
        }
        self.scrollback.clear();
        let id = self.next_id();
        self.append(Key::Handshake(id), Payload::Event(event));
    }

    fn latest(&mut self, key: Key, event: Event) {
        self.remove(&key);
        self.append(key, Payload::Event(event));
    }

    pub fn model(&mut self, generation: u64, workspaces: Vec<p::Workspace>) {
        self.latest(
            Key::Model,
            Event::Model {
                generation,
                workspaces,
            },
        );
    }

    pub fn title(&mut self, pane: u64, title: String) {
        self.latest(Key::Title(pane), Event::Title { pane, title });
    }

    pub fn activity(&mut self, activity: p::PaneActivity) {
        self.latest(Key::Activity(activity.pane), Event::Activity(activity));
    }

    pub fn ingest(&mut self, sample: p::IngestSample) {
        self.latest(Key::Ingest, Event::Ingest(sample));
    }

    /// All marks were dropped: undelivered activity snapshots are obsolete.
    pub fn marks_dropped(&mut self) {
        let stale: Vec<Key> = self
            .live
            .keys()
            .filter(|k| matches!(k, Key::Activity(_)))
            .copied()
            .collect();
        for key in stale {
            self.remove(&key);
        }
        self.latest(Key::MarksDropped, Event::MarksDropped);
    }

    pub fn pane_gone(&mut self, pane: u64) {
        self.purge_subscription(pane);
        self.remove(&Key::Title(pane));
        self.remove(&Key::Activity(pane));
        if !self.live.contains_key(&Key::PaneGone(pane)) {
            self.append(
                Key::PaneGone(pane),
                Payload::Event(Event::PaneGone { pane }),
            );
        }
    }

    /// Drops undelivered frames, scrollback replies, palette and links of `pane`.
    pub fn purge_subscription(&mut self, pane: u64) {
        for key in [Key::Palette(pane), Key::Links(pane), Key::Frame(pane)] {
            self.remove(&key);
        }
        if let Some(keys) = self.scrollback.remove(&pane) {
            for key in keys {
                self.remove(&key);
            }
        }
    }

    pub fn palette(&mut self, pane: u64, palette: p::Palette) {
        match self.live.get_mut(&Key::Palette(pane)) {
            Some((_, payload)) => *payload = Payload::Event(Event::Palette { pane, palette }),
            None => self.append(
                Key::Palette(pane),
                Payload::Event(Event::Palette { pane, palette }),
            ),
        }
    }

    pub fn links(&mut self, pane: u64, links: Vec<p::Link>) {
        if links.is_empty() {
            return;
        }
        match self.live.get_mut(&Key::Links(pane)) {
            Some((_, Payload::Event(Event::Links { links: queued, .. }))) => queued.extend(links),
            _ => self.append(
                Key::Links(pane),
                Payload::Event(Event::Links { pane, links }),
            ),
        }
    }

    /// A live frame of a subscription; merges into the undelivered one.
    pub fn frame(&mut self, frame: p::PaneFrame) {
        debug_assert_eq!(frame.flags & p::FRAME_SCROLLBACK, 0);
        let key = Key::Frame(frame.pane);
        let merged = match self.remove(&key) {
            Some(Payload::Frame(mut older)) => {
                older.absorb(frame);
                older
            }
            _ => frame,
        };
        self.append(key, Payload::Frame(merged));
    }

    /// A scrollback reply; returns false if the pane's ring was full and dropped its oldest.
    pub fn scrollback(&mut self, frame: p::PaneFrame) -> bool {
        let pane = frame.pane;
        let id = self.next_id();
        let key = Key::Scrollback { pane, id };
        let ring = self.scrollback.entry(pane).or_default();
        ring.push_back(key);
        let dropped = if ring.len() > SCROLLBACK_PER_PANE {
            ring.pop_front()
        } else {
            None
        };
        if let Some(old) = dropped {
            self.remove(&old);
        }
        self.append(key, Payload::Frame(frame));
        if dropped.is_some() {
            self.warning(format!("pane {pane}: scrollback reply dropped (more than {SCROLLBACK_PER_PANE} undelivered)"));
        }
        dropped.is_none()
    }

    fn ring_push(
        &mut self,
        which: fn(&mut Outbox) -> &mut VecDeque<Key>,
        cap: usize,
        key: Key,
        event: Event,
    ) -> bool {
        let ring = which(self);
        ring.push_back(key);
        let dropped = if ring.len() > cap {
            ring.pop_front()
        } else {
            None
        };
        if let Some(old) = dropped {
            self.remove(&old);
        }
        self.append(key, Payload::Event(event));
        dropped.is_some()
    }

    pub fn alert(&mut self, alert: p::Alert) {
        let key = Key::Alert(self.next_id());
        if self.ring_push(|o| &mut o.alerts, ALERT_RING, key, Event::Alert(alert)) {
            self.warning(format!(
                "alert ring full ({ALERT_RING}): dropped the oldest alert"
            ));
        }
    }

    pub fn open_url(&mut self, request: p::OpenUrl) {
        let key = Key::OpenUrl(self.next_id());
        if self.ring_push(|o| &mut o.open_urls, OPEN_URL_RING, key, Event::OpenUrl(request)) {
            self.warning(format!(
                "open-URL requests full ({OPEN_URL_RING}): dropped the oldest"
            ));
        }
    }

    pub fn warning(&mut self, message: String) {
        let key = Key::Warning(self.next_id());
        if self.ring_push(
            |o| &mut o.warnings,
            WARNING_RING,
            key,
            Event::Warning(message),
        ) {
            self.dropped_warnings += 1;
        }
    }

    pub fn probe_reply(&mut self, id: u64, rtt_ms: f64) {
        let key = Key::Probe(self.next_id());
        if self.ring_push(
            |o| &mut o.probes,
            PROBE_RING,
            key,
            Event::ProbeReply { id, rtt_ms },
        ) {
            self.warning(format!(
                "probe replies full ({PROBE_RING}): dropped the oldest"
            ));
        }
    }

    /// The reply to action `id` (§7.10), in order with everything else.
    pub fn action_result(&mut self, id: u64, result: Result<crate::ActionOutcome, String>) {
        let key = Key::ActionResult(self.next_id());
        if self.ring_push(
            |o| &mut o.action_results,
            ACTION_RING,
            key,
            Event::ActionResult { id, result },
        ) {
            self.warning(format!(
                "action results full ({ACTION_RING}): dropped the oldest"
            ));
        }
    }

    /// Image data for `pane`, in order with everything else.
    pub fn image(&mut self, pane: u64, image: p::Image) {
        let key = Key::Image(self.next_id());
        if self.ring_push(|o| &mut o.images, IMAGE_RING, key, Event::Image { pane, image }) {
            self.warning(format!(
                "images full ({IMAGE_RING} undelivered): dropped the oldest"
            ));
        }
    }

    pub fn pop(&mut self) -> Option<Delivered> {
        while let Some((seq, key)) = self.order.pop_front() {
            if !self.live.get(&key).is_some_and(|(s, _)| *s == seq) {
                continue;
            }
            let Some(payload) = self.remove(&key) else {
                continue;
            };
            let ring = match key {
                Key::Alert(_) => Some(&mut self.alerts),
                Key::OpenUrl(_) => Some(&mut self.open_urls),
                Key::Warning(_) => Some(&mut self.warnings),
                Key::Probe(_) => Some(&mut self.probes),
                Key::ActionResult(_) => Some(&mut self.action_results),
                Key::Image(_) => Some(&mut self.images),
                Key::Scrollback { pane, .. } => self.scrollback.get_mut(&pane),
                _ => None,
            };
            if let Some(ring) = ring {
                if let Some(pos) = ring.iter().position(|k| *k == key) {
                    ring.remove(pos);
                }
            }
            return Some(match payload {
                Payload::Frame(frame) => {
                    let bytes = frame.encode();
                    Delivered {
                        frame_bytes: Some(bytes.len()),
                        event: Event::Frame {
                            pane: frame.pane,
                            bytes,
                        },
                    }
                }
                Payload::Event(Event::Warning(message)) if self.dropped_warnings > 0 => {
                    let n = std::mem::take(&mut self.dropped_warnings);
                    Delivered {
                        event: Event::Warning(format!("{message} ({n} earlier warnings dropped)")),
                        frame_bytes: None,
                    }
                }
                Payload::Event(event) => Delivered {
                    event,
                    frame_bytes: None,
                },
            });
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(crate) fn frame(pane: u64, seq: u32, flags: u8, rows: &[i64]) -> p::PaneFrame {
        p::PaneFrame {
            pane,
            seq,
            // Rows in these fixtures carry text only.
            flags: flags | p::FRAME_TEXT_ONLY,
            cols: 10,
            rows: 4,
            top: 0,
            cursor_x: 0,
            cursor_row: 0,
            cursor_visible: true,
            cursor_shape: 0,
            mode_bits: 0,
            layout_epoch: 0,
            scrollback_top: 0,
            input_serial: 0,
            invalidations: vec![],
            rows_data: rows
                .iter()
                .map(|&row| p::Row {
                    row,
                    bits: 0,
                    text: format!("r{row}"),
                    runs: vec![],
                    images: vec![],
                })
                .collect(),
        }
    }

    fn palette(fg: u32) -> p::Palette {
        p::Palette {
            fg,
            bg: 0,
            cursor_fg: 0,
            cursor_bg: 0,
            cursor_border: 0,
            selection_fg: 0,
            selection_bg: 0,
            colors: vec![0; 256],
        }
    }

    fn drain(o: &mut Outbox) -> Vec<Event> {
        std::iter::from_fn(|| o.pop().map(|d| d.event)).collect()
    }

    fn handshake() -> Event {
        Event::Handshake {
            codec: 45,
            version: "v".into(),
        }
    }

    #[test]
    fn frames_coalesce_to_one_per_subscription_after_palette_and_links() {
        let mut o = Outbox::default();
        o.palette(1, palette(1));
        o.frame(frame(1, 1, p::FRAME_FULL, &[0, 1, 2, 3]));
        o.links(
            1,
            vec![p::Link {
                id: 1,
                url: "https://x".into(),
            }],
        );
        o.frame(frame(1, 2, 0, &[1]));
        o.frame(frame(1, 3, 0, &[2]));
        let events = drain(&mut o);
        assert_eq!(events.len(), 3, "{events:?}");
        assert!(matches!(events[0], Event::Palette { pane: 1, .. }));
        assert!(matches!(events[1], Event::Links { pane: 1, .. }));
        let Event::Frame { bytes, .. } = &events[2] else {
            panic!("{events:?}")
        };
        let f = p::PaneFrame::decode(bytes).unwrap();
        assert_eq!(f.seq, 3);
        assert_ne!(f.flags & p::FRAME_FULL, 0, "the merged frame keeps FULL");
        assert_eq!(f.rows_data.len(), 4);
    }

    #[test]
    fn palette_update_stays_before_the_first_full_frame() {
        let mut o = Outbox::default();
        o.palette(7, palette(1));
        o.frame(frame(7, 1, p::FRAME_FULL, &[0]));
        o.palette(7, palette(2));
        let events = drain(&mut o);
        let Event::Palette { palette: pal, .. } = &events[0] else {
            panic!("{events:?}")
        };
        assert_eq!(pal.fg, 2);
        assert!(matches!(events[1], Event::Frame { pane: 7, .. }));
    }

    #[test]
    fn latest_state_moves_behind_earlier_events() {
        let mut o = Outbox::default();
        o.model(1, vec![]);
        o.title(5, "a".into());
        o.model(2, vec![]);
        o.title(5, "b".into());
        let events = drain(&mut o);
        assert_eq!(events.len(), 2);
        assert!(matches!(events[0], Event::Model { generation: 2, .. }));
        assert_eq!(
            events[1],
            Event::Title {
                pane: 5,
                title: "b".into()
            }
        );
    }

    #[test]
    fn handshake_discards_old_subscription_events_and_comes_first() {
        let mut o = Outbox::default();
        o.handshake(handshake());
        o.palette(1, palette(1));
        o.frame(frame(1, 1, p::FRAME_FULL, &[0]));
        o.model(1, vec![]);
        o.handshake(Event::Handshake {
            codec: 45,
            version: "second".into(),
        });
        o.model(2, vec![]);
        o.palette(1, palette(2));
        let events = drain(&mut o);
        assert_eq!(events.len(), 3, "{events:?}");
        assert_eq!(
            events[0],
            Event::Handshake {
                codec: 45,
                version: "second".into()
            }
        );
        assert!(matches!(events[1], Event::Model { generation: 2, .. }));
        assert!(matches!(events[2], Event::Palette { .. }));
    }

    #[test]
    fn alert_ring_drops_oldest_and_reports_it() {
        let mut o = Outbox::default();
        for i in 0..(ALERT_RING as u64 + 3) {
            o.alert(p::Alert {
                pane: 1,
                ts_ms: i,
                kind: p::AlertKind::Bell,
            });
        }
        let events = drain(&mut o);
        let alerts: Vec<u64> = events
            .iter()
            .filter_map(|e| {
                if let Event::Alert(a) = e {
                    Some(a.ts_ms)
                } else {
                    None
                }
            })
            .collect();
        assert_eq!(alerts.len(), ALERT_RING);
        assert_eq!(alerts[0], 3);
        assert!(events
            .iter()
            .any(|e| matches!(e, Event::Warning(w) if w.contains("alert ring full"))));
    }

    #[test]
    fn warnings_are_bounded_and_count_drops() {
        let mut o = Outbox::default();
        for i in 0..(WARNING_RING + 5) {
            o.warning(format!("w{i}"));
        }
        let events = drain(&mut o);
        assert_eq!(events.len(), WARNING_RING);
        assert_eq!(
            events[0],
            Event::Warning("w5 (5 earlier warnings dropped)".into())
        );
    }

    #[test]
    fn scrollback_replies_never_merge_with_live_frames_and_are_bounded() {
        let mut o = Outbox::default();
        o.frame(frame(2, 1, p::FRAME_FULL, &[0]));
        for i in 0..(SCROLLBACK_PER_PANE as u32 + 1) {
            o.scrollback(frame(2, 10 + i, p::FRAME_SCROLLBACK, &[-(i as i64) - 1]));
        }
        o.frame(frame(2, 2, 0, &[1]));
        let events = drain(&mut o);
        let flags: Vec<u8> = events
            .iter()
            .filter_map(|e| {
                if let Event::Frame { bytes, .. } = e {
                    Some(p::PaneFrame::decode(bytes).unwrap().flags)
                } else {
                    None
                }
            })
            .collect();
        assert_eq!(
            flags
                .iter()
                .filter(|f| **f & p::FRAME_SCROLLBACK != 0)
                .count(),
            SCROLLBACK_PER_PANE
        );
        assert_eq!(
            flags
                .iter()
                .filter(|f| **f & p::FRAME_SCROLLBACK == 0)
                .count(),
            1
        );
        assert!(events.iter().any(|e| matches!(e, Event::Warning(_))));
    }

    #[test]
    fn stale_markers_stay_bounded_under_a_stalled_consumer() {
        let mut o = Outbox::default();
        for i in 0..10_000u32 {
            o.frame(frame(1, i, 0, &[(i % 4) as i64]));
            o.title(1, format!("{i}"));
            o.ingest(p::IngestSample {
                bytes_per_s: 0.0,
                messages_per_s: 0.0,
                top_panes: vec![],
            });
        }
        assert!(o.order.len() <= 2 * o.live.len() + 65);
        assert_eq!(drain(&mut o).len(), 3);
    }

    #[test]
    fn marks_dropped_supersedes_undelivered_activity() {
        let mut o = Outbox::default();
        o.activity(p::PaneActivity {
            pane: 1,
            bell: true,
            notification: None,
            progress: p::Progress::None,
            new_output: false,
        });
        o.marks_dropped();
        assert_eq!(drain(&mut o), vec![Event::MarksDropped]);
    }
}
