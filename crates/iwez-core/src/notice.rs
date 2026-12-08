//! The core's own messages to a host's delivery task, in one bounded ordered queue (§4.4 bounded
//! outputs, §4.8 ordering).
//!
//! Bounds, per class, over what is queued and not yet delivered:
//! - states: at most [`MAX_STATES`]; on overflow the oldest queued state is dropped, so the latest
//!   state is always delivered (a newer state supersedes an older one);
//! - resume outcomes: at most [`MAX_RESUMES`], the same way;
//! - SSH events and warnings: a ring of [`MAX_LINES`], oldest dropped;
//! - session starts and session ends: never dropped; at most one of them is queued, because the
//!   supervisor waits for the delivery task to acknowledge each one before it goes on.
//!
//! Drops are counted and reported as one `on_warning` before the next delivered notice.

use crate::{HostState, ResumeOutcome};
use parking_lot::Mutex;
use std::collections::VecDeque;
use std::sync::atomic::AtomicBool;
use std::sync::Arc;
use std::time::Instant;
use tokio::sync::{oneshot, Notify};

pub(crate) const MAX_STATES: usize = 16;
pub(crate) const MAX_RESUMES: usize = 4;
pub(crate) const MAX_LINES: usize = 64;

/// What the core itself tells the observer. Notices go through the delivery task, in order with
/// the client's events: before a notice is delivered, every client event already queued is.
pub(crate) enum Notice {
    State(HostState),
    /// Sent (and acknowledged) before each `run_session`, so the session's first events find it.
    SessionStart(SessionStart),
    /// Sent after `run_session` returned. The delivery task acknowledges it after delivering
    /// every event the session produced, so the session's `reached_live` flag is then final.
    SessionEnded(oneshot::Sender<()>),
    Ssh(String),
    Resume(ResumeOutcome),
    Warning(String),
}

pub(crate) struct SessionStart {
    pub via: String,
    pub transport: &'static str,
    pub started: Instant,
    /// Set by the delivery task when it reports the session `Live`.
    pub reached_live: Arc<AtomicBool>,
    pub ack: oneshot::Sender<()>,
}

/// Notice classes with a bound; session starts and ends have none (see the module doc).
#[derive(Clone, Copy, PartialEq, Eq)]
enum Class {
    State = 0,
    Resume = 1,
    Line = 2,
}

const CAPS: [usize; 3] = [MAX_STATES, MAX_RESUMES, MAX_LINES];

impl Notice {
    fn class(&self) -> Option<Class> {
        match self {
            Notice::State(_) => Some(Class::State),
            Notice::Resume(_) => Some(Class::Resume),
            Notice::Ssh(_) | Notice::Warning(_) => Some(Class::Line),
            Notice::SessionStart(_) | Notice::SessionEnded(_) => None,
        }
    }
}

#[derive(Default)]
struct Queued {
    items: VecDeque<Notice>,
    counts: [usize; 3],
    dropped: [u64; 3],
    /// Every [`NoticeTx`] is gone: once `items` is empty, delivery ends.
    closed: bool,
}

pub(crate) enum Popped {
    Notice(Notice),
    Empty,
    /// Drained, and no sender is left.
    Done,
}

#[derive(Default)]
pub(crate) struct NoticeQueue {
    queued: Mutex<Queued>,
    /// Signalled on every push and on close; one consumer, so a stored permit is never lost.
    pub ready: Notify,
}

impl NoticeQueue {
    fn push(&self, notice: Notice) {
        let mut q = self.queued.lock();
        if let Some(class) = notice.class() {
            let c = class as usize;
            if q.counts[c] == CAPS[c] {
                if let Some(i) = q.items.iter().position(|n| n.class() == Some(class)) {
                    q.items.remove(i);
                    q.counts[c] -= 1;
                    q.dropped[c] += 1;
                }
            }
            q.counts[c] += 1;
        }
        q.items.push_back(notice);
        drop(q);
        self.ready.notify_one();
    }

    fn close(&self) {
        self.queued.lock().closed = true;
        self.ready.notify_one();
    }

    pub fn pop(&self) -> Popped {
        let mut q = self.queued.lock();
        if q.dropped.iter().any(|&d| d > 0) {
            let [states, resumes, lines] = std::mem::take(&mut q.dropped);
            return Popped::Notice(Notice::Warning(format!(
                "observer fell behind: dropped {states} superseded state, {resumes} resume and \
                 {lines} SSH event/warning notices"
            )));
        }
        match q.items.pop_front() {
            Some(notice) => {
                if let Some(class) = notice.class() {
                    q.counts[class as usize] -= 1;
                }
                Popped::Notice(notice)
            }
            None if q.closed => Popped::Done,
            None => Popped::Empty,
        }
    }
}

