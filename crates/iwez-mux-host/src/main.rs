//! `iwez-mux-host`: runs `iwez_mux::MuxClient` against a mux socket and prints one line per event
//! (DESIGN §4.1, §9). It is the contract-test driver's command-line twin and the seed of `iwezd`.
//! On throwaway sockets only, it can also type (§6.6), send wheel notches (§7.3) and take §7.10
//! actions from a script of flags, run in command-line order after the first model.
use iwez_mux::iwez_proto as proto;
use iwez_mux::{
    reconnect_delay, ActionOutcome, ActionRequest, ClientConfig, DropMode, Event, InputRequest,
    MuxClient, SessionEnd, StatsSnapshot,
};
use iwez_mux_host::{
    cpu_seconds, describe_end, describe_event, describe_stats, parse_action_spec,
    parse_hex_bytes, parse_key_spec, parse_wheel_spec, serve_fake_codec_connection,
    throwaway_bind_path, SocketClass, Target, TraceFile, Transport, FAKE_CODEC_VERSION_STRING,
};
use parking_lot::Mutex;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::time::{Duration, Instant};

const USAGE: &str = "\
usage: iwez-mux-host --socket S [options]
       iwez-mux-host --serve-fake-codec N --socket S
  --socket S               mux socket. Refused unless its canonical path is inside a 0700
                           /tmp/iwez-* directory (a throwaway), or --no-client-id is given
  --no-client-id           affirm a session that sends no SetClientId, so a non-throwaway socket
                           is allowed (it sends only the seven DESIGN §4.3 read PDUs); refuses
                           --exec-proxy, because `wezterm cli proxy` sends its own SetClientId
  --secs N                 run for N seconds (default 10)
  --decode head-only|decode-all
                           how unwatched pushes are decoded (default head-only, §4.4)
  --watch PANE[:LOD[:HZ]]  subscribe PANE; LOD full|thumb (default full), HZ default 10; repeatable
  --scrollback PANE[:N]    after PANE's first FULL frame, request N rows (default 100) above it;
                           PANE must be watched; repeatable
  --listen                 passive probe: subscribe nothing, print ingest once per second and a
                           final `# listen summary <bytes> B <B/s> B/s <msgs/s> msg/s` line
  --trace-pdus FILE        append every outgoing PDU line to FILE (§4.3 safety proof)
  --exec-proxy WEZTERM     throwaway sockets only: run the session over the stdio of
                           `env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=<sock> WEZTERM cli --prefer-mux --no-auto-start proxy`
  --reconnect              reconnect after a session ends, with the §4.6 backoff, until --secs
  --serve-fake-codec N     instead of a client, run a fake mux on S that answers GetCodecVersion
                           with codec N (\"iwez-fake-codec\", 300 ms late), ListPanes with an empty
                           list and Ping with Pong, for every connection, until SIGTERM or SIGINT
                           (the §4.3 codec gate, end to end). S must be a new socket inside a 0700
                           /tmp/iwez-* directory; takes no other option
Scripted input and actions: throwaway sockets only, never with --no-client-id or --listen. They
run once, after the first model, in command-line order; each action waits for its result before
the next step, and the script ends with a Ping round trip so all queued input is sent. The first
input or action of a session sends SetClientId (hostname iWez) first (§4.3).
  --arm PANE               arm input for PANE (§6.6); --send-key, --paste, --write and --wheel need
                           it; several panes can be armed at once, each with its own grant (§7.7)
  --send-key PANE:KEY[+MOD...]
                           SendKeyDown. KEY: one character, Enter, Tab, Backspace, Escape, Up,
                           Down, Left, Right, Home, End, PageUp, PageDown, Delete, Insert, F1-F24;
                           MOD: shift, ctrl, alt, super
  --paste PANE:TEXT        SendPaste of TEXT
  --write PANE:HEX         WriteToPane of the bytes HEX (an even number of hex digits)
  --wheel PANE:up|down:COL:ROW
                           SendMouseEvent of one wheel notch over cell COL, ROW (0-based, row 0 at
                           the top of the viewport), wheel-only (§4.3, §7.3). The client refuses
                           it unless PANE is armed and its latest render push had mouse_grabbed;
                           PANE must be watched (--watch PANE), and the step waits for PANE's
                           first frame, so the client has seen a push of it
  --once PANE:key:KEY[+MOD...] | PANE:paste:TEXT | PANE:write:HEX | PANE:wheel:up|down:COL:ROW
                           the same request under a one-shot grant, armed or not (§6.6 key row);
                           the client always refuses a one-shot wheel
  --action spawn-tab:WINDOW:WORKSPACE:COLS:ROWS[:CWD] | spawn-workspace:NAME:COLS:ROWS[:CWD] |
           split-right:PANE | split-down:PANE | kill-pane:PANE | rename-tab:TAB:TITLE |
           rename-workspace:OLD:NEW | phone-size:TAB:PANE:COLS:ROWS | restore-size:TAB:PANE
                           one §7.10 action; the last field may contain `:`. phone-size is resize
                           to phone (§10.6): SetPaneZoomed on PANE, which must be TAB's active pane
                           with nothing in TAB zoomed, then Resize of PANE to COLS x ROWS (every
                           client sees the size; some programs duplicate their scrollback on a
                           resize, E6); restore-size sends the unzoom of PANE in TAB
                           (SetPaneZoomed, zoomed=false), which the mux applies only when PANE is
                           TAB's zoomed pane: ok=true means the mux answered, not that a pane was
                           unzoomed (check with `wezterm cli --no-auto-start list`)
  --show-on-desktop PANE   SetFocusedPane on its own short-lived session: a second connection to
                           the same socket with only GetCodecVersion first (§4.3); refuses
                           --exec-proxy, whose `wezterm cli proxy` sends a SetClientId
  Each input step prints `input step=N FLAG pane=P ok=true|false`; each action and
  show-on-desktop prints `# step N action id=I FLAG` and then its result as
  `action id=I ok=true|false pane=P tab=T window=W` (`-` where the mux names none); the end of
  the script prints `# steps done`. When the run ends first, no further step starts and
  `# steps left N` counts the scripted steps that never finished.
Exit status: 0 after at least one handshake (or a fake server stopped by a signal), 1 if none,
2 on usage or refusal, 3 on a codec mismatch, 4 if a scripted step was refused (ok=false), an
action failed, or the run ended before the script did.";

/// One scripted send (§6.6, §7.10), with the flag and value it came from.
struct Step {
    flag: String,
    value: String,
    kind: StepKind,
}

enum StepKind {
    Arm(u64),
    /// Under the armed grant.
    Input { pane: u64, req: InputRequest },
    /// Under its own one-shot grant.
    Once { pane: u64, req: InputRequest },
    Action(ActionRequest),
    ShowOnDesktop(u64),
    /// A Ping round trip: the session takes a probe together with all input queued before it,
    /// so after the reply every earlier input is on the wire.
    Flush,
}

impl StepKind {
    /// The pane of a wheel step: it runs only after that pane's first frame.
    fn wheel_pane(&self) -> Option<u64> {
        match self {
            StepKind::Input { pane, req } | StepKind::Once { pane, req }
                if matches!(req, InputRequest::Wheel { .. }) =>
            {
                Some(*pane)
            }
            _ => None,
        }
    }
}

struct Watch {
    pane: u64,
    lod: proto::Lod,
    max_hz: f32,
}

struct Options {
    socket: PathBuf,
    secs: Duration,
    drop_mode: DropMode,
    watches: Vec<Watch>,
    scrollbacks: HashMap<u64, u16>,
    listen: bool,
    trace: Option<PathBuf>,
    no_client_id: bool,
    exec_proxy: Option<PathBuf>,
    reconnect: bool,
    serve_fake_codec: Option<usize>,
    steps: Vec<Step>,
}

fn parse_args(mut args: impl Iterator<Item = String>) -> Result<Options, String> {
    let mut socket = None;
    let mut client_flags = Vec::new();
    let mut opts = Options {
        socket: PathBuf::new(),
        secs: Duration::from_secs(10),
        drop_mode: DropMode::HeadOnly,
        watches: Vec::new(),
        scrollbacks: HashMap::new(),
        listen: false,
        trace: None,
        no_client_id: false,
        exec_proxy: None,
        reconnect: false,
        serve_fake_codec: None,
        steps: Vec::new(),
    };
    while let Some(flag) = args.next() {
        if !matches!(
            flag.as_str(),
            "--socket" | "--serve-fake-codec" | "-h" | "--help"
        ) {
            client_flags.push(flag.clone());
        }
        let mut value = || args.next().ok_or_else(|| format!("{flag} needs a value"));
        match flag.as_str() {
            "--socket" => socket = Some(PathBuf::from(value()?)),
            "--secs" => {
                let v = value()?;
                opts.secs = v
                    .parse()
                    .ok()
                    .filter(|s: &f64| *s > 0.0)
                    .and_then(|s| Duration::try_from_secs_f64(s).ok())
                    .filter(|d| tokio::time::Instant::now().checked_add(*d).is_some())
                    .ok_or(format!("bad --secs {v:?}"))?;
            }
            "--decode" => {
                opts.drop_mode = match value()?.as_str() {
                    "head-only" => DropMode::HeadOnly,
                    "decode-all" => DropMode::DecodeAll,
                    other => return Err(format!("bad --decode {other:?} (head-only|decode-all)")),
                }
            }
            "--watch" => opts.watches.push(parse_watch(&value()?)?),
            "--scrollback" => {
                let v = value()?;
                let (pane, count) = match v.split_once(':') {
                    Some((p, n)) => (
                        p,
                        n.parse::<u16>()
                            .ok()
                            .filter(|n| *n > 0)
                            .ok_or(format!("bad --scrollback {v:?}"))?,
                    ),
                    None => (v.as_str(), 100),
                };
                let pane = pane
                    .parse()
                    .map_err(|_| format!("bad --scrollback {v:?}"))?;
                opts.scrollbacks.insert(pane, count);
            }
            "--listen" => opts.listen = true,
            "--trace-pdus" => opts.trace = Some(PathBuf::from(value()?)),
            "--no-client-id" => opts.no_client_id = true,
            "--exec-proxy" => opts.exec_proxy = Some(PathBuf::from(value()?)),
            "--reconnect" => opts.reconnect = true,
            "--serve-fake-codec" => {
                let v = value()?;
                opts.serve_fake_codec = Some(
                    v.parse()
                        .map_err(|_| format!("bad --serve-fake-codec {v:?}"))?,
                );
            }
            "--arm" | "--send-key" | "--paste" | "--write" | "--wheel" | "--once" | "--action"
            | "--show-on-desktop" => {
                let value = value()?;
                let kind = parse_step(&flag, &value).map_err(|why| format!("{flag}: {why}"))?;
                if matches!(kind, StepKind::ShowOnDesktop(_)) {
                    // The side session is a separate stream: input queued before it must be
                    // on the main session's wire first.
                    opts.steps.push(Step {
                        flag: "# flush".into(),
                        value: String::new(),
                        kind: StepKind::Flush,
                    });
                }
                opts.steps.push(Step {
                    flag: flag.clone(),
                    value,
                    kind,
                });
            }
            "-h" | "--help" => return Err(String::new()),
            other => return Err(format!("unknown argument {other:?}")),
        }
    }
    opts.socket = socket.ok_or("--socket is required")?;
    if opts.serve_fake_codec.is_some() && !client_flags.is_empty() {
        return Err(format!(
            "--serve-fake-codec takes only --socket, not {client_flags:?}"
        ));
    }
    if opts.listen && (!opts.watches.is_empty() || !opts.scrollbacks.is_empty()) {
        return Err("--listen subscribes nothing; drop --watch/--scrollback".into());
    }
    if let Some(pane) = opts
        .scrollbacks
        .keys()
        .find(|p| !opts.watches.iter().any(|w| w.pane == **p))
    {
        return Err(format!(
            "--scrollback {pane}: pane {pane} is not watched (add --watch {pane})"
        ));
    }
    if !opts.steps.is_empty() {
        if opts.no_client_id {
            return Err("scripted input and actions send SetClientId; they cannot be combined \
                        with --no-client-id"
                .into());
        }
        if opts.listen {
            return Err("--listen is passive; drop the scripted input and actions".into());
        }
        let side = opts
            .steps
            .iter()
            .any(|s| matches!(s.kind, StepKind::ShowOnDesktop(_)));
        if side && opts.exec_proxy.is_some() {
            return Err("--show-on-desktop needs its own session without SetClientId; \
                        `wezterm cli proxy` (--exec-proxy) sends one"
                .into());
        }
        if let Some(pane) = opts.steps.iter().filter_map(|s| s.kind.wheel_pane()).find(|pane| {
            !opts.watches.iter().any(|w| w.pane == *pane)
        }) {
            return Err(format!(
                "a wheel for pane {pane} needs --watch {pane}: the client learns mouse_grabbed \
                 from the pane's render pushes"
            ));
        }
        opts.steps.push(Step {
            flag: "# flush".into(),
            value: String::new(),
            kind: StepKind::Flush,
        });
    }
    Ok(opts)
}

/// `PANE:REST` of an input flag.
fn split_pane(value: &str) -> Result<(u64, &str), String> {
    let (pane, rest) = value
        .split_once(':')
        .ok_or_else(|| format!("want PANE:… in {value:?}"))?;
    let pane = pane
        .parse()
        .map_err(|_| format!("pane {pane:?} is not an id"))?;
    Ok((pane, rest))
}

fn parse_pane(value: &str) -> Result<u64, String> {
    value
        .parse()
        .map_err(|_| format!("pane {value:?} is not an id"))
}

fn parse_paste(text: &str) -> Result<InputRequest, String> {
    if text.is_empty() {
        return Err("empty paste".into());
    }
    Ok(InputRequest::Paste(text.to_owned()))
}

fn parse_step(flag: &str, value: &str) -> Result<StepKind, String> {
    Ok(match flag {
        "--arm" => StepKind::Arm(parse_pane(value)?),
        "--show-on-desktop" => StepKind::ShowOnDesktop(parse_pane(value)?),
        "--action" => StepKind::Action(parse_action_spec(value)?),
        "--send-key" | "--paste" | "--write" | "--wheel" => {
            let (pane, rest) = split_pane(value)?;
            let req = match flag {
                "--send-key" => parse_key_spec(rest)?,
                "--paste" => parse_paste(rest)?,
                "--wheel" => parse_wheel_spec(rest)?,
                _ => InputRequest::Write(parse_hex_bytes(rest)?),
            };
            StepKind::Input { pane, req }
        }
        _ => {
            let (pane, rest) = split_pane(value)?;
            let req = match rest.split_once(':') {
                Some(("key", key)) => parse_key_spec(key)?,
                Some(("paste", text)) => parse_paste(text)?,
                Some(("write", hex)) => InputRequest::Write(parse_hex_bytes(hex)?),
                Some(("wheel", wheel)) => parse_wheel_spec(wheel)?,
                _ => return Err(format!("want PANE:key|paste|write|wheel:… in {value:?}")),
            };
            StepKind::Once { pane, req }
        }
    })
}

/// What the script waits for before its next step.
enum StepWait {
    Action(u64),
    Probe(u64),
    /// The first frame of a pane a wheel step is for.
    Frame(u64),
}

/// Runs the scripted steps in order (see USAGE), driven by the client's events.
struct Script {
    steps: VecDeque<Step>,
    /// Number of the next step, from 1.
    next: usize,
    started: bool,
    waiting: Option<StepWait>,
    /// Steps refused (ok=false) or actions that failed.
    failures: u32,
    /// Flush probes sent so far.
    flushes: u64,
    /// Panes that had a frame.
    framed: HashSet<u64>,
    done: bool,
    /// The run has ended: no further step starts (see [`Script::stop`]).
    stopped: bool,
}

/// Probe ids the script uses; the harness sends no other probes.
const FLUSH_PROBE_BASE: u64 = 1 << 62;

impl Script {
    fn new(steps: Vec<Step>) -> Script {
        Script {
            done: steps.is_empty(),
            steps: steps.into(),
            next: 1,
            started: false,
            waiting: None,
            failures: 0,
            flushes: 0,
            framed: HashSet::new(),
            stopped: false,
        }
    }

    /// Scripted steps left, counting the action being waited for. The flush probes the parser
    /// adds are not steps.
    fn left(&self) -> usize {
        // A step waiting for a frame is still in `steps`.
        let queued = self
            .steps
            .iter()
            .filter(|step| !matches!(step.kind, StepKind::Flush))
            .count();
        queued + usize::from(matches!(self.waiting, Some(StepWait::Action(_))))
    }

    /// The run has ended, so no further step starts: one would only be refused and counted as
    /// a failure. A reply to the awaited step still clears it, and the script still finishes
    /// if nothing else is left.
    fn stop(&mut self) {
        self.stopped = true;
    }

    fn on_event(
        &mut self,
        event: &Event,
        client: &Arc<MuxClient>,
        target: &Target,
        trace: Option<&TraceFile>,
    ) {
        if let Event::Frame { pane, .. } = event {
            self.framed.insert(*pane);
        }
        match (event, &self.waiting) {
            (Event::Model { .. }, _) if !self.started => self.started = true,
            (Event::ActionResult { id, result }, Some(StepWait::Action(want))) if id == want => {
                if result.is_err() {
                    self.failures += 1;
                }
                self.waiting = None;
            }
            (Event::ProbeReply { id, .. }, Some(StepWait::Probe(want))) if id == want => {
                self.waiting = None;
            }
            (Event::Frame { pane, .. }, Some(StepWait::Frame(want))) if pane == want => {
                self.waiting = None;
            }
            _ => return,
        }
        self.advance(client, target, trace);
    }

    fn advance(&mut self, client: &Arc<MuxClient>, target: &Target, trace: Option<&TraceFile>) {
        while self.waiting.is_none() {
            if self.stopped && !self.steps.is_empty() {
                return;
            }
            let Some(step) = self.steps.pop_front() else {
                if !self.done {
                    self.done = true;
                    println!("# steps done");
                }
                return;
            };
            if let Some(pane) = step.kind.wheel_pane().filter(|p| !self.framed.contains(p)) {
                println!("# waiting for a frame of pane {pane}");
                self.steps.push_front(step);
                self.waiting = Some(StepWait::Frame(pane));
                return;
            }
            let Step { flag, value, kind } = step;
            let n = self.next;
            if !matches!(kind, StepKind::Flush) {
                self.next += 1;
            }
            let input = |ok: bool, pane: u64, failures: &mut u32| {
                if !ok {
                    *failures += 1;
                }
                println!("input step={n} {flag} pane={pane} ok={ok}");
            };
            match kind {
                StepKind::Arm(pane) => {
                    client.arm_input(pane);
                    println!("# step {n} {flag} {value}");
                }
                StepKind::Input { pane, req } => {
                    input(client.send_input(pane, req), pane, &mut self.failures)
                }
                StepKind::Once { pane, req } => {
                    input(client.send_input_once(pane, vec![req]), pane, &mut self.failures)
                }
                StepKind::Action(req) => {
                    let id = client.action(req);
                    println!("# step {n} action id={id} {flag} {value}");
                    self.waiting = Some(StepWait::Action(id));
                }
                StepKind::ShowOnDesktop(pane) => {
                    let id = client.allocate_action_id();
                    println!("# step {n} action id={id} {flag} {value}");
                    self.waiting = Some(StepWait::Action(id));
                    let client = Arc::clone(client);
                    let target = target.clone();
                    let trace = trace.cloned();
                    tokio::spawn(async move {
                        let result = show_on_desktop(&target, pane, trace.as_ref()).await;
                        client.report_action_result(id, result.map(|()| ActionOutcome::Done));
                    });
                }
                StepKind::Flush => {
                    self.flushes += 1;
                    let id = FLUSH_PROBE_BASE + self.flushes;
                    client.probe(id);
                    self.waiting = Some(StepWait::Probe(id));
                }
            }
        }
    }
}

/// Show on desktop (§7.10): `SetFocusedPane` for `pane` on a second connection to the target's
/// socket, which the policy checks again; its trace lines follow a `side=show-on-desktop` header.
async fn show_on_desktop(target: &Target, pane: u64, trace: Option<&TraceFile>) -> Result<(), String> {
    let conn = target.connect().await.map_err(|why| format!("{why:#}"))?;
    if let Some(trace) = trace {
        trace.session_start(&format!("{} side=show-on-desktop", conn.description));
    }
    println!("# side session start {} pane={pane}", conn.description);
    let result =
        iwez_mux::show_on_desktop(conn.reader, conn.writer, pane, trace.map(TraceFile::trace))
            .await;
    drop(conn.proxy);
    result
}

fn parse_watch(v: &str) -> Result<Watch, String> {
    let bad = || format!("bad --watch {v:?} (PANE[:full|thumb[:HZ]])");
    let mut parts = v.split(':');
    let pane = parts.next().and_then(|p| p.parse().ok()).ok_or_else(bad)?;
    let lod = match parts.next() {
        None | Some("full") => proto::Lod::Full,
        Some("thumb") => proto::Lod::Thumb,
        Some(_) => return Err(bad()),
    };
    let max_hz = match parts.next() {
        None => 10.0,
        Some(hz) => hz
            .parse::<f32>()
            .ok()
            .filter(|h| h.is_finite() && *h > 0.0)
            .ok_or_else(bad)?,
    };
    if parts.next().is_some() {
        return Err(bad());
    }
    Ok(Watch { pane, lod, max_hz })
}

/// Stats at the first handshake: the start of the `--listen` window.
struct ListenStart {
    at: Instant,
    stats: StatsSnapshot,
}

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> ExitCode {
    let mut opts = match parse_args(std::env::args().skip(1)) {
        Ok(opts) => opts,
        Err(why) => {
            if !why.is_empty() {
                eprintln!("iwez-mux-host: {why}");
            }
            eprintln!("{USAGE}");
            return ExitCode::from(2);
        }
    };
    if let Some(codec_vers) = opts.serve_fake_codec {
        return serve_fake_codec(&opts.socket, codec_vers).await;
    }
    let target = match Target::new(&opts.socket, opts.no_client_id, opts.exec_proxy.as_deref()) {
        Ok(target) => target,
        Err(why) => {
            eprintln!("iwez-mux-host: {why:#}");
            return ExitCode::from(2);
        }
    };
    if !opts.steps.is_empty() && target.socket.class != SocketClass::Throwaway {
        eprintln!(
            "iwez-mux-host: refusing scripted input and actions on {}: throwaway sockets only",
            target.socket.path.display()
        );
        return ExitCode::from(2);
    }
    let trace = match opts.trace.as_deref().map(TraceFile::create).transpose() {
        Ok(trace) => trace,
        Err(why) => {
            eprintln!("iwez-mux-host: {why:#}");
            return ExitCode::from(2);
        }
    };

    let client = MuxClient::new(ClientConfig {
        drop_mode: opts.drop_mode,
        pdu_trace: trace.as_ref().map(TraceFile::trace),
        ..Default::default()
    });
    for w in &opts.watches {
        client.subscribe(w.pane, w.lod, w.max_hz);
    }
    let step_flags = opts
        .steps
        .iter()
        .filter(|s| !matches!(s.kind, StepKind::Flush))
        .count();
    let mut script = Script::new(std::mem::take(&mut opts.steps));
    println!(
        "# iwez-mux-host socket={} canonical={} class={} transport={} decode={:?} secs={} watch={} listen={} trace={} steps={}",
        target.socket.path.display(),
        target.socket.canonical.display(),
        match target.socket.class {
            SocketClass::Throwaway => "throwaway",
            SocketClass::Affirmed => "affirmed-no-client-id",
        },
        match &target.transport {
            Transport::Unix => "unix".to_owned(),
            Transport::ExecProxy { wezterm } => format!("exec-proxy:{}", wezterm.display()),
        },
        opts.drop_mode,
        opts.secs.as_secs_f64(),
        opts.watches.len(),
        opts.listen,
        opts.trace.as_deref().map(|p| p.display().to_string()).unwrap_or_else(|| "-".into()),
        step_flags,
    );

    let t0 = Instant::now();
    let cpu0 = cpu_seconds();
    let Some(deadline) = tokio::time::Instant::now().checked_add(opts.secs) else {
        eprintln!("iwez-mux-host: --secs {} is too large", opts.secs.as_secs_f64());
        return ExitCode::from(2);
    };
    // One connection attempt: connect, then run a session to its end (`None` if connect failed).
    let spawn_attempt = || {
        let client = Arc::clone(&client);
        let target = target.clone();
        let trace = trace.clone();
        tokio::spawn(async move {
            match target.connect().await {
                Ok(conn) => {
                    if let Some(trace) = &trace {
                        trace.session_start(&conn.description);
                    }
                    println!("# session start {}", conn.description);
                    Some(conn.run(&client).await)
                }
                Err(why) => {
                    println!("# connect failed: {why:#}");
                    None
                }
            }
        })
    };

    let mut listen_start: Option<ListenStart> = None;
    let mut handshakes = 0u32;
    let mut scrollback_sent: Vec<u64> = Vec::new();
    // Like the app, every image a frame places is asked for once (§5.1).
    let mut images_requested: HashSet<u64> = HashSet::new();
    // Set once the run has ended: events drained after that finish the awaited step at most.
    let run_over = std::cell::Cell::new(false);
    let mut on_event = |event: Event| {
        match &event {
            Event::Handshake { .. } => {
                handshakes += 1;
                if listen_start.is_none() {
                    listen_start = Some(ListenStart {
                        at: Instant::now(),
                        stats: client.stats(),
                    });
                }
            }
            Event::Frame { pane, bytes } => {
                let frame = proto::PaneFrame::decode(bytes).ok();
                if let Some(frame) = &frame {
                    for placement in frame.rows_data.iter().flat_map(|r| &r.images) {
                        if images_requested.insert(placement.image) {
                            client.request_image(*pane, placement.image);
                            println!(
                                "# image request pane={pane} id={:016x}",
                                placement.image
                            );
                        }
                    }
                }
                if let (Some(count), Some(frame)) = (opts.scrollbacks.get(pane), &frame) {
                    if !scrollback_sent.contains(pane)
                        && frame.flags & proto::FRAME_FULL != 0
                        && frame.flags & proto::FRAME_SCROLLBACK == 0
                    {
                        client.scrollback(*pane, frame.top, *count);
                        scrollback_sent.push(*pane);
                        println!(
                            "# scrollback request pane={pane} before_row={} count={count}",
                            frame.top
                        );
                    }
                }
            }
            _ => {}
        }
        if opts.listen {
            match &event {
                Event::Ingest(s) => println!(
                    "# ingest t={:.0}s {:.0} B/s {:.1} msg/s",
                    t0.elapsed().as_secs_f64(),
                    s.bytes_per_s,
                    s.messages_per_s
                ),
                Event::Handshake { .. } => println!("{}", describe_event(&event)),
                _ => {}
            }
        } else {
            println!("{}", describe_event(&event));
        }
        if run_over.get() {
            script.stop();
        }
        script.on_event(&event, &client, &target, trace.as_ref());
    };

    let is_handshake = |event: &Event| matches!(event, Event::Handshake { .. });
    let mut attempt_task = spawn_attempt();
    let mut attempt_live = true;
    let mut reconnect_at: Option<tokio::time::Instant> = None;
    let mut attempt: u32 = 0;
    // Whether the current attempt's session passed the codec gate (its Handshake was delivered).
    let mut session_handshook = false;
    let mut last_end: Option<SessionEnd> = None;
    loop {
        tokio::select! {
            event = client.next_event() => {
                session_handshook |= is_handshake(&event);
                on_event(event);
            }
            end = &mut attempt_task, if attempt_live => {
                attempt_live = false;
                let end = end.ok().flatten();
                let terminal =
                    matches!(end, Some(SessionEnd::CodecMismatch { .. } | SessionEnd::Closed));
                let ends_run =
                    terminal || !opts.reconnect || tokio::time::Instant::now() >= deadline;
                run_over.set(ends_run);
                // A session publishes all its events before `run_session` returns, so after this
                // drain `session_handshook` is exact for the session that just ended.
                while let Some(event) = client.try_next_event() {
                    session_handshook |= is_handshake(&event);
                    on_event(event);
                }
                if let Some(end) = &end {
                    println!("# session end {}", describe_end(end));
                }
                if end.is_some() {
                    last_end = end;
                }
                if ends_run {
                    break;
                }
                // §4.6: retry at once after a session that got through the handshake, else back off.
                attempt = if std::mem::take(&mut session_handshook) {
                    0
                } else {
                    attempt.saturating_add(1)
                };
                let delay = reconnect_delay(attempt);
                let at = tokio::time::Instant::now() + delay;
                if at >= deadline {
                    break;
                }
                println!("# reconnect attempt={attempt} delay_ms={}", delay.as_millis());
                reconnect_at = Some(at);
            }
            _ = tokio::time::sleep_until(reconnect_at.unwrap_or(deadline)), if reconnect_at.is_some() => {
                reconnect_at = None;
                attempt_task = spawn_attempt();
                attempt_live = true;
            }
            _ = tokio::time::sleep_until(deadline) => break,
            _ = tokio::signal::ctrl_c() => {
                println!("# interrupted");
                break;
            }
        }
    }
    run_over.set(true);
    if attempt_live {
        client.close();
        match tokio::time::timeout(Duration::from_secs(5), &mut attempt_task).await {
            Ok(end) => {
                if let Some(end) = end.ok().flatten() {
                    println!("# session end {}", describe_end(&end));
                    last_end = Some(end);
                }
            }
            Err(_) => {
                println!("# the session did not end within 5 s of close()");
                attempt_task.abort();
            }
        }
    }
    while let Some(event) = client.try_next_event() {
        on_event(event);
    }

    let stats = client.stats();
    if opts.listen {
        let (bytes, msgs, secs) = match &listen_start {
            Some(start) => (
                stats.bytes_in - start.stats.bytes_in,
                stats.pdus_in - start.stats.pdus_in,
                start.at.elapsed().as_secs_f64(),
            ),
            None => (0, 0, t0.elapsed().as_secs_f64()),
        };
        let secs = secs.max(1e-3);
        println!(
            "# listen summary {bytes} B {:.0} B/s {:.1} msg/s",
            bytes as f64 / secs,
            msgs as f64 / secs
        );
    }
    println!(
        "# stats elapsed={:.1}s cpu={:.2}s handshakes={handshakes} {}",
        t0.elapsed().as_secs_f64(),
        cpu_seconds() - cpu0,
        describe_stats(&stats)
    );
    if !script.done {
        println!("# steps left {}", script.left());
    }
    match last_end {
        Some(SessionEnd::CodecMismatch { .. }) => ExitCode::from(3),
        _ if handshakes == 0 => ExitCode::from(1),
        _ if !script.done || script.failures > 0 => ExitCode::from(4),
        _ => ExitCode::SUCCESS,
    }
}

/// `--serve-fake-codec`: a fake mux on a new throwaway socket, one thread per connection, until
/// SIGTERM or SIGINT; then the socket file is removed.
async fn serve_fake_codec(socket: &Path, codec_vers: usize) -> ExitCode {
    use tokio::signal::unix::{signal, SignalKind};
    let bound = throwaway_bind_path(socket).and_then(|path| {
        let listener = std::os::unix::net::UnixListener::bind(&path)
            .map_err(|e| anyhow::anyhow!("binding {}: {e}", path.display()))?;
        Ok((path, listener))
    });
    let (path, listener) = match bound {
        Ok(bound) => bound,
        Err(why) => {
            eprintln!(
                "iwez-mux-host: refusing to serve on {}: {why:#}",
                socket.display()
            );
            return ExitCode::from(2);
        }
    };
    let (mut term, mut int) = match (
        signal(SignalKind::terminate()),
        signal(SignalKind::interrupt()),
    ) {
        (Ok(term), Ok(int)) => (term, int),
        _ => {
            eprintln!("iwez-mux-host: cannot install signal handlers");
            let _ = std::fs::remove_file(&path);
            return ExitCode::from(2);
        }
    };
    println!(
        "# fake-codec listening {} codec={codec_vers} version={FAKE_CODEC_VERSION_STRING:?}",
        path.display()
    );
    std::thread::spawn(move || {
        for (index, stream) in listener.incoming().enumerate() {
            let n = index + 1;
            match stream {
                Ok(stream) => {
                    println!("# fake-codec connection {n} accepted");
                    std::thread::spawn(move || {
                        let traffic = Mutex::new(Vec::new());
                        serve_fake_codec_connection(stream, codec_vers, &traffic);
                        println!(
                            "# fake-codec connection {n} closed; traffic {:?}",
                            traffic.into_inner()
                        );
                    });
                }
                Err(e) => println!("# fake-codec accept failed: {e}"),
            }
        }
    });
    tokio::select! {
        _ = term.recv() => println!("# fake-codec stopping on SIGTERM"),
        _ = int.recv() => println!("# fake-codec stopping on SIGINT"),
    }
    let _ = std::fs::remove_file(&path);
    ExitCode::SUCCESS
}
