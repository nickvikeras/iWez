//! Pane activity marks (DESIGN §4.7), kept in memory by the client across sessions.
//!
//! - Bell, notification text and progress come from `NotifyAlert`.
//! - "New output" is app state: set when, since the pane was last marked seen, its cursor moved
//!   to a later stable row or its `physical_top` grew. Title changes and in-place redraws move
//!   neither, so they never set it.
//! - `mark_seen` clears the bell, the notification and new output and re-baselines the cursor
//!   and `physical_top`. Progress is the terminal's live state (OSC 9;4) and stays until the
//!   terminal changes it.
//! - Snapshots and alerts of one pane are coalesced within [`COALESCE`]: the first change goes
//!   out at once (leading edge), later ones inside the window go out once when it closes
//!   (trailing edge).

use crate::outbox::Outbox;
use iwez_proto as p;
use std::collections::HashMap;
use std::time::{Duration, Instant};

pub(crate) const COALESCE: Duration = Duration::from_secs(1);

struct PaneMarks {
    bell: bool,
    notification: Option<String>,
    progress: p::Progress,
    new_output: bool,
    /// Cursor row and `physical_top` when the pane was last seen (or first observed).
    base_cursor_row: i64,
    base_top: i64,
    last_cursor_row: i64,
    last_top: i64,
    snapshot_sent_at: Option<Instant>,
    snapshot_pending: bool,
    alert_sent_at: Option<Instant>,
    alert_pending: Option<p::Alert>,
}

impl PaneMarks {
    fn new(cursor_row: i64, top: i64) -> PaneMarks {
        PaneMarks {
            bell: false,
            notification: None,
            progress: p::Progress::None,
            new_output: false,
            base_cursor_row: cursor_row,
            base_top: top,
            last_cursor_row: cursor_row,
            last_top: top,
            snapshot_sent_at: None,
            snapshot_pending: false,
            alert_sent_at: None,
            alert_pending: None,
        }
    }

    fn snapshot(&self, pane: u64) -> p::PaneActivity {
        p::PaneActivity {
            pane,
            bell: self.bell,
            notification: self.notification.clone(),
            progress: self.progress,
            new_output: self.new_output,
        }
    }
}

fn due(sent_at: Option<Instant>, now: Instant) -> bool {
    sent_at.is_none_or(|t| now.duration_since(t) >= COALESCE)
}

/// A notification carries banner text; it is not replaced by a bell or progress update that
/// arrives inside the same coalescing window.
fn merge_alert(pending: Option<p::Alert>, newer: p::Alert) -> p::Alert {
    match pending {
        Some(old)
            if matches!(old.kind, p::AlertKind::Notification { .. })
                && !matches!(newer.kind, p::AlertKind::Notification { .. }) =>
        {
            old
        }
        _ => newer,
    }
}

#[derive(Default)]
pub(crate) struct Activity {
    panes: HashMap<u64, PaneMarks>,
}

impl Activity {
    fn marks(&mut self, pane: u64) -> &mut PaneMarks {
        self.panes
            .entry(pane)
            .or_insert_with(|| PaneMarks::new(i64::MIN, i64::MIN))
    }

    fn changed(&mut self, pane: u64, now: Instant, out: &mut Outbox) {
        let m = self.panes.get_mut(&pane).expect("changed() after marks()");
        if due(m.snapshot_sent_at, now) {
            m.snapshot_sent_at = Some(now);
            m.snapshot_pending = false;
            out.activity(m.snapshot(pane));
        } else {
            m.snapshot_pending = true;
        }
    }

    fn alert(&mut self, alert: p::Alert, now: Instant, out: &mut Outbox) {
        let m = self.marks(alert.pane);
        if due(m.alert_sent_at, now) && m.alert_pending.is_none() {
            m.alert_sent_at = Some(now);
            out.alert(alert);
        } else {
            m.alert_pending = Some(merge_alert(m.alert_pending.take(), alert));
        }
    }

    /// Cursor row and `physical_top` from a push head or `ListPanes`.
    pub fn observe(
        &mut self,
        pane: u64,
        cursor_row: i64,
        top: i64,
        now: Instant,
        out: &mut Outbox,
    ) {
        let m = self
            .panes
            .entry(pane)
            .or_insert_with(|| PaneMarks::new(cursor_row, top));
        if m.base_cursor_row == i64::MIN {
            // First position of a pane that an alert introduced.
            (m.base_cursor_row, m.base_top) = (cursor_row, top);
        }
        (m.last_cursor_row, m.last_top) = (cursor_row, top);
        if !m.new_output && (cursor_row > m.base_cursor_row || top > m.base_top) {
            m.new_output = true;
            self.changed(pane, now, out);
        }
    }