/// A sending handle; the queue closes when the last clone is dropped.
#[derive(Clone)]
pub(crate) struct NoticeTx(Arc<CloseOnDrop>);

struct CloseOnDrop(Arc<NoticeQueue>);

impl Drop for CloseOnDrop {
    fn drop(&mut self) {
        self.0.close();
    }
}

impl NoticeTx {
    pub fn new(queue: &Arc<NoticeQueue>) -> Self {
        NoticeTx(Arc::new(CloseOnDrop(Arc::clone(queue))))
    }

    pub fn send(&self, notice: Notice) {
        self.0 .0.push(notice);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn offline(n: u64) -> Notice {
        Notice::State(HostState::Offline {
            reason: format!("r{n}"),
            since_unix_ms: n,
            will_retry: true,
            tailscale_down: false,
        })
    }

    /// Pops everything queued, as short labels.
    fn drain(q: &NoticeQueue) -> Vec<String> {
        let mut out = vec![];
        while let Popped::Notice(n) = q.pop() {
            out.push(match n {
                Notice::State(HostState::Offline { since_unix_ms, .. }) => {
                    format!("s{since_unix_ms}")
                }
                Notice::State(s) => format!("{s:?}"),
                Notice::SessionStart(s) => format!("start {}", s.via),
                Notice::SessionEnded(_) => "ended".into(),
                Notice::Ssh(l) => format!("ssh {l}"),
                Notice::Resume(r) => format!("resume {r:?}"),
                Notice::Warning(w) => format!("warning {w}"),
            });
        }
        out
    }

    fn start(via: &str) -> Notice {
        Notice::SessionStart(SessionStart {
            via: via.into(),
            transport: "streamlocal",
            started: Instant::now(),
            reached_live: Arc::default(),
            ack: oneshot::channel().0,
        })
    }

    #[test]
    fn below_the_bounds_everything_is_delivered_in_order() {
        let q = Arc::new(NoticeQueue::default());
        let tx = NoticeTx::new(&q);
        tx.send(offline(1));
        tx.send(Notice::Ssh("kex".into()));
        tx.send(start("h"));
        tx.send(Notice::Resume(ResumeOutcome::Connecting));
        tx.send(Notice::Warning("w".into()));
        tx.send(offline(2));
        assert_eq!(
            drain(&q),
            [
                "s1",
                "ssh kex",
                "start h",
                "resume Connecting",
                "warning w",
                "s2"
            ]
        );
    }

    #[test]
    fn a_stalled_consumer_keeps_the_queue_bounded_and_the_latest_state() {
        let q = Arc::new(NoticeQueue::default());
        let tx = NoticeTx::new(&q);
        tx.send(start("h"));
        for n in 0..1000u64 {
            tx.send(offline(n));
            tx.send(Notice::Ssh(format!("{n}")));
            tx.send(Notice::Resume(ResumeOutcome::Connecting));
        }
        tx.send(Notice::State(HostState::Closed));
        let out = drain(&q);
        assert_eq!(out.len(), 1 + 1 + MAX_STATES + MAX_LINES + MAX_RESUMES);
        assert_eq!(
            out[0],
            format!(
                "warning observer fell behind: dropped {} superseded state, {} resume and {} \
                 SSH event/warning notices",
                1001 - MAX_STATES,
                1000 - MAX_RESUMES,
                1000 - MAX_LINES
            )
        );
        assert_eq!(out[1], "start h", "a session start is never dropped");
        assert_eq!(
            out.last().unwrap(),
            "Closed",
            "the latest state is delivered last"
        );
        let states: Vec<&String> = out
            .iter()
            .filter(|l| l.starts_with('s') && !l.starts_with("ssh") && !l.starts_with("start"))
            .collect();
        assert_eq!(
            states.first().map(|s| s.as_str()),
            Some("s985"),
            "the newest states are kept"
        );
        let lines: Vec<&String> = out.iter().filter(|l| l.starts_with("ssh")).collect();
        assert_eq!(lines.first().map(|s| s.as_str()), Some("ssh 936"));
        assert_eq!(lines.last().map(|s| s.as_str()), Some("ssh 999"));
    }

    #[test]
    fn done_only_after_the_last_sender_is_gone_and_the_queue_is_drained() {
        let q = Arc::new(NoticeQueue::default());
        let tx = NoticeTx::new(&q);
        let tx2 = tx.clone();
        drop(tx);
        assert!(matches!(q.pop(), Popped::Empty));
        tx2.send(Notice::Ssh("last".into()));
        drop(tx2);
        assert!(matches!(q.pop(), Popped::Notice(Notice::Ssh(_))));
        assert!(matches!(q.pop(), Popped::Done));
    }
}