    pub fn bell(&mut self, pane: u64, ts_ms: u64, now: Instant, out: &mut Outbox) {
        let m = self.marks(pane);
        let was = m.bell;
        m.bell = true;
        if !was {
            self.changed(pane, now, out);
        }
        self.alert(
            p::Alert {
                pane,
                ts_ms,
                kind: p::AlertKind::Bell,
            },
            now,
            out,
        );
    }

    pub fn notification(
        &mut self,
        pane: u64,
        title: Option<String>,
        body: String,
        ts_ms: u64,
        now: Instant,
        out: &mut Outbox,
    ) {
        let m = self.marks(pane);
        if m.notification.as_ref() != Some(&body) {
            m.notification = Some(body.clone());
            self.changed(pane, now, out);
        }
        self.alert(
            p::Alert {
                pane,
                ts_ms,
                kind: p::AlertKind::Notification { title, body },
            },
            now,
            out,
        );
    }

    pub fn progress(
        &mut self,
        pane: u64,
        progress: p::Progress,
        ts_ms: u64,
        now: Instant,
        out: &mut Outbox,
    ) {
        let m = self.marks(pane);
        if m.progress != progress {
            m.progress = progress;
            self.changed(pane, now, out);
        }
        self.alert(
            p::Alert {
                pane,
                ts_ms,
                kind: p::AlertKind::Progress(progress),
            },
            now,
            out,
        );
    }

    /// The user viewed the pane: clear its marks and re-baseline. The cleared snapshot goes
    /// out at once.
    pub fn mark_seen(&mut self, pane: u64, now: Instant, out: &mut Outbox) {
        let Some(m) = self.panes.get_mut(&pane) else {
            return;
        };
        m.bell = false;
        m.notification = None;
        m.new_output = false;
        (m.base_cursor_row, m.base_top) = (m.last_cursor_row, m.last_top);
        m.snapshot_sent_at = Some(now);
        m.snapshot_pending = false;
        out.activity(m.snapshot(pane));
    }

    /// Emits trailing-edge snapshots and alerts that are due; returns the next deadline.
    pub fn tick(&mut self, now: Instant, out: &mut Outbox) -> Option<Instant> {
        let mut next: Option<Instant> = None;
        for (&pane, m) in self.panes.iter_mut() {
            if m.snapshot_pending {
                if due(m.snapshot_sent_at, now) {
                    m.snapshot_sent_at = Some(now);
                    m.snapshot_pending = false;
                    out.activity(m.snapshot(pane));
                } else if let Some(t) = m.snapshot_sent_at {
                    next = Some(next.map_or(t + COALESCE, |n| n.min(t + COALESCE)));
                }
            }
            if m.alert_pending.is_some() {
                if due(m.alert_sent_at, now) {
                    m.alert_sent_at = Some(now);
                    out.alert(m.alert_pending.take().expect("checked"));
                } else if let Some(t) = m.alert_sent_at {
                    next = Some(next.map_or(t + COALESCE, |n| n.min(t + COALESCE)));
                }
            }
        }
        next
    }

    /// Emits everything still pending (the session ended; no tick will come).
    pub fn flush(&mut self, now: Instant, out: &mut Outbox) {
        for (&pane, m) in self.panes.iter_mut() {
            if std::mem::take(&mut m.snapshot_pending) {
                m.snapshot_sent_at = Some(now);
                out.activity(m.snapshot(pane));
            }
            if let Some(alert) = m.alert_pending.take() {
                m.alert_sent_at = Some(now);
                out.alert(alert);
            }
        }
    }

    pub fn forget(&mut self, pane: u64) {
        self.panes.remove(&pane);
    }

    /// `pane` is known with a `physical_top` above 0, and `top` is not behind it: evidence that
    /// it is the same pane as before (stable rows never go backwards within one pane's life).
    /// A top of 0 proves nothing: a fresh pane of a restarted mux starts there too.
    pub fn continues(&self, pane: u64, top: i64) -> bool {
        self.panes
            .get(&pane)
            .is_some_and(|m| m.last_top > 0 && top >= m.last_top)
    }

    /// The mux restarted: every mark and baseline refers to panes that no longer exist.
    pub fn drop_all(&mut self, out: &mut Outbox) {
        self.panes.clear();
        out.marks_dropped();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Event;

    fn drain(o: &mut Outbox) -> Vec<Event> {
        std::iter::from_fn(|| o.pop().map(|d| d.event)).collect()
    }

    fn activity_of(events: &[Event]) -> Vec<p::PaneActivity> {
        events
            .iter()
            .filter_map(|e| {
                if let Event::Activity(a) = e {
                    Some(a.clone())
                } else {
                    None
                }
            })
            .collect()
    }

    #[test]
    fn cursor_moving_down_or_top_growing_sets_new_output() {
        let (mut a, mut o, t) = (Activity::default(), Outbox::default(), Instant::now());
        a.observe(1, 30, 10, t, &mut o);
        a.observe(1, 31, 10, t, &mut o);
        a.observe(2, 5, 0, t, &mut o);
        a.observe(2, 5, 1, t, &mut o);
        let acts = activity_of(&drain(&mut o));
        assert_eq!(acts.len(), 2);
        assert!(acts.iter().all(|x| x.new_output));
    }

    #[test]
    fn in_place_redraw_and_title_only_pushes_leave_new_output_clear() {
        let (mut a, mut o, t) = (Activity::default(), Outbox::default(), Instant::now());
        a.observe(1, 30, 10, t, &mut o);
        // A spinner title write: pushes with the same cursor and top.
        for _ in 0..20 {
            a.observe(1, 30, 10, t, &mut o);
        }
        // An in-place redraw: the cursor visits earlier rows and comes back.
        a.observe(1, 12, 10, t, &mut o);
        a.observe(1, 30, 10, t, &mut o);
        assert!(o.is_empty());
    }

    #[test]
    fn mark_seen_clears_and_rebaselines() {
        let (mut a, mut o, t) = (Activity::default(), Outbox::default(), Instant::now());
        a.observe(1, 30, 10, t, &mut o);
        a.bell(1, 0, t, &mut o);
        a.observe(1, 40, 20, t, &mut o);
        a.progress(1, p::Progress::Percent(50), 0, t, &mut o);
        drain(&mut o);
        a.mark_seen(1, t, &mut o);
        let acts = activity_of(&drain(&mut o));
        assert_eq!(
            acts,
            [p::PaneActivity {
                pane: 1,
                bell: false,
                notification: None,
                progress: p::Progress::Percent(50),
                new_output: false
            }]
        );
        // Same position as when seen: no new output.
        let later = t + COALESCE * 2;
        a.observe(1, 40, 20, later, &mut o);
        assert!(o.is_empty());
        a.observe(1, 41, 20, later, &mut o);
        assert!(activity_of(&drain(&mut o))[0].new_output);
    }

    #[test]
    fn changes_within_a_second_coalesce_leading_and_trailing() {
        let (mut a, mut o, t) = (Activity::default(), Outbox::default(), Instant::now());
        a.observe(1, 0, 0, t, &mut o);
        a.bell(1, 1, t, &mut o);
        a.notification(
            1,
            None,
            "one".into(),
            2,
            t + Duration::from_millis(100),
            &mut o,
        );
        a.notification(
            1,
            Some("T".into()),
            "two".into(),
            3,
            t + Duration::from_millis(200),
            &mut o,
        );
        a.bell(1, 4, t + Duration::from_millis(300), &mut o);
        let lead = drain(&mut o);
        assert_eq!(activity_of(&lead).len(), 1);
        assert!(activity_of(&lead)[0].bell);
        assert_eq!(
            lead.iter().filter(|e| matches!(e, Event::Alert(_))).count(),
            1
        );

        assert_eq!(
            a.tick(t + Duration::from_millis(500), &mut o),
            Some(t + COALESCE)
        );
        assert!(o.is_empty());
        assert_eq!(a.tick(t + COALESCE, &mut o), None);
        let trail = drain(&mut o);
        let acts = activity_of(&trail);
        assert_eq!(acts.len(), 1);
        assert_eq!(acts[0].notification.as_deref(), Some("two"));
        let alerts: Vec<_> = trail
            .iter()
            .filter_map(|e| {
                if let Event::Alert(x) = e {
                    Some(x)
                } else {
                    None
                }
            })
            .collect();
        assert_eq!(alerts.len(), 1);
        assert_eq!(
            alerts[0].kind,
            p::AlertKind::Notification {
                title: Some("T".into()),
                body: "two".into()
            }
        );
    }

    #[test]
    fn flush_emits_pending_trailing_events() {
        let (mut a, mut o, t) = (Activity::default(), Outbox::default(), Instant::now());
        a.bell(3, 1, t, &mut o);
        a.progress(3, p::Progress::Indeterminate, 2, t, &mut o);
        drain(&mut o);
        a.flush(t, &mut o);
        let events = drain(&mut o);
        assert_eq!(activity_of(&events)[0].progress, p::Progress::Indeterminate);
        assert!(events.iter().any(|e| matches!(e, Event::Alert(_))));
    }

    #[test]
    fn restart_drops_marks_and_baselines() {
        let (mut a, mut o, t) = (Activity::default(), Outbox::default(), Instant::now());
        a.observe(1, 100, 90, t, &mut o);
        a.bell(1, 0, t, &mut o);
        a.drop_all(&mut o);
        // Undelivered snapshots are superseded; the bell alert itself stays in the ring.
        assert_eq!(
            drain(&mut o),
            vec![
                Event::Alert(p::Alert {
                    pane: 1,
                    ts_ms: 0,
                    kind: p::AlertKind::Bell
                }),
                Event::MarksDropped
            ]
        );
        // The restarted mux's pane 1 starts from scratch: its first position is the baseline.
        a.observe(1, 3, 0, t, &mut o);
        assert!(o.is_empty());
    }
}
