//! `iwez-mux` contract tests against a throwaway `wezterm-mux-server` (DESIGN §12.1; the action,
//! input and allowlist items are milestone M1). Run them with `make test-throwaway`
//! (scripts/test-throwaway.sh), which brings up the throwaway, sets IWEZ_TEST_SOCK and
//! IWEZ_TEST_DIR, and runs `cargo test -p iwez-mux-host -- --include-ignored --test-threads=1`.
//! They must run one at a time: `mux_restart_drops_marks` restarts the shared mux.
//!
//! Each test creates its own fixture panes and kills them when it ends. These sends to the mux are
//! allowed only because it is a throwaway (DESIGN §9): `wezterm cli --no-auto-start` `spawn`,
//! `split-pane`, `set-tab-title`, `rename-workspace`, `activate-pane`, `zoom-pane`, `send-text
//! --no-paste` (a `cd` typed into a fixture shell) and `kill-pane`, and `scripts/throwaway.sh
//! restart-mux`, which restarts the mux. The client under test sends the seven §4.3 read PDUs, and
//! in the input and action tests (§6.6, §7.10, §10.6) typing into the `keys.pl` fixture,
//! wheel-only `SendMouseEvent` to the mouse-grabbing `mouse.pl` fixture (§7.3), and actions
//! (resize to phone included) on fixture panes, tabs and workspaces.
use iwez_mux::codec::{DecodedPdu, Pdu};
use iwez_mux::iwez_proto as proto;
use iwez_mux::{
    ActionOutcome, ActionRequest, ClientConfig, DropMode, Event, InputRequest, KeyMods, KeyName,
    MuxClient, SessionEnd, SplitDirection, WheelDirection, CODEC_VERSION, FIRST_SERIAL,
};
use iwez_mux_host::{
    describe_event, parse_trace_line, pdu_class, serve_fake_codec_connection, spawn_session,
    throwaway_canonical, EventLog, FakeCodecTraffic, Logged, MemoryTrace, Target, READ_PDUS,
    THROWAWAY_PREFIX,
};
use parking_lot::Mutex;
use std::collections::BTreeMap;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::watch;
use tokio::task::JoinHandle;

const NEEDS: &str = "needs a throwaway mux: make test-throwaway";
const WAIT: Duration = Duration::from_secs(10);
const WEZTERM: &str = "/opt/homebrew/bin/wezterm";
const PERL: &str = "/usr/bin/perl";

static COUNTER: AtomicU64 = AtomicU64::new(0);
fn unique() -> String {
    format!(
        "{}-{}",
        std::process::id(),
        COUNTER.fetch_add(1, Ordering::Relaxed)
    )
}

// ---------------------------------------------------------------- the throwaway mux

struct Throwaway {
    dir: PathBuf,
    sock: PathBuf,
}

fn throwaway() -> Throwaway {
    let sock = PathBuf::from(
        std::env::var("IWEZ_TEST_SOCK")
            .unwrap_or_else(|_| panic!("IWEZ_TEST_SOCK is not set; {NEEDS}")),
    );
    assert!(
        sock.to_str()
            .is_some_and(|s| s.starts_with(THROWAWAY_PREFIX)),
        "IWEZ_TEST_SOCK={} does not start with {THROWAWAY_PREFIX}; refusing",
        sock.display()
    );
    throwaway_canonical(&sock)
        .unwrap_or_else(|e| panic!("IWEZ_TEST_SOCK is not a throwaway socket: {e:#}"));
    let dir = match std::env::var("IWEZ_TEST_DIR") {
        Ok(dir) => PathBuf::from(dir),
        Err(_) => sock.parent().expect("socket has a directory").to_owned(),
    };
    assert_eq!(
        sock.parent(),
        Some(dir.as_path()),
        "IWEZ_TEST_SOCK must be IWEZ_TEST_DIR/sock"
    );
    Throwaway { dir, sock }
}

impl Throwaway {
    /// `wezterm cli --no-auto-start ARGS` against this throwaway only; panics on failure.
    fn cli(&self, args: &[&str]) -> String {
        self.try_cli(args)
            .unwrap_or_else(|e| panic!("wezterm cli {args:?}: {e}"))
    }

    fn try_cli(&self, args: &[&str]) -> Result<String, String> {
        let out = self.cli_output(&self.sock, args);
        if !out.status.success() {
            return Err(format!(
                "{}: {}",
                out.status,
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
    }

    /// `wezterm cli --no-auto-start ARGS` with `sock` as WEZTERM_UNIX_SOCKET: this throwaway's
    /// socket or a [`Relay`] to it, whatever the exit status.
    fn cli_output(&self, sock: &Path, args: &[&str]) -> Output {
        assert!(
            sock.starts_with(&self.dir),
            "{} is not inside the throwaway",
            sock.display()
        );
        Command::new(WEZTERM)
            .env_remove("WEZTERM_UNIX_SOCKET")
            .env_remove("WEZTERM_CONFIG_FILE")
            .env_remove("WEZTERM_PANE")
            .env("WEZTERM_UNIX_SOCKET", sock)
            .env("HOME", self.dir.join("home"))
            .arg("--config-file")
            .arg(self.dir.join("wezterm.lua"))
            .args(["cli", "--no-auto-start"])
            .args(args)
            .output()
            .unwrap_or_else(|e| panic!("running wezterm cli {args:?}: {e}"))
    }

    /// `cli ARGS` as JSON, reshaped by `perl -MJSON::PP -e SCRIPT` into tab-separated lines.
    fn cli_json(&self, args: &[&str], script: &str) -> Vec<Vec<String>> {
        let json = self.cli(args);
        let mut perl = Command::new(PERL)
            .args(["-MJSON::PP", "-e", script])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        perl.stdin
            .take()
            .unwrap()
            .write_all(json.as_bytes())
            .unwrap();
        let out = perl.wait_with_output().unwrap();
        assert!(out.status.success(), "perl over {args:?} failed: {json}");
        String::from_utf8(out.stdout)
            .unwrap()
            .lines()
            .map(|l| l.split('\t').map(str::to_owned).collect())
            .collect()
    }

    /// Every pane as `wezterm cli list --format json` shows it.
    fn list(&self) -> Vec<Listed> {
        const SCRIPT: &str = r#"binmode STDOUT, ':utf8';
            for my $p (@{decode_json(join '', <STDIN>)}) {
              print join("\t", $p->{window_id}, $p->{tab_id}, $p->{pane_id}, $p->{workspace},
                ($p->{is_active} ? 1 : 0), ($p->{is_zoomed} ? 1 : 0), $p->{size}{cols},
                $p->{size}{rows}, $p->{left_col}, $p->{top_row}, $p->{tab_title}, $p->{cwd}), "\n";
            }"#;
        self.cli_json(&["list", "--format", "json"], SCRIPT)
            .into_iter()
            .map(|f| {
                let n = |i: usize| f[i].parse::<u64>().unwrap();
                Listed {
                    window: n(0),
                    tab: n(1),
                    pane: n(2),
                    workspace: f[3].clone(),
                    active: f[4] == "1",
                    zoomed: f[5] == "1",
                    cols: n(6),
                    rows: n(7),
                    left_col: n(8),
                    top_row: n(9),
                    tab_title: f[10].clone(),
                    cwd: f.get(11).cloned().unwrap_or_default(),
                }
            })
            .collect()
    }

    fn listed(&self, pane: u64) -> Option<Listed> {
        self.list().into_iter().find(|p| p.pane == pane)
    }

    /// Polls `list` until `pane` is listed and matches `pred`; panics after [`WAIT`].
    async fn wait_listed(&self, pane: u64, what: &str, pred: impl Fn(&Listed) -> bool) -> Listed {
        let deadline = Instant::now() + WAIT;
        loop {
            let now = self.listed(pane);
            match now {
                Some(p) if pred(&p) => return p,
                _ if Instant::now() > deadline => {
                    panic!("pane {pane}: timed out waiting for {what}; listed: {now:?}")
                }
                _ => tokio::time::sleep(Duration::from_millis(100)).await,
            }
        }
    }

    /// Polls `list` until `pane` is gone; panics after [`WAIT`].
    async fn wait_unlisted(&self, pane: u64) {
        let deadline = Instant::now() + WAIT;
        while self.listed(pane).is_some() {
            assert!(Instant::now() < deadline, "pane {pane} is still listed");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    /// `wezterm cli list-clients --format json`: each client's hostname and focused pane.
    fn clients(&self) -> Vec<(String, Option<u64>)> {
        const SCRIPT: &str = r#"binmode STDOUT, ':utf8';
            for my $c (@{decode_json(join '', <STDIN>)}) {
              print join("\t", $c->{hostname}, $c->{focused_pane_id} // '-'), "\n";
            }"#;
        self.cli_json(&["list-clients", "--format", "json"], SCRIPT)
            .into_iter()
            .map(|f| (f[0].clone(), f[1].parse().ok()))
            .collect()
    }

    /// The bytes a `keys.pl` pane received so far, from its `k<hex>` lines (screen and scrollback).
    fn keys_received(&self, pane: u64) -> Vec<u8> {
        self.cli(&[
            "get-text",
            "--pane-id",
            &pane.to_string(),
            "--start-line",
            "-3500",
        ])
        .lines()
        .filter_map(|l| {
            let hex = l.strip_prefix('k')?.get(..2)?;
            u8::from_str_radix(hex, 16).ok()
        })
        .collect()
    }

    /// Polls until the `keys.pl` pane `pane` has received exactly `want`; panics on a mismatch
    /// that is not a prefix of `want`, or after [`WAIT`].
    async fn wait_keys(&self, pane: u64, want: &[u8]) {
        let deadline = Instant::now() + WAIT;
        loop {
            let got = self.keys_received(pane);
            if got == want {
                return;
            }
            assert!(
                want.starts_with(&got) && Instant::now() < deadline,
                "pane {pane} received\n  {}\nwant\n  {}",
                cat_v(&got),
                cat_v(want)
            );
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    /// A `keys.pl` pane in a new window of workspace `contract`, once it is in raw mode.
    async fn spawn_keys(&self) -> FixturePane<'_> {
        let pane = self.spawn_fixture("keys.pl", &[]);
        let deadline = Instant::now() + WAIT;
        while !self
            .cli(&["get-text", "--pane-id", &pane.id.to_string()])
            .contains("keys ready")
        {
            assert!(Instant::now() < deadline, "keys.pl never became ready");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        pane
    }

    /// A `mouse.pl` pane in a new window of workspace `contract`, once it grabbed the mouse.
    async fn spawn_mouse(&self) -> FixturePane<'_> {
        let pane = self.spawn_fixture("mouse.pl", &[]);
        let deadline = Instant::now() + WAIT;
        while !self
            .cli(&["get-text", "--pane-id", &pane.id.to_string()])
            .contains("mouse ready")
        {
            assert!(Instant::now() < deadline, "mouse.pl never became ready");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        pane
    }

    /// A fresh directory in the throwaway, as its canonical path (a pane's cwd resolves symlinks).
    fn fresh_dir(&self) -> String {
        let dir = self.dir.join(format!("dir-{}", unique()));
        std::fs::create_dir(&dir).unwrap();
        std::fs::canonicalize(&dir)
            .unwrap()
            .to_str()
            .unwrap()
            .to_owned()
    }

    /// A new window running the default program in workspace `workspace`.
    fn spawn_window(&self, workspace: &str) -> FixturePane<'_> {
        let id = self
            .cli(&["spawn", "--new-window", "--workspace", workspace])
            .parse()
            .expect("pane id");
        FixturePane { t: self, id }
    }

    /// The copy of `fixtures/<name>` that scripts/throwaway.sh placed in the throwaway directory,
    /// so every fixture process names the throwaway in its argv.
    fn fixture(&self, name: &str) -> String {
        let path = self.dir.join("fixtures").join(name);
        assert!(
            path.is_file(),
            "{} is missing; bring the throwaway up with scripts/throwaway.sh",
            path.display()
        );
        path.display().to_string()
    }

    /// Spawns `perl <dir>/fixtures/<script> ARGS` in a new window of workspace `contract`.
    fn spawn_fixture(&self, script: &str, args: &[&str]) -> FixturePane<'_> {
        let script = self.fixture(script);
        let mut argv = vec![
            "spawn",
            "--new-window",
            "--workspace",
            "contract",
            "--",
            PERL,
            script.as_str(),
        ];
        argv.extend_from_slice(args);
        let id = self.cli(&argv).parse().expect("spawn prints the pane id");
        FixturePane { t: self, id }
    }

    /// Spawns the default program (idle bash) in a new window of workspace `contract`.
    fn spawn_shell(&self) -> FixturePane<'_> {
        self.spawn_window("contract")
    }

    /// A fresh path for a fixture's `--go` file.
    fn go_file(&self) -> PathBuf {
        self.dir.join(format!("go-{}", unique()))
    }

    /// Restarts the mux under the same directory (scripts/throwaway.sh restart-mux).
    fn restart_mux(&self) {
        let name = self
            .dir
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.strip_prefix("iwez-"))
            .expect("the throwaway directory is /tmp/iwez-<name>");
        let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../scripts/throwaway.sh");
        let out = Command::new("/bin/bash")
            .arg(script)
            .args(["restart-mux", "--name", name])
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "throwaway.sh restart-mux failed: {}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
    }
}

/// One pane of `wezterm cli list --format json`.
#[derive(Clone, Debug)]
struct Listed {
    window: u64,
    tab: u64,
    pane: u64,
    workspace: String,
    active: bool,
    zoomed: bool,
    cols: u64,
    rows: u64,
    left_col: u64,
    top_row: u64,
    tab_title: String,
    /// A `file://` URL.
    cwd: String,
}

/// `cat -v` of `bytes`, for failure messages.
fn cat_v(bytes: &[u8]) -> String {
    let mut out = String::new();
    for &b in bytes {
        if b >= 0x80 {
            out.push_str("M-");
        }
        match b & 0x7f {
            0x7f => out.push_str("^?"),
            c if c < 0x20 => {
                out.push('^');
                out.push(char::from(c + 0x40));
            }
            c => out.push(char::from(c)),
        }
    }
    out
}

fn touch(path: &Path) {
    std::fs::write(path, b"go").unwrap();
}

/// A pane this test created; killed when dropped.
struct FixturePane<'a> {
    t: &'a Throwaway,
    id: u64,
}

impl Drop for FixturePane<'_> {
    fn drop(&mut self) {
        let _ = self
            .t
            .try_cli(&["kill-pane", "--pane-id", &self.id.to_string()]);
    }
}

// ---------------------------------------------------------------- sessions

struct Live {
    client: Arc<MuxClient>,
    log: EventLog,
    session: Option<JoinHandle<SessionEnd>>,
}

async fn connect(client: &Arc<MuxClient>, sock: &Path) -> JoinHandle<SessionEnd> {
    let conn = Target::new(sock, false, None)
        .unwrap()
        .connect()
        .await
        .unwrap();
    spawn_session(Arc::clone(client), conn)
}

/// A client with one session on `sock`, after its handshake and first model.
async fn live_on(sock: &Path, cfg: ClientConfig) -> Live {
    let client = MuxClient::new(cfg);
    let log = EventLog::start(Arc::clone(&client));
    let session = connect(&client, sock).await;
    let mut live = Live {
        client,
        log,
        session: Some(session),
    };
    live.await_session_start(0).await;
    live
}

async fn live(t: &Throwaway, cfg: ClientConfig) -> Live {
    live_on(&t.sock, cfg).await
}

fn config(drop_mode: DropMode) -> ClientConfig {
    ClientConfig {
        drop_mode,
        pdu_trace: None,
        ..Default::default()
    }
}

impl Live {
    /// Waits for the handshake and the first model at or after `from`; returns the model's position.
    async fn await_session_start(&mut self, from: usize) -> usize {
        let (h, _) = self
            .log
            .wait_for(from, WAIT, |e| matches!(e, Event::Handshake { .. }))
            .await
            .unwrap_or_else(|| panic!("no handshake; events: {}", self.dump(from)));
        let (m, _) = self
            .log
            .wait_for(h, WAIT, |e| matches!(e, Event::Model { .. }))
            .await
            .unwrap_or_else(|| panic!("no model after the handshake; events: {}", self.dump(from)));
        m
    }

    /// Starts a new session on `sock` after the previous one ended.
    async fn reconnect(&mut self, sock: &Path) -> usize {
        let from = self.log.len();
        self.session = Some(connect(&self.client, sock).await);
        self.await_session_start(from).await;
        from
    }

    /// Waits for the live session to end on its own.
    async fn session_end(&mut self) -> SessionEnd {
        let session = self.session.take().expect("a session is running");
        tokio::time::timeout(WAIT, session)
            .await
            .expect("the session did not end")
            .expect("session task")
    }

    async fn close(mut self) -> SessionEnd {
        self.client.close();
        self.session_end().await
    }

    async fn wait(
        &self,
        from: usize,
        what: &str,
        pred: impl FnMut(&Event) -> bool,
    ) -> (usize, Logged) {
        match self.log.wait_for(from, WAIT, pred).await {
            Some(found) => found,
            None => panic!(
                "timed out waiting for {what}; events since {from}: {}",
                self.dump(from)
            ),
        }
    }

    /// Waits until the model contains `pane`; returns the position of that model.
    async fn wait_pane_known(&self, from: usize, pane: u64) -> usize {
        self.wait(from, &format!("a model with pane {pane}"), |e| {
            model_pane_ids(e).is_some_and(|ids| ids.contains(&pane))
        })
        .await
        .0
    }

    fn dump(&self, from: usize) -> String {
        let events = self.log.since(from);
        let skip = events.len().saturating_sub(60);
        let mut out = format!("({} events, last {})", events.len(), events.len() - skip);
        for e in &events[skip..] {
            out.push_str("\n  ");
            out.push_str(&describe_event(&e.event));
        }
        out
    }
}

fn model_pane_ids(e: &Event) -> Option<Vec<u64>> {
    match e {
        Event::Model { workspaces, .. } => Some(
            workspaces
                .iter()
                .flat_map(|w| &w.tabs)
                .flat_map(|t| &t.panes)
                .map(|p| p.pane_id)
                .collect(),
        ),
        _ => None,
    }
}

fn frame(e: &Event, pane: u64) -> Option<proto::PaneFrame> {
    match e {
        Event::Frame { pane: p, bytes } if *p == pane => Some(
            proto::PaneFrame::decode(bytes)
                .unwrap_or_else(|err| panic!("undecodable frame for pane {pane}: {err}")),
        ),
        _ => None,
    }
}

fn is_live_full(e: &Event, pane: u64) -> bool {
    frame(e, pane)
        .is_some_and(|f| f.flags & proto::FRAME_FULL != 0 && f.flags & proto::FRAME_SCROLLBACK == 0)
}

fn activity(e: &Event) -> Option<&proto::PaneActivity> {
    match e {
        Event::Activity(a) => Some(a),
        _ => None,
    }
}

/// Asserts that the first live FULL frame of `pane` at or after `from` has a Palette for `pane`
/// before it, also at or after `from`; returns the frame's position.
async fn assert_palette_before_full(live: &Live, from: usize, pane: u64) -> usize {
    let (full_at, _) = live
        .wait(from, &format!("a FULL frame for pane {pane}"), |e| {
            is_live_full(e, pane)
        })
        .await;
    let palette_at = live.log.since(from)[..full_at - from]
        .iter()
        .position(|l| matches!(l.event, Event::Palette { pane: p, .. } if p == pane));
    assert!(
        palette_at.is_some(),
        "no Palette for pane {pane} before its FULL frame at {full_at}; events: {}",
        live.dump(from)
    );
    full_at
}

// ---------------------------------------------------------------- relay

/// A unix-socket relay between a client and the throwaway mux. `cut()` drops every open
/// connection; new connections are accepted afterwards. Records the client→mux bytes of each
/// connection, in accept order.
struct Relay {
    path: PathBuf,
    generation: watch::Sender<u64>,
    connections: Arc<Mutex<Vec<Relayed>>>,
    accept: JoinHandle<()>,
}

/// One relayed connection.
struct Relayed {
    /// Every byte the client wrote.
    to_mux: Vec<u8>,
    /// Until either side closes or the relay cuts it.
    open: bool,
}

impl Relay {
    fn start(t: &Throwaway) -> Relay {
        let path = t.dir.join(format!("relay-{}.sock", unique()));
        let _ = std::fs::remove_file(&path);
        let listener = tokio::net::UnixListener::bind(&path).unwrap();
        let (generation, gen_rx) = watch::channel(0u64);
        let connections = Arc::new(Mutex::new(Vec::<Relayed>::new()));
        let upstream = t.sock.clone();
        let all = Arc::clone(&connections);
        let accept = tokio::spawn(async move {
            loop {
                let Ok((down, _)) = listener.accept().await else {
                    return;
                };
                let Ok(up) = tokio::net::UnixStream::connect(&upstream).await else {
                    continue;
                };
                let mut cut = gen_rx.clone();
                cut.borrow_and_update();
                let index = {
                    let mut all = all.lock();
                    all.push(Relayed {
                        to_mux: Vec::new(),
                        open: true,
                    });
                    all.len() - 1
                };
                let all = Arc::clone(&all);
                tokio::spawn(async move {
                    let (mut down_r, mut down_w) = down.into_split();
                    let (mut up_r, mut up_w) = up.into_split();
                    let client_to_mux = async {
                        let mut buf = vec![0u8; 64 * 1024];
                        loop {
                            let n = match down_r.read(&mut buf).await {
                                Ok(0) | Err(_) => break,
                                Ok(n) => n,
                            };
                            all.lock()[index].to_mux.extend_from_slice(&buf[..n]);
                            if up_w.write_all(&buf[..n]).await.is_err() {
                                break;
                            }
                        }
                    };
                    let mux_to_client = tokio::io::copy(&mut up_r, &mut down_w);
                    tokio::select! {
                        _ = client_to_mux => {}
                        _ = mux_to_client => {}
                        _ = cut.changed() => {}
                    }
                    all.lock()[index].open = false;
                });
            }
        });
        Relay {
            path,
            generation,
            connections,
            accept,
        }
    }

    fn cut(&self) {
        self.generation.send_modify(|g| *g += 1);
    }

    fn connection_count(&self) -> usize {
        self.connections.lock().len()
    }

    /// Each connection's client→mux bytes, once every connection has closed (panics after
    /// [`WAIT`]): only then is each record complete.
    async fn closed_connections(&self) -> Vec<Vec<u8>> {
        let deadline = Instant::now() + WAIT;
        loop {
            {
                let all = self.connections.lock();
                if all.iter().all(|c| !c.open) {
                    return all.iter().map(|c| c.to_mux.clone()).collect();
                }
            }
            assert!(
                Instant::now() < deadline,
                "a relayed connection is still open"
            );
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }
}

impl Drop for Relay {
    fn drop(&mut self) {
        self.accept.abort();
        self.cut();
        let _ = std::fs::remove_file(&self.path);
    }
}

// ---------------------------------------------------------------- handshake and codec gate

/// The WezTerm revision the build pins (`REV=` in scripts/fetch-wezterm.sh), shortened to the
/// eight hex digits that end WezTerm's version string.
fn pinned_wezterm_rev() -> String {
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../scripts/fetch-wezterm.sh");
    let text =
        std::fs::read_to_string(&script).unwrap_or_else(|e| panic!("{}: {e}", script.display()));
    let rev = text
        .lines()
        .find_map(|l| l.strip_prefix("REV="))
        .unwrap_or_else(|| panic!("no REV= line in {}", script.display()));
    assert!(
        rev.len() >= 8 && rev.bytes().all(|b| b.is_ascii_hexdigit()),
        "REV={rev:?} is not a commit id"
    );
    rev[..8].to_owned()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn handshake_comes_first_then_the_model() {
    let t = throwaway();
    let live = live(&t, config(DropMode::HeadOnly)).await;
    let events = live.log.since(0);
    match &events[0].event {
        Event::Handshake { codec, version } => {
            assert_eq!(*codec as usize, CODEC_VERSION);
            // DESIGN §12.1: the throwaway server runs the pinned revision.
            let rev = pinned_wezterm_rev();
            assert!(
                version.ends_with(&format!("-{rev}")),
                "the mux reports version {version:?}, not the pinned revision {rev}"
            );
        }
        other => panic!(
            "first event is not the handshake: {}",
            describe_event(other)
        ),
    }
    let model = events.iter().find_map(|l| match &l.event {
        Event::Model { workspaces, .. } => Some(workspaces.clone()),
        _ => None,
    });
    let workspaces = model.expect("a model");
    let names: Vec<&str> = workspaces.iter().map(|w| w.name.as_str()).collect();
    for want in ["default", "iWez", "notes"] {
        assert!(
            names.contains(&want),
            "workspace {want} missing from {names:?}"
        );
    }
    let iwez = workspaces.iter().find(|w| w.name == "iWez").unwrap();
    let titles: Vec<&str> = iwez.tabs.iter().map(|t| t.title.as_str()).collect();
    assert!(
        titles.contains(&"relay") && titles.contains(&"status"),
        "iWez tab titles {titles:?}"
    );
    assert!(
        iwez.tabs.iter().any(|t| t.panes.len() == 2),
        "the split relay tab has two panes"
    );

    let from = live.log.len();
    live.client.probe(7);
    let (_, reply) = live
        .wait(from, "ProbeReply 7", |e| {
            matches!(e, Event::ProbeReply { id: 7, .. })
        })
        .await;
    let Event::ProbeReply { rtt_ms, .. } = reply.event else {
        unreachable!()
    };
    assert!((0.0..5000.0).contains(&rtt_ms), "rtt {rtt_ms}");
    assert!(matches!(live.close().await, SessionEnd::Closed));
}

/// The shared fake mux (codec 46) on `path`, for one connection; returns its traffic in order.
fn fake_codec_46_server(path: &Path) -> std::thread::JoinHandle<Vec<FakeCodecTraffic>> {
    let listener = std::os::unix::net::UnixListener::bind(path).unwrap();
    std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let traffic = Mutex::new(Vec::new());
        serve_fake_codec_connection(stream, 46, &traffic);
        traffic.into_inner()
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn codec_gate_ends_the_session_with_a_typed_mismatch_and_no_model() {
    let t = throwaway();
    let path = t.dir.join(format!("fake-codec-{}.sock", unique()));
    let server = fake_codec_46_server(&path);
    let client = MuxClient::new(config(DropMode::HeadOnly));
    let log = EventLog::start(Arc::clone(&client));
    let session = connect(&client, &path).await;
    let end = tokio::time::timeout(WAIT, session)
        .await
        .expect("the session did not end")
        .unwrap();
    assert!(
        matches!(end, SessionEnd::CodecMismatch { server_version: 46 }),
        "session end: {}",
        iwez_mux_host::describe_end(&end)
    );
    tokio::time::sleep(Duration::from_millis(300)).await;
    for l in log.since(0) {
        assert!(
            !matches!(
                l.event,
                Event::Model { .. } | Event::Handshake { .. } | Event::Frame { .. }
            ),
            "published after a codec mismatch: {}",
            describe_event(&l.event)
        );
    }
    drop(log);
    let _ = std::fs::remove_file(&path);
    let traffic = server.join().unwrap();
    let received: Vec<&str> = traffic
        .iter()
        .filter_map(|t| match t {
            FakeCodecTraffic::Received(name) => Some(*name),
            FakeCodecTraffic::Replied(_) => None,
        })
        .collect();
    assert_eq!(
        received.first(),
        Some(&"GetCodecVersion"),
        "first PDU; traffic: {traffic:?}"
    );
    assert!(
        received.iter().all(|n| READ_PDUS.contains(n)),
        "non-read PDUs sent: {traffic:?}"
    );
    // §4.3: the client sends ListPanes without waiting for the codec reply, and its answer
    // arrives first; the gate must hold it (no Model above) rather than never ask.
    let at = |item: FakeCodecTraffic| {
        traffic.iter().position(|t| *t == item).unwrap_or_else(|| {
            panic!("{item:?} missing from the fake server's traffic: {traffic:?}")
        })
    };
    let list_replied = at(FakeCodecTraffic::Replied("ListPanesResponse"));
    let codec_replied = at(FakeCodecTraffic::Replied("GetCodecVersionResponse"));
    assert!(
        at(FakeCodecTraffic::Received("ListPanes")) < list_replied && list_replied < codec_replied,
        "the ListPanes answer was not delivered before the codec answer: {traffic:?}"
    );
}

// ---------------------------------------------------------------- resync

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn resync_publishes_new_model_generations() {
    let t = throwaway();
    let live = live(&t, config(DropMode::HeadOnly)).await;
    let generation_at = |at: usize| match &live.log.since(at)[0].event {
        Event::Model { generation, .. } => *generation,
        other => panic!("not a model: {}", describe_event(other)),
    };
    // Each step acts about 1 s after a model, that is after a ListPanes answer, so the 10 s
    // periodic refresh is still ~9 s away: a model within 5 s comes from the mux's push for that
    // step (TabTitleChanged, then PaneRemoved; §4.4). The pause lets the pushes of the previous
    // step settle first.
    let settle = || tokio::time::sleep(Duration::from_secs(1));
    let took_at = |at: usize, since: Instant| live.log.since(at)[0].at - since;
    let from = live.log.len();
    let pane = t.spawn_shell();
    let spawned_at = live.wait_pane_known(from, pane.id).await;
    let g1 = generation_at(spawned_at);

    settle().await;
    let from = live.log.len();
    let titled = Instant::now();
    t.cli(&[
        "set-tab-title",
        "--pane-id",
        &pane.id.to_string(),
        "resync-title",
    ]);
    let (titled_at, _) = live
        .wait(from, "a model with the new tab title", |e| match e {
            Event::Model { workspaces, .. } => workspaces.iter().flat_map(|w| &w.tabs).any(|tab| {
                tab.title == "resync-title" && tab.panes.iter().any(|p| p.pane_id == pane.id)
            }),
            _ => false,
        })
        .await;
    let took = took_at(titled_at, titled);
    assert!(
        took < Duration::from_secs(5),
        "the new tab title reached the model only after {took:?}"
    );
    let g2 = generation_at(titled_at);
    assert!(
        g2 > g1,
        "generation {g2} after the title change is not above {g1}"
    );

    settle().await;
    let id = pane.id;
    let from = live.log.len();
    let killed = Instant::now();
    drop(pane);
    let (gone_at, _) = live
        .wait(from, "a model without the killed pane", |e| {
            model_pane_ids(e).is_some_and(|ids| !ids.contains(&id))
        })
        .await;
    let took = took_at(gone_at, killed);
    assert!(
        took < Duration::from_secs(5),
        "the killed pane left the model only after {took:?}"
    );
    assert!(generation_at(gone_at) > g2);
    live.close().await;
}

/// The pane with `pane` in a model event, if the model lists it.
fn model_pane(e: &Event, pane: u64) -> Option<proto::Pane> {
    match e {
        Event::Model { workspaces, .. } => workspaces
            .iter()
            .flat_map(|w| &w.tabs)
            .flat_map(|t| &t.panes)
            .find(|p| p.pane_id == pane)
            .cloned(),
        _ => None,
    }
}

/// The name of the workspace that lists `pane` in a model event.
fn model_workspace_of(e: &Event, pane: u64) -> Option<String> {
    match e {
        Event::Model { workspaces, .. } => workspaces
            .iter()
            .find(|w| {
                w.tabs
                    .iter()
                    .any(|t| t.panes.iter().any(|p| p.pane_id == pane))
            })
            .map(|w| w.name.clone()),
        _ => None,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn resync_follows_a_workspace_rename_at_once() {
    let t = throwaway();
    let old = format!("rename-src-{}", unique());
    let new = format!("rename-dst-{}", unique());
    let id: u64 = t
        .cli(&["spawn", "--new-window", "--workspace", &old])
        .parse()
        .expect("pane id");
    let pane = FixturePane { t: &t, id };
    let live = live(&t, config(DropMode::HeadOnly)).await;
    let known_at = live.wait_pane_known(0, pane.id).await;
    assert_eq!(
        model_workspace_of(&live.log.since(known_at)[0].event, pane.id).as_deref(),
        Some(old.as_str())
    );
    // The session listed the panes just now, so its 10 s refresh is not due for ~10 s: a model
    // with the new name within 5 s comes from the rename push itself (§4.4).
    let from = live.log.len();
    let renamed = Instant::now();
    t.cli(&["rename-workspace", "--workspace", &old, &new]);
    let (at, _) = live
        .wait(from, "a model with the renamed workspace", |e| {
            model_workspace_of(e, pane.id).as_deref() == Some(new.as_str())
        })
        .await;
    let took = live.log.since(at)[0].at - renamed;
    assert!(
        took < Duration::from_secs(5),
        "the renamed workspace reached the model only after {took:?}"
    );
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn periodic_resync_picks_up_a_cwd_change_the_mux_never_pushes() {
    let t = throwaway();
    let dir = t.dir.join(format!("cwd-{}", unique()));
    std::fs::create_dir(&dir).unwrap();
    let dir_name = dir.file_name().unwrap().to_str().unwrap().to_owned();
    let shell = t.spawn_shell();
    tokio::time::sleep(Duration::from_millis(500)).await;
    let live = live(&t, config(DropMode::HeadOnly)).await;
    let known_at = live.wait_pane_known(0, shell.id).await;
    let before = model_pane(&live.log.since(known_at)[0].event, shell.id).unwrap();
    assert!(
        !before.cwd.as_deref().unwrap_or("").contains(&dir_name),
        "cwd {:?} before the cd",
        before.cwd
    );
    // `cd` in a --norc bash: no OSC 7, no title change, no structural push. Only the 10 s
    // ListPanes refresh (§4.4) can carry the new cwd into the model (§7.1 names untitled tabs by
    // it). The mux reads the cwd from a cache it refreshes in the background on a stale read, so
    // allow two refresh periods.
    let from = live.log.len();
    let cd = format!("cd '{}'\n", dir.display());
    t.cli(&[
        "send-text",
        "--no-paste",
        "--pane-id",
        &shell.id.to_string(),
        &cd,
    ]);
    let found = live
        .log
        .wait_for(from, Duration::from_secs(25), |e| {
            model_pane(e, shell.id)
                .and_then(|p| p.cwd)
                .is_some_and(|cwd| cwd.contains(&dir_name))
        })
        .await;
    assert!(
        found.is_some(),
        "no model with cwd …/{dir_name} within 25 s of the cd; events: {}",
        live.dump(from)
    );
    live.close().await;
    drop(shell);
    let _ = std::fs::remove_dir(&dir);
}

// ---------------------------------------------------------------- subscriptions

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn subscription_starts_full_and_respects_max_hz() {
    let t = throwaway();
    let busy = t.spawn_fixture("busy.pl", &["400", "100"]);
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, busy.id).await;
    let from = live.log.len();
    live.client.subscribe(busy.id, proto::Lod::Full, 5.0);
    let (first_at, first) = live
        .wait(from, "the first frame", |e| frame(e, busy.id).is_some())
        .await;
    let f = frame(&first.event, busy.id).unwrap();
    assert!(
        f.flags & proto::FRAME_FULL != 0,
        "the first frame is not FULL (flags {})",
        f.flags
    );
    assert!(
        !f.rows_data.is_empty() && f.rows_data.len() <= f.rows as usize,
        "FULL frame rows {}",
        f.rows_data.len()
    );
    assert_palette_before_full(&live, from, busy.id).await;

    tokio::time::sleep(Duration::from_secs(4)).await;
    let window = Duration::from_secs(4);
    let frames: Vec<Instant> = live
        .log
        .since(first_at + 1)
        .iter()
        .filter(|l| frame(&l.event, busy.id).is_some() && l.at <= first.at + window)
        .map(|l| l.at)
        .collect();
    // Leading edge, then at most one frame per 1/max_hz.
    assert!(
        frames.len() <= 5 * 4 + 2,
        "{} frames in 4 s at max_hz 5",
        frames.len()
    );
    assert!(
        frames.len() >= 5,
        "only {} frames in 4 s from a busy pane",
        frames.len()
    );
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn identical_rows_are_not_resent() {
    let t = throwaway();
    // Every tick rewrites a static header row and a changing counter row; the mux reports both
    // as dirty, so only row dedup keeps the header out of later frames.
    let redraw = t.spawn_fixture("redraw.pl", &["0.03", "header"]);
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, redraw.id).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    let from = live.log.len();
    live.client.subscribe(redraw.id, proto::Lod::Full, 30.0);
    let (full_at, full) = live
        .wait(from, "a FULL frame", |e| is_live_full(e, redraw.id))
        .await;
    let f = frame(&full.event, redraw.id).unwrap();
    let row_with = |needle: &str| {
        f.rows_data
            .iter()
            .find(|r| r.text.contains(needle))
            .map(|r| r.row)
            .unwrap_or_else(|| {
                panic!(
                    "the FULL frame has no {needle:?} row: {:?}",
                    f.rows_data.iter().map(|r| &r.text).collect::<Vec<_>>()
                )
            })
    };
    let header = row_with("redraw header (static)");
    let counter = row_with("redraw tick");
    tokio::time::sleep(Duration::from_secs(3)).await;
    let mut counter_updates = 0;
    for l in live.log.since(full_at + 1) {
        if let Some(later) = frame(&l.event, redraw.id) {
            assert!(
                later.rows_data.iter().all(|r| r.row != header),
                "unchanged header row {header} was sent again: {}",
                describe_event(&l.event)
            );
            counter_updates += later.rows_data.iter().filter(|r| r.row == counter).count();
        }
    }
    assert!(
        counter_updates >= 10,
        "the changing counter row {counter} was sent only {counter_updates} times in 3 s"
    );
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn scrollback_request_returns_a_scrollback_frame() {
    let t = throwaway();
    let busy = t.spawn_fixture("busy.pl", &["300", "100"]);
    tokio::time::sleep(Duration::from_secs(2)).await;
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, busy.id).await;
    let from = live.log.len();
    live.client.subscribe(busy.id, proto::Lod::Full, 10.0);
    let (_, full) = live
        .wait(from, "a FULL frame", |e| is_live_full(e, busy.id))
        .await;
    let top = frame(&full.event, busy.id).unwrap().top;
    assert!(top > 0, "no scrollback above the viewport (top {top})");
    let from = live.log.len();
    live.client.scrollback(busy.id, top, 50);
    let (_, reply) = live
        .wait(from, "a SCROLLBACK frame", |e| {
            frame(e, busy.id).is_some_and(|f| f.flags & proto::FRAME_SCROLLBACK != 0)
        })
        .await;
    let sb = frame(&reply.event, busy.id).unwrap();
    assert!(
        !sb.rows_data.is_empty() && sb.rows_data.len() <= 50,
        "scrollback rows {}",
        sb.rows_data.len()
    );
    assert!(
        sb.rows_data.iter().all(|r| r.row < top),
        "scrollback rows not above row {top}"
    );
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn thumb_subscription_sends_text_only_frames_until_it_becomes_full() {
    let t = throwaway();
    let busy = t.spawn_fixture("busy.pl", &["200", "100"]);
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, busy.id).await;
    let from = live.log.len();
    live.client.subscribe(busy.id, proto::Lod::Thumb, 5.0);
    let (first_at, first) = live
        .wait(from, "the first thumb frame", |e| {
            frame(e, busy.id).is_some()
        })
        .await;
    let f = frame(&first.event, busy.id).unwrap();
    assert_eq!(
        f.flags,
        proto::FRAME_FULL | proto::FRAME_TEXT_ONLY,
        "first thumb frame flags"
    );
    assert!(!f.rows_data.is_empty(), "the first thumb frame has no rows");
    tokio::time::sleep(Duration::from_secs(2)).await;
    let thumbs: Vec<proto::PaneFrame> = live
        .log
        .since(first_at)
        .iter()
        .filter_map(|l| frame(&l.event, busy.id))
        .collect();
    assert!(
        thumbs.len() >= 3,
        "only {} thumb frames in 2 s",
        thumbs.len()
    );
    for f in &thumbs {
        assert!(
            f.flags & proto::FRAME_TEXT_ONLY != 0,
            "a thumb subscription sent a styled frame (flags {})",
            f.flags
        );
        assert!(
            f.rows_data.iter().all(|r| r.runs.is_empty()),
            "a TEXT_ONLY frame carries runs"
        );
    }
    assert!(
        thumbs
            .iter()
            .any(|f| f.rows_data.iter().any(|r| !r.text.is_empty())),
        "thumb frames carry no text"
    );

    let from = live.log.len();
    live.client.subscribe(busy.id, proto::Lod::Full, 5.0);
    let (_, full) = live
        .wait(
            from,
            "a styled FULL frame after the switch to lod=full",
            |e| {
                frame(e, busy.id).is_some_and(|f| {
                    f.flags & proto::FRAME_FULL != 0 && f.flags & proto::FRAME_TEXT_ONLY == 0
                })
            },
        )
        .await;
    let f = frame(&full.event, busy.id).unwrap();
    assert!(
        f.rows_data
            .iter()
            .filter(|r| !r.text.is_empty())
            .all(|r| !r.runs.is_empty()),
        "a full-lod FULL frame has text rows without runs"
    );
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn an_idle_never_pushed_pane_is_fetched_once_on_subscribe() {
    let t = throwaway();
    let shell = t.spawn_shell();
    // Let the prompt settle, so the session below never sees a push for this pane.
    tokio::time::sleep(Duration::from_secs(2)).await;
    let trace = MemoryTrace::default();
    let live = live(
        &t,
        ClientConfig {
            drop_mode: DropMode::HeadOnly,
            pdu_trace: Some(trace.trace()),
            ..Default::default()
        },
    )
    .await;
    live.wait_pane_known(0, shell.id).await;
    let traced_before = trace.lines().len();
    let from = live.log.len();
    live.client.subscribe(shell.id, proto::Lod::Full, 10.0);
    let at = assert_palette_before_full(&live, from, shell.id).await;
    let f = frame(&live.log.since(at)[0].event, shell.id).unwrap();
    assert!(
        f.rows_data.iter().any(|r| r.text.contains("bash")),
        "the FULL frame of the idle pane has no prompt row: {:?}",
        f.rows_data.iter().map(|r| &r.text).collect::<Vec<_>>()
    );
    tokio::time::sleep(Duration::from_secs(3)).await;
    let fetches = trace.lines()[traced_before..]
        .iter()
        .filter_map(|l| parse_trace_line(l))
        .filter(|l| l.pdu == "GetPaneRenderChanges")
        .count();
    assert_eq!(
        fetches, 1,
        "GetPaneRenderChanges sent {fetches} times for one idle subscription"
    );
    live.close().await;
}

// ---------------------------------------------------------------- alternate screen

/// The rows a client holds after applying a pane's frames in order, by the rules of the app's
/// row store (DESIGN §5): a new `layout_epoch` drops every row, invalidations drop their
/// ranges, a live FULL frame replaces the viewport and drops the rows below it, and every row a
/// frame carries replaces the cached one.
#[derive(Default)]
struct ClientRows {
    epoch: Option<u32>,
    top: i64,
    rows: i64,
    cached: BTreeMap<i64, String>,
}

impl ClientRows {
    fn apply(&mut self, f: &proto::PaneFrame) {
        if self.epoch != Some(f.layout_epoch) {
            self.cached.clear();
            self.epoch = Some(f.layout_epoch);
        }
        for range in &f.invalidations {
            self.cached.retain(|row, _| !range.contains(*row));
        }
        if f.flags & proto::FRAME_SCROLLBACK == 0 {
            (self.top, self.rows) = (f.top, f.rows as i64);
            if f.flags & proto::FRAME_FULL != 0 {
                self.cached.retain(|row, _| *row < f.top);
            }
        }
        for r in &f.rows_data {
            self.cached.insert(r.row, r.text.clone());
        }
    }

    /// The viewport's rows; `None` where the client has no row.
    fn viewport(&self) -> Vec<Option<&str>> {
        (self.top..self.top + self.rows)
            .map(|row| self.cached.get(&row).map(String::as_str))
            .collect()
    }
}

/// Prints `primary line 1` … `primary line N` and `altscreen ready` on the primary screen
/// (stable rows 0 … N), then, each time the go file appears (it deletes it): enters the
/// alternate screen, clears it and writes three lines; then leaves it. Then it idles.
/// argv: GO_FILE N.
const ALT_SCREEN_PROGRAM: &str = r#"
my ($go, $n) = @ARGV;
$| = 1;
print "primary line $_\n" for 1 .. $n;
print "altscreen ready\n";
for my $out ("\e[?1049h\e[H\e[2Jalt screen line 1\nalt screen line 2\nalt screen line 3",
             "\e[?1049l") {
    select(undef, undef, undef, 0.02) until -e $go;
    unlink $go or die "unlink $go: $!";
    print $out;
}
sleep 3600 while 1;
"#;

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn leaving_the_alternate_screen_restores_every_viewport_row() {
    const LINES: i64 = 150;
    let t = throwaway();
    let go = t.go_file();
    let go_arg = go.display().to_string();
    let lines = LINES.to_string();
    // The go file names the throwaway directory in the program's argv (DESIGN §9).
    let id = t
        .cli(&[
            "spawn",
            "--new-window",
            "--workspace",
            "contract",
            "--",
            PERL,
            "-e",
            ALT_SCREEN_PROGRAM,
            &go_arg,
            &lines,
        ])
        .parse()
        .expect("spawn prints the pane id");
    let app = FixturePane { t: &t, id };
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, app.id).await;
    let from = live.log.len();
    live.client.subscribe(app.id, proto::Lod::Full, 30.0);
    let shows = |needle: &'static str| {
        move |e: &Event| {
            frame(e, app.id).is_some_and(|f| f.rows_data.iter().any(|r| r.text.contains(needle)))
        }
    };
    live.wait(from, "the primary screen", shows("altscreen ready"))
        .await;
    touch(&go);
    live.wait(from, "the alternate screen", shows("alt screen line 3"))
        .await;
    touch(&go);

    // What the primary screen holds at stable row `row`.
    let printed = |row: i64| match row {
        r if r < LINES => format!("primary line {}", r + 1),
        LINES => "altscreen ready".to_owned(),
        _ => String::new(),
    };
    let deadline = Instant::now() + WAIT;
    loop {
        let mut client = ClientRows::default();
        for l in live.log.since(from) {
            if let Some(f) = frame(&l.event, app.id) {
                client.apply(&f);
            }
        }
        let viewport = client.viewport();
        let want: Vec<String> = (client.top..client.top + client.rows)
            .map(printed)
            .collect();
        let restored = client.rows > 0
            && viewport
                .iter()
                .zip(&want)
                .all(|(got, want)| *got == Some(want.as_str()));
        if restored {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "the viewport after leaving the alternate screen (top {}): {viewport:?}",
            client.top
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    live.close().await;
}

// ---------------------------------------------------------------- early drop

async fn early_drop_run(mode: DropMode) -> (iwez_mux::StatsSnapshot, Vec<String>) {
    let t = throwaway();
    let spinner = t.spawn_fixture("spinner-title.pl", &["0.05", "EarlyDropCheck"]);
    let _busy = t.spawn_fixture("busy.pl", &["200", "100"]);
    let live = live(&t, config(mode)).await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    let stats = live.client.stats();
    let titles = live
        .log
        .since(0)
        .into_iter()
        .filter_map(|l| match l.event {
            Event::Title { pane, title } if pane == spinner.id => Some(title),
            _ => None,
        })
        .collect();
    live.close().await;
    (stats, titles)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn head_only_decodes_unwatched_pushes_head_only_and_keeps_titles() {
    let (stats, titles) = early_drop_run(DropMode::HeadOnly).await;
    assert!(stats.pushes_head > 20, "pushes_head {}", stats.pushes_head);
    assert_eq!(
        stats.pushes_full, 0,
        "unwatched pushes decoded in full under HeadOnly"
    );
    assert!(
        titles.iter().any(|t| t.ends_with("EarlyDropCheck")),
        "no live titles under HeadOnly: {titles:?}"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn decode_all_decodes_every_push_in_full() {
    let (stats, titles) = early_drop_run(DropMode::DecodeAll).await;
    assert!(stats.pushes_full > 20, "pushes_full {}", stats.pushes_full);
    assert_eq!(
        stats.pushes_head, 0,
        "pushes decoded head-only under DecodeAll"
    );
    assert!(
        titles.iter().any(|t| t.ends_with("EarlyDropCheck")),
        "no live titles under DecodeAll: {titles:?}"
    );
}

// ---------------------------------------------------------------- palette ordering

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn palette_precedes_the_first_full_frame_of_every_subscription() {
    let t = throwaway();
    let busy = t.spawn_fixture("busy.pl", &["50", "100"]);
    let relay = Relay::start(&t);
    let mut live = live_on(&relay.path, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, busy.id).await;

    let from = live.log.len();
    live.client.subscribe(busy.id, proto::Lod::Full, 10.0);
    assert_palette_before_full(&live, from, busy.id).await;

    live.client.unsubscribe(busy.id);
    tokio::time::sleep(Duration::from_millis(500)).await;
    let from = live.log.len();
    live.client.subscribe(busy.id, proto::Lod::Full, 10.0);
    assert_palette_before_full(&live, from, busy.id).await;

    // Back to back, as the app's resubscribe does: the subscription restarts even when the
    // session never sees the pane unsubscribed. The session can run between the two calls,
    // which hides the bug, so this repeats. The log is paused around the calls: `unsubscribe`
    // purges everything the old subscription still had queued, so every event logged after
    // `from` belongs to the new subscription.
    for _ in 0..3 {
        live.log.pause();
        tokio::time::sleep(Duration::from_millis(100)).await;
        live.client.unsubscribe(busy.id);
        live.client.subscribe(busy.id, proto::Lod::Full, 10.0);
        let from = live.log.len();
        live.log.resume();
        assert_palette_before_full(&live, from, busy.id).await;
    }

    relay.cut();
    let end = live.session_end().await;
    assert!(
        matches!(end, SessionEnd::Eof(_)),
        "cut session ended {}",
        iwez_mux_host::describe_end(&end)
    );
    let from = live.reconnect(&relay.path).await;
    assert_palette_before_full(&live, from, busy.id).await;
    live.close().await;
}

// ---------------------------------------------------------------- non-blocking reader

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn reader_keeps_draining_while_the_consumer_stalls() {
    let t = throwaway();
    let watched = t.spawn_fixture("busy.pl", &["3000", "120"]);
    let _other = t.spawn_fixture("busy.pl", &["3000", "120"]);
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, watched.id).await;
    let from = live.log.len();
    live.client.subscribe(watched.id, proto::Lod::Full, 30.0);
    live.wait(from, "a FULL frame", |e| is_live_full(e, watched.id))
        .await;

    live.log.pause();
    let mut samples = vec![live.client.stats().bytes_in];
    for _ in 0..5 {
        tokio::time::sleep(Duration::from_secs(3)).await;
        samples.push(live.client.stats().bytes_in);
    }
    assert!(
        samples.windows(2).all(|w| w[1] > w[0]),
        "bytes_in stopped growing while stalled: {samples:?}"
    );
    assert!(
        !live.session.as_ref().unwrap().is_finished(),
        "the session ended during the stall"
    );

    // Everything queued for the consumer after 15 s of stall: bounded, not one entry per push.
    let mut backlog = Vec::new();
    while let Some(event) = live.client.try_next_event() {
        backlog.push(event);
    }
    let kinds: Vec<String> = backlog.iter().take(40).map(describe_event).collect();
    assert!(
        backlog.len() <= 256,
        "{} events queued during the stall; first: {kinds:#?}",
        backlog.len()
    );
    // The stall merged the pane's frames into the latest one (§4.4). A merged delta stays a
    // delta: a FULL frame comes only when the session itself fell behind the reader (coalesced
    // pushes), which depends on load. What must hold is that the merge lost nothing and stayed
    // bounded: replaying every frame the consumer got leaves the whole viewport, and the merged
    // frame keeps at most ABSORB_MAX_ROWS older rows above the viewport.
    let mut client = ClientRows::default();
    for l in live.log.since(from) {
        if let Some(f) = frame(&l.event, watched.id) {
            client.apply(&f);
        }
    }
    let merged: Vec<proto::PaneFrame> = backlog
        .iter()
        .filter_map(|e| frame(e, watched.id))
        .collect();
    assert!(
        !merged.is_empty(),
        "no frame of the watched pane after 15 s of output"
    );
    for f in &merged {
        let bound = proto::ABSORB_MAX_ROWS + 4 * f.rows as usize;
        assert!(
            f.rows_data.len() <= bound,
            "a merged frame carries {} rows (bound {bound})",
            f.rows_data.len()
        );
        client.apply(f);
    }
    let viewport = client.viewport();
    assert!(
        viewport.iter().all(Option::is_some),
        "rows missing from the viewport after the stall (top {}): {:?}",
        client.top,
        viewport.iter().filter(|r| r.is_none()).count()
    );
    let after = live.log.len();
    live.log.resume();
    live.wait(after, "a frame after the stall", |e| {
        frame(e, watched.id).is_some()
    })
    .await;
    assert!(
        !live.session.as_ref().unwrap().is_finished(),
        "the session ended after the stall"
    );
    live.close().await;
}

// ---------------------------------------------------------------- activity (§4.7)

/// Marks every pane seen and waits out the 1 s coalescing window; returns the log position after.
async fn all_seen(live: &Live, panes: &[u64]) -> usize {
    for pane in panes {
        live.client.mark_seen(*pane);
    }
    tokio::time::sleep(Duration::from_millis(1500)).await;
    live.log.len()
}

fn known_panes(live: &Live) -> Vec<u64> {
    live.log
        .since(0)
        .iter()
        .rev()
        .find_map(|l| model_pane_ids(&l.event))
        .unwrap_or_default()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn bell_marks_only_the_ringing_pane() {
    let t = throwaway();
    let (go_a, go_b) = (t.go_file(), t.go_file());
    let a = t.spawn_fixture(
        "signals.pl",
        &["--go", go_a.to_str().unwrap(), "wait", "bell"],
    );
    let b = t.spawn_fixture(
        "signals.pl",
        &["--go", go_b.to_str().unwrap(), "wait", "bell"],
    );
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, a.id).await;
    live.wait_pane_known(0, b.id).await;
    let from = all_seen(&live, &known_panes(&live)).await;
    touch(&go_a);
    live.wait(from, "a bell mark on pane a", |e| {
        activity(e).is_some_and(|x| x.pane == a.id && x.bell)
    })
    .await;
    live.wait(
        from,
        "a bell alert on pane a",
        |e| matches!(e, Event::Alert(al) if al.pane == a.id && al.kind == proto::AlertKind::Bell),
    )
    .await;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    for l in live.log.since(from) {
        if let Some(x) = activity(&l.event) {
            assert!(
                x.pane == a.id || !x.bell,
                "bell mark on pane {} (only {} rang): {:?}",
                x.pane,
                a.id,
                x
            );
        }
    }
    let _ = std::fs::remove_file(&go_b);
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn osc9_notification_marks_its_pane() {
    let t = throwaway();
    let go = t.go_file();
    let pane = t.spawn_fixture(
        "signals.pl",
        &[
            "--go",
            go.to_str().unwrap(),
            "wait",
            "osc9:Contract build finished",
        ],
    );
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, pane.id).await;
    let from = all_seen(&live, &known_panes(&live)).await;
    touch(&go);
    let (_, found) = live
        .wait(from, "a notification mark", |e| {
            activity(e).is_some_and(|x| x.pane == pane.id && x.notification.is_some())
        })
        .await;
    assert_eq!(
        activity(&found.event).unwrap().notification.as_deref(),
        Some("Contract build finished")
    );
    live.wait(from, "a notification alert", |e| {
        matches!(e, Event::Alert(al) if al.pane == pane.id && al.kind == proto::AlertKind::Notification {
            title: None, body: "Contract build finished".into() })
    })
    .await;
    tokio::time::sleep(Duration::from_millis(1200)).await;
    for l in live.log.since(from) {
        if let Some(x) = activity(&l.event) {
            assert!(
                x.pane == pane.id || x.notification.is_none(),
                "notification on pane {}: {x:?}",
                x.pane
            );
        }
    }
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn osc777_notification_marks_its_pane() {
    let t = throwaway();
    let go = t.go_file();
    let pane = t.spawn_fixture(
        "signals.pl",
        &[
            "--go",
            go.to_str().unwrap(),
            "wait",
            "osc777:Contract title:Contract body",
        ],
    );
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, pane.id).await;
    let from = all_seen(&live, &known_panes(&live)).await;
    touch(&go);
    live.wait(from, "an OSC 777 alert", |e| {
        matches!(e, Event::Alert(al) if al.pane == pane.id && al.kind == proto::AlertKind::Notification {
            title: Some("Contract title".into()), body: "Contract body".into() })
    })
    .await;
    let (_, found) = live
        .wait(from, "a notification mark", |e| {
            activity(e).is_some_and(|x| x.pane == pane.id && x.notification.is_some())
        })
        .await;
    let text = activity(&found.event)
        .unwrap()
        .notification
        .clone()
        .unwrap();
    assert!(text.contains("Contract body"), "notification mark {text:?}");
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn osc_9_4_progress_marks_follow_the_pane() {
    let t = throwaway();
    let go = t.go_file();
    let g = go.to_str().unwrap();
    let pane = t.spawn_fixture(
        "signals.pl",
        &[
            "--go",
            g,
            "wait",
            "progress:set:40",
            "wait",
            "progress:indeterminate",
            "wait",
            "progress:error:70",
            "wait",
            "progress:clear",
        ],
    );
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, pane.id).await;
    let from = all_seen(&live, &known_panes(&live)).await;
    for want in [
        proto::Progress::Percent(40),
        proto::Progress::Indeterminate,
        proto::Progress::Error(70),
        proto::Progress::None,
    ] {
        let step_from = live.log.len();
        touch(&go);
        live.wait(step_from, &format!("progress {want:?}"), |e| {
            activity(e).is_some_and(|x| x.pane == pane.id && x.progress == want)
        })
        .await;
    }
    for l in live.log.since(from) {
        if let Some(x) = activity(&l.event) {
            assert!(
                x.pane == pane.id || x.progress == proto::Progress::None,
                "progress on pane {}: {x:?}",
                x.pane
            );
        }
    }
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn open_url_user_var_reaches_only_the_client_it_names_with_an_https_url() {
    // §4.9: the mux delivers the user var base64-decoded; only a value naming this client's
    // SetClientId hostname exactly, with an https URL and optionally a ports field, becomes a
    // request. Every other value is ignored silently: another client's, the empty name, a bare
    // URL (an older sender), a plain-http URL for this client, a ports field that is not digits
    // and commas. The listed ports are forwarded; with none, the URL's redirect port.
    let t = throwaway();
    let hostname = format!("iWez (contract {})", unique());
    let url = "https://login.example.com/oauth2/v1/authorize?client_id=c\
               &redirect_uri=http%3A%2F%2F127.0.0.1%3A17846%2Fcallback&state=s";
    let go = t.go_file();
    let steps = [
        "--go".to_owned(),
        go.to_str().unwrap().to_owned(),
        "wait".to_owned(),
        "openurl:Other-Mac:https://example.com/other-client".to_owned(),
        "openurl::https://example.com/no-client".to_owned(),
        "uservar:open_url:https://example.com/bare-url".to_owned(),
        format!("openurl:{hostname}:http://example.com/plain-http"),
        format!("openurlports:{hostname}:80a:https://example.com/bad-ports"),
        format!("openurl:{hostname}:{url}"),
        format!("openurlports:{hostname}:47124,0,70000,47125:https://example.com/ports"),
        format!("openurlports:{hostname}::{url}"),
    ];
    let pane = t.spawn_fixture("signals.pl", &steps.iter().map(String::as_str).collect::<Vec<_>>());
    let cfg = ClientConfig {
        client_hostname: hostname.clone(),
        ..config(DropMode::HeadOnly)
    };
    let live = live(&t, cfg).await;
    live.wait_pane_known(0, pane.id).await;
    let from = live.log.len();
    touch(&go);
    let mut requests = Vec::new();
    let mut at = from;
    while requests.len() < 3 {
        let (position, found) = live
            .wait(at, "an open-url request", |e| matches!(e, Event::OpenUrl(_)))
            .await;
        let Event::OpenUrl(request) = found.event else {
            unreachable!()
        };
        requests.push(request);
        at = position + 1;
    }
    let seen: Vec<(u64, &str, &[u16])> = requests
        .iter()
        .map(|r| (r.pane, r.url.as_str(), r.callback_ports.as_slice()))
        .collect();
    assert_eq!(
        seen,
        [
            (pane.id, url, &[17846][..]),
            (pane.id, "https://example.com/ports", &[47124, 47125]),
            (pane.id, url, &[17846]),
        ]
    );
    // The ignored steps reached the session first, on the same pane, and raised nothing.
    let events = live.log.since(from);
    let count = events
        .iter()
        .filter(|l| matches!(l.event, Event::OpenUrl(_)))
        .count();
    assert_eq!(count, 3, "{}", live.dump(from));
    assert!(
        !events
            .iter()
            .any(|l| matches!(&l.event, Event::Warning(text) if text.contains("open_url"))),
        "an ignored open_url raised a warning: {}",
        live.dump(from)
    );
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn new_output_marks_output_but_not_spinner_titles_or_in_place_redraws() {
    let t = throwaway();
    let go = t.go_file();
    let spinner = t.spawn_fixture("spinner-title.pl", &["0.05", "NewOutputRule"]);
    let redraw = t.spawn_fixture("redraw.pl", &["0.03", "count"]);
    let output = t.spawn_fixture(
        "signals.pl",
        &[
            "--go",
            go.to_str().unwrap(),
            "wait",
            "line:first",
            "line:second",
        ],
    );
    let live = live(&t, config(DropMode::HeadOnly)).await;
    for p in [spinner.id, redraw.id, output.id] {
        live.wait_pane_known(0, p).await;
    }
    tokio::time::sleep(Duration::from_secs(1)).await;
    let from = all_seen(&live, &[spinner.id, redraw.id, output.id]).await;
    tokio::time::sleep(Duration::from_secs(4)).await;
    let observed = live.log.since(from);
    assert!(
        observed
            .iter()
            .any(|l| matches!(&l.event, Event::Title { pane, .. } if *pane == spinner.id)),
        "the spinner pane pushed no titles; events: {}",
        live.dump(from)
    );
    for l in &observed {
        if let Some(x) = activity(&l.event) {
            assert!(
                !(x.new_output && (x.pane == spinner.id || x.pane == redraw.id)),
                "new-output mark without new output on pane {} (spinner {}, redraw {}): {x:?}",
                x.pane,
                spinner.id,
                redraw.id
            );
        }
    }
    let from = live.log.len();
    touch(&go);
    live.wait(from, "a new-output mark", |e| {
        activity(e).is_some_and(|x| x.pane == output.id && x.new_output)
    })
    .await;
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn mark_seen_clears_the_marks() {
    let t = throwaway();
    let go = t.go_file();
    let g = go.to_str().unwrap();
    let pane = t.spawn_fixture(
        "signals.pl",
        &["--go", g, "wait", "bell", "wait", "osc9:after seen"],
    );
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, pane.id).await;
    let from = all_seen(&live, &[pane.id]).await;
    touch(&go);
    live.wait(from, "a bell mark", |e| {
        activity(e).is_some_and(|x| x.pane == pane.id && x.bell)
    })
    .await;
    let from = all_seen(&live, &[pane.id]).await;
    touch(&go);
    let (_, found) = live
        .wait(from, "the notification mark", |e| {
            activity(e).is_some_and(|x| {
                x.pane == pane.id && x.notification.as_deref() == Some("after seen")
            })
        })
        .await;
    assert!(
        !activity(&found.event).unwrap().bell,
        "the bell mark survived mark_seen"
    );
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn activity_is_coalesced_per_pane_within_one_second() {
    let t = throwaway();
    let go = t.go_file();
    let pane = t.spawn_fixture(
        "signals.pl",
        &[
            "--go",
            go.to_str().unwrap(),
            "wait",
            "bell",
            "osc9:one",
            "osc9:two",
            "osc9:three",
            "line:output",
        ],
    );
    let live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, pane.id).await;
    let from = all_seen(&live, &[pane.id]).await;
    touch(&go);
    live.wait(from, "the final coalesced snapshot", |e| {
        activity(e).is_some_and(|x| {
            x.pane == pane.id && x.bell && x.notification.as_deref() == Some("three")
        })
    })
    .await;
    tokio::time::sleep(Duration::from_millis(2500)).await;
    let snapshots: Vec<(Instant, proto::PaneActivity)> = live
        .log
        .since(from)
        .into_iter()
        .filter_map(|l| match l.event {
            Event::Activity(x) if x.pane == pane.id => Some((l.at, x)),
            _ => None,
        })
        .collect();
    assert!(
        snapshots.len() <= 3,
        "{} activity events for one burst: {snapshots:?}",
        snapshots.len()
    );
    for pair in snapshots.windows(2) {
        let gap = pair[1].0 - pair[0].0;
        assert!(
            gap >= Duration::from_millis(900),
            "activity events {gap:?} apart (want ≥ 1 s): {snapshots:?}"
        );
    }
    let last = &snapshots.last().unwrap().1;
    assert!(
        last.bell && last.new_output && last.notification.as_deref() == Some("three"),
        "last snapshot {last:?}"
    );
    live.close().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn mux_restart_drops_marks() {
    let t = throwaway();
    let go = t.go_file();
    let pane = t.spawn_fixture(
        "signals.pl",
        &["--go", go.to_str().unwrap(), "wait", "bell"],
    );
    let mut live = live(&t, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, pane.id).await;
    let from = all_seen(&live, &[pane.id]).await;
    touch(&go);
    live.wait(from, "a bell mark", |e| {
        activity(e).is_some_and(|x| x.pane == pane.id && x.bell)
    })
    .await;

    t.restart_mux();
    let end = live.session_end().await;
    assert!(
        matches!(end, SessionEnd::Eof(_)),
        "session end {}",
        iwez_mux_host::describe_end(&end)
    );
    let from = live.reconnect(&t.sock).await;
    live.wait(from, "MarksDropped after the mux restart", |e| {
        matches!(e, Event::MarksDropped)
    })
    .await;
    live.close().await;
}

// ---------------------------------------------------------------- reconnect

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn reconnect_restores_subscriptions_and_keeps_marks() {
    let t = throwaway();
    let go = t.go_file();
    let busy = t.spawn_fixture("busy.pl", &["50", "100"]);
    let signals = t.spawn_fixture(
        "signals.pl",
        &[
            "--go",
            go.to_str().unwrap(),
            "wait",
            "bell",
            "wait",
            "osc9:after reconnect",
        ],
    );
    let relay = Relay::start(&t);
    let mut live = live_on(&relay.path, config(DropMode::HeadOnly)).await;
    live.wait_pane_known(0, busy.id).await;
    live.wait_pane_known(0, signals.id).await;
    live.client.subscribe(busy.id, proto::Lod::Full, 10.0);
    assert_palette_before_full(&live, 0, busy.id).await;
    let from = all_seen(&live, &[signals.id]).await;
    touch(&go);
    live.wait(from, "a bell mark", |e| {
        activity(e).is_some_and(|x| x.pane == signals.id && x.bell)
    })
    .await;

    relay.cut();
    let end = live.session_end().await;
    assert!(
        matches!(end, SessionEnd::Eof(_)),
        "cut session ended {}",
        iwez_mux_host::describe_end(&end)
    );
    let from = live.reconnect(&relay.path).await;
    // The subscription comes back by itself: palette, then a FULL frame.
    assert_palette_before_full(&live, from, busy.id).await;
    touch(&go);
    let (_, found) = live
        .wait(from, "the notification after reconnect", |e| {
            activity(e).is_some_and(|x| {
                x.pane == signals.id && x.notification.as_deref() == Some("after reconnect")
            })
        })
        .await;
    assert!(
        activity(&found.event).unwrap().bell,
        "the bell mark was lost across the reconnect"
    );
    assert!(
        !live
            .log
            .since(from)
            .iter()
            .any(|l| matches!(l.event, Event::MarksDropped)),
        "marks dropped on a plain reconnect"
    );
    live.close().await;
}

// ---------------------------------------------------------------- exec proxy and the PDU trace

/// One traced PDU (§4.3 safety proof).
#[derive(Clone, Debug, PartialEq, Eq)]
struct Traced {
    serial: u64,
    pdu: String,
    side: bool,
}

/// Parses a PDU trace and checks every line against §4.3: the exact line format, a serial of at
/// least [`FIRST_SERIAL`], the class of its PDU ([`pdu_class`]), and a side session that sends
/// only `GetCodecVersion` and `SetFocusedPane`, which no other session sends.
fn parse_trace(lines: &[String]) -> Vec<Traced> {
    assert!(!lines.is_empty(), "empty PDU trace");
    lines
        .iter()
        .map(|line| {
            let parsed =
                parse_trace_line(line).unwrap_or_else(|| panic!("malformed trace line {line:?}"));
            assert_eq!(
                Some(parsed.class.as_str()),
                pdu_class(&parsed.pdu),
                "a PDU outside the §4.3 allowlist, or with another class: {line}"
            );
            assert!(
                parsed.serial >= FIRST_SERIAL,
                "serial below {FIRST_SERIAL}: {line}"
            );
            if parsed.side {
                assert!(
                    matches!(parsed.pdu.as_str(), "GetCodecVersion" | "SetFocusedPane"),
                    "the side session sends only GetCodecVersion and SetFocusedPane: {line}"
                );
            } else {
                assert_ne!(parsed.pdu, "SetFocusedPane", "not on the side session: {line}");
            }
            Traced {
                serial: parsed.serial,
                pdu: parsed.pdu,
                side: parsed.side,
            }
        })
        .collect()
}

/// A browse-only trace: the §4.3 read PDUs only. Returns each PDU's serial and name.
fn check_trace(lines: &[String]) -> Vec<(u64, String)> {
    parse_trace(lines)
        .into_iter()
        .map(|t| {
            assert!(
                READ_PDUS.contains(&t.pdu.as_str()) && !t.side,
                "non-read PDU traced: {t:?}"
            );
            (t.serial, t.pdu)
        })
        .collect()
}

/// Every PDU in `bytes`, which must be whole PDUs.
fn decode_all(bytes: &[u8]) -> Vec<DecodedPdu> {
    let mut cursor = std::io::Cursor::new(bytes);
    let mut pdus = Vec::new();
    while (cursor.position() as usize) < bytes.len() {
        pdus.push(Pdu::decode(&mut cursor).expect("the client wrote an undecodable PDU"));
    }
    pdus
}

fn names(pdus: &[DecodedPdu]) -> Vec<(u64, String)> {
    pdus.iter()
        .map(|d| (d.serial, d.pdu.pdu_name().to_owned()))
        .collect()
}

/// The names of the PDUs outside the read allowlist, in order.
fn non_read(pdus: &[DecodedPdu]) -> Vec<&'static str> {
    pdus.iter()
        .map(|d| d.pdu.pdu_name())
        .filter(|name| !READ_PDUS.contains(name))
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn exec_proxy_session_serials_start_at_100() {
    let t = throwaway();
    let trace = MemoryTrace::default();
    let client = MuxClient::new(ClientConfig {
        drop_mode: DropMode::HeadOnly,
        pdu_trace: Some(trace.trace()),
        ..Default::default()
    });
    let log = EventLog::start(Arc::clone(&client));
    let target = Target::new(&t.sock, false, Some(Path::new(WEZTERM))).unwrap();
    let conn = target.connect().await.unwrap();
    let pid = conn.proxy.as_ref().expect("an exec proxy").pid() as libc::pid_t;
    let session = spawn_session(Arc::clone(&client), conn);
    let mut live = Live {
        client,
        log,
        session: Some(session),
    };
    live.await_session_start(0).await;
    let from = live.log.len();
    live.client.probe(3);
    live.wait(from, "ProbeReply 3", |e| {
        matches!(e, Event::ProbeReply { id: 3, .. })
    })
    .await;
    assert!(matches!(live.close().await, SessionEnd::Closed));
    // SAFETY: kill with signal 0 only checks that the pid exists. ExecProxy reaps the child on
    // drop, so the pid must be gone (ESRCH); EPERM would mean some other process now owns it.
    let alive = unsafe { libc::kill(pid, 0) } == 0;
    let errno = std::io::Error::last_os_error().raw_os_error();
    assert!(
        !alive && errno == Some(libc::ESRCH),
        "the exec proxy {pid} outlived its session (kill(pid, 0): alive={alive}, errno={errno:?})"
    );

    let sent = check_trace(&trace.lines());
    assert_eq!(sent[0].1, "GetCodecVersion", "first PDU; trace: {sent:?}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn pdu_trace_lists_exactly_the_read_pdus_on_the_wire() {
    let t = throwaway();
    let busy = t.spawn_fixture("busy.pl", &["300", "100"]);
    let spinner = t.spawn_fixture("spinner-title.pl", &["0.05", "TraceCheck"]);
    let relay = Relay::start(&t);
    let trace = MemoryTrace::default();
    let live = live_on(
        &relay.path,
        ClientConfig {
            drop_mode: DropMode::HeadOnly,
            pdu_trace: Some(trace.trace()),
            ..Default::default()
        },
    )
    .await;
    live.wait_pane_known(0, busy.id).await;
    live.client.subscribe(busy.id, proto::Lod::Full, 30.0);
    live.client.subscribe(spinner.id, proto::Lod::Thumb, 5.0);
    let (_, full) = live
        .wait(0, "a FULL frame", |e| is_live_full(e, busy.id))
        .await;
    let top = frame(&full.event, busy.id).unwrap().top;
    live.client.scrollback(busy.id, top, 40);
    live.client.probe(11);
    live.client.resync();
    live.client.mark_seen(busy.id);
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert!(matches!(live.close().await, SessionEnd::Closed));
    tokio::time::sleep(Duration::from_millis(300)).await;

    let traced = check_trace(&trace.lines());
    assert!(
        traced.windows(2).all(|w| w[1].0 > w[0].0),
        "serials not increasing: {traced:?}"
    );
    let wire = names(&decode_all(&relay.closed_connections().await.concat()));
    assert_eq!(wire, traced, "the trace differs from the PDUs on the wire");
    for name in ["GetCodecVersion", "ListPanes", "Ping"] {
        assert!(
            wire.iter().any(|(_, n)| n == name),
            "{name} never sent: {wire:?}"
        );
    }
}

// ---------------------------------------------------------------- input and actions (§6.6, §7.10)

/// A client whose sessions reach the throwaway through a [`Relay`], with a PDU trace and a
/// `SetClientId` hostname of its own.
struct Recorded {
    live: Live,
    relay: Relay,
    trace: MemoryTrace,
    hostname: String,
    /// The relay connections [`Recorded::show_on_desktop`] opened.
    side_connections: Vec<usize>,
}

/// What a [`Recorded`] client sent, as its trace also lists it.
struct Sent {
    /// The PDUs of each main session, in session order.
    main: Vec<Vec<DecodedPdu>>,
    /// The PDUs of each show-on-desktop session.
    side: Vec<Vec<DecodedPdu>>,
}

/// A [`Recorded`] client after its first session's handshake and model.
async fn recorded(t: &Throwaway) -> Recorded {
    let relay = Relay::start(t);
    let trace = MemoryTrace::default();
    let hostname = format!("iWez contract {}", unique());
    let live = live_on(
        &relay.path,
        ClientConfig {
            drop_mode: DropMode::HeadOnly,
            pdu_trace: Some(trace.trace()),
            client_hostname: hostname.clone(),
            ..Default::default()
        },
    )
    .await;
    Recorded {
        live,
        relay,
        trace,
        hostname,
        side_connections: Vec::new(),
    }
}

impl Recorded {
    /// Takes one §7.10 action and waits for its result.
    async fn act(&self, req: ActionRequest) -> Result<ActionOutcome, String> {
        let from = self.live.log.len();
        let id = self.live.client.action(req);
        let (_, found) = self
            .live
            .wait(from, &format!("the result of action {id}"), |e| {
                matches!(e, Event::ActionResult { id: got, .. } if *got == id)
            })
            .await;
        match found.event {
            Event::ActionResult { result, .. } => result,
            _ => unreachable!(),
        }
    }

    /// Show on desktop (§7.10) on a second connection through the relay, as the harness runs it.
    async fn show_on_desktop(&mut self, pane: u64) -> Result<(), String> {
        self.side_connections.push(self.relay.connection_count());
        let conn = Target::new(&self.relay.path, false, None)
            .unwrap()
            .connect()
            .await
            .unwrap();
        iwez_mux::show_on_desktop(conn.reader, conn.writer, pane, Some(self.trace.trace())).await
    }

    /// The number of traced action PDUs so far.
    fn traced_actions(&self) -> usize {
        parse_trace(&self.trace.lines())
            .iter()
            .filter(|t| pdu_class(&t.pdu) == Some("action"))
            .count()
    }

    /// Closes the live session and returns what the client sent. The trace must list exactly
    /// the PDUs on the wire (the main sessions' and the side sessions', each in order). Every main
    /// session follows §4.3: at most one `SetClientId` (this client's hostname, no agent socket,
    /// not a proxy), before its first input or action PDU, and no `SetFocusedPane`. Every side
    /// session sends exactly `GetCodecVersion`, then `SetFocusedPane`.
    async fn finish(self) -> Sent {
        let Recorded {
            live,
            relay,
            trace,
            hostname,
            side_connections,
        } = self;
        if live.session.is_some() {
            assert!(matches!(live.close().await, SessionEnd::Closed));
        }
        let mut sent = Sent {
            main: Vec::new(),
            side: Vec::new(),
        };
        for (index, bytes) in relay.closed_connections().await.iter().enumerate() {
            let pdus = decode_all(bytes);
            if side_connections.contains(&index) {
                sent.side.push(pdus);
            } else {
                sent.main.push(pdus);
            }
        }
        let traced = parse_trace(&trace.lines());
        let traced_on = |side: bool| -> Vec<(u64, String)> {
            traced
                .iter()
                .filter(|t| t.side == side)
                .map(|t| (t.serial, t.pdu.clone()))
                .collect()
        };
        let wire = |sessions: &[Vec<DecodedPdu>]| -> Vec<(u64, String)> {
            sessions.iter().flat_map(|s| names(s)).collect()
        };
        assert_eq!(
            wire(&sent.main),
            traced_on(false),
            "the main-session trace differs from the PDUs on the wire"
        );
        assert_eq!(
            wire(&sent.side),
            traced_on(true),
            "the side-session trace differs from the PDUs on the wire"
        );
        for (n, session) in sent.main.iter().enumerate() {
            let granted = non_read(session);
            assert!(
                granted.is_empty()
                    || (granted[0] == "SetClientId"
                        && !granted[1..].contains(&"SetClientId")),
                "main session {n}: SetClientId must come once, before the first input or \
                 action PDU: {granted:?}"
            );
            for d in session {
                match &d.pdu {
                    Pdu::SetClientId(id) => {
                        assert_eq!(id.client_id.hostname, hostname);
                        assert_eq!(id.client_id.ssh_auth_sock, None);
                        assert!(!id.is_proxy);
                    }
                    Pdu::SetFocusedPane(_) => panic!("SetFocusedPane on main session {n}"),
                    _ => {}
                }
            }
        }
        for session in &sent.side {
            let sent: Vec<&str> = session.iter().map(|d| d.pdu.pdu_name()).collect();
            assert_eq!(sent, ["GetCodecVersion", "SetFocusedPane"], "a side session");
        }
        sent
    }
}

/// The PDUs outside the read allowlist of a single main session, in order; no side session.
fn granted_pdus(sent: Sent) -> Vec<Pdu> {
    assert_eq!(sent.main.len(), 1, "one main session");
    assert!(sent.side.is_empty(), "no side session");
    sent.main
        .into_iter()
        .flatten()
        .map(|d| d.pdu)
        .filter(|p| !READ_PDUS.contains(&p.pdu_name()))
        .collect()
}

/// The one action PDU of a single main session that sent `SetClientId` and then that PDU, and
/// nothing but reads otherwise.
fn only_action(sent: Sent) -> Pdu {
    let mut granted = granted_pdus(sent);
    let granted_names: Vec<&str> = granted.iter().map(Pdu::pdu_name).collect();
    assert!(
        granted.len() == 2 && pdu_class(granted_names[1]) == Some("action"),
        "want SetClientId then exactly one action PDU: {granted_names:?}"
    );
    granted.remove(1)
}

/// Runs `wezterm cli --no-auto-start ARGS` through a relay of its own; returns its stdout and the
/// one action PDU it sent. The exit status is not checked: a command whose target the iWez action
/// already removed (a killed pane, a renamed workspace) still sends its message.
async fn cli_action(t: &Throwaway, args: &[&str]) -> (String, Pdu) {
    let relay = Relay::start(t);
    let out = t.cli_output(&relay.path, args);
    let mut actions: Vec<Pdu> = relay
        .closed_connections()
        .await
        .iter()
        .flat_map(|bytes| decode_all(bytes))
        .map(|d| d.pdu)
        .filter(|p| pdu_class(p.pdu_name()) == Some("action"))
        .collect();
    assert_eq!(
        actions.len(),
        1,
        "wezterm cli {args:?} sent {} action PDUs: {actions:?}; stderr: {}",
        actions.len(),
        String::from_utf8_lossy(&out.stderr)
    );
    (
        String::from_utf8_lossy(&out.stdout).trim().to_owned(),
        actions.remove(0),
    )
}

/// Asserts that a `SpawnV2` size is exactly `cols`×`rows` with the pixel fields `wezterm cli
/// spawn` derives when the config has no cell size: 8×16 pixels per cell, dpi 0.
macro_rules! assert_spawn_size {
    ($size:expr, $cols:expr, $rows:expr) => {{
        let size = &$size;
        let (cols, rows): (usize, usize) = ($cols, $rows);
        assert_eq!(
            (size.cols, size.rows, size.pixel_width, size.pixel_height, size.dpi),
            (cols, rows, 8 * cols, 16 * rows, 0),
            "SpawnV2 size (cols, rows, pixel_width, pixel_height, dpi)"
        );
    }};
}

/// The pane id of a spawn or split that `wezterm cli` printed, killed when dropped.
fn cli_pane<'a>(t: &'a Throwaway, stdout: &str) -> FixturePane<'a> {
    FixturePane {
        t,
        id: stdout
            .parse()
            .unwrap_or_else(|_| panic!("not a pane id: {stdout:?}")),
    }
}

fn spawned(outcome: Result<ActionOutcome, String>) -> (u64, u64, u64) {
    match outcome {
        Ok(ActionOutcome::Spawned { pane, tab, window }) => (pane, tab, window),
        other => panic!("want a spawned pane: {other:?}"),
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn spawn_tab_sends_what_cli_spawn_window_id_sends() {
    let t = throwaway();
    let workspace = format!("act-tab-{}", unique());
    let cwd = t.fresh_dir();
    let first = t.spawn_window(&workspace);
    let first_tab = t.wait_listed(first.id, "the first pane", |_| true).await;
    let r = recorded(&t).await;
    let (pane, tab, window) = spawned(
        r.act(ActionRequest::SpawnTab {
            window_id: first_tab.window,
            workspace: workspace.clone(),
            cwd: Some(cwd.clone()),
            cols: 100,
            rows: 30,
        })
        .await,
    );
    let _ours = FixturePane { t: &t, id: pane };
    let listed = t
        .wait_listed(pane, "the new tab's cwd", |p| p.cwd.contains(&cwd))
        .await;
    assert_eq!(
        (listed.window, listed.tab, listed.workspace.as_str()),
        (first_tab.window, tab, workspace.as_str()),
        "the new tab is not in the target window"
    );
    assert_eq!(window, first_tab.window);
    assert_ne!(tab, first_tab.tab, "no new tab");
    let ours = only_action(r.finish().await);

    let (stdout, cli) = cli_action(
        &t,
        &[
            "spawn",
            "--window-id",
            &first_tab.window.to_string(),
            "--cwd",
            &cwd,
        ],
    )
    .await;
    let _theirs = cli_pane(&t, &stdout);
    let (ours, cli) = match (ours, cli) {
        (Pdu::SpawnV2(ours), Pdu::SpawnV2(cli)) => (ours, cli),
        other => panic!("not both SpawnV2: {other:?}"),
    };
    assert_eq!(ours.domain, cli.domain);
    assert_eq!(ours.window_id, cli.window_id);
    assert_eq!(ours.command, cli.command);
    assert_eq!(ours.command_dir, cli.command_dir);
    // The documented difference (iwez-mux input.rs): the command sends the configured default
    // workspace, iWez the target window's own; the mux ignores both for an existing window.
    assert_eq!(cli.workspace, "default");
    assert_eq!(ours.workspace, workspace);
    // §7.10 Size: the app supplies it; the command sends the host config's initial size.
    assert_spawn_size!(ours.size, 100, 30);
    assert_spawn_size!(cli.size, 149, 61);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn spawn_workspace_sends_what_cli_spawn_new_window_sends() {
    let t = throwaway();
    let workspace = format!("act-ws-{}", unique());
    let cwd = t.fresh_dir();
    let windows_before: Vec<u64> = t.list().iter().map(|p| p.window).collect();
    let r = recorded(&t).await;
    let (pane, tab, window) = spawned(
        r.act(ActionRequest::SpawnWorkspace {
            workspace: workspace.clone(),
            cwd: Some(cwd.clone()),
            cols: 100,
            rows: 30,
        })
        .await,
    );
    let _ours = FixturePane { t: &t, id: pane };
    assert!(!windows_before.contains(&window), "window {window} is not new");
    let listed = t
        .wait_listed(pane, "the new window's cwd", |p| p.cwd.contains(&cwd))
        .await;
    assert_eq!(
        (listed.window, listed.tab, listed.workspace.as_str()),
        (window, tab, workspace.as_str())
    );
    assert_eq!(
        (listed.cols, listed.rows),
        (100, 30),
        "a new window takes the requested size"
    );
    let ours = only_action(r.finish().await);

    let (stdout, cli) = cli_action(
        &t,
        &[
            "spawn",
            "--new-window",
            "--workspace",
            &workspace,
            "--cwd",
            &cwd,
        ],
    )
    .await;
    let _theirs = cli_pane(&t, &stdout);
    let (ours, cli) = match (ours, cli) {
        (Pdu::SpawnV2(ours), Pdu::SpawnV2(cli)) => (ours, cli),
        other => panic!("not both SpawnV2: {other:?}"),
    };
    assert_eq!(ours.domain, cli.domain);
    assert_eq!(ours.window_id, None);
    assert_eq!(ours.window_id, cli.window_id);
    assert_eq!(ours.command, cli.command);
    assert_eq!(ours.command_dir, cli.command_dir);
    assert_eq!(ours.workspace, cli.workspace);
    assert_spawn_size!(ours.size, 100, 30);
    assert_spawn_size!(cli.size, 149, 61);
}

async fn split_sends_what_cli_split_pane_sends(direction: SplitDirection, flag: &str) {
    let t = throwaway();
    let target = t.spawn_shell();
    let before = t.wait_listed(target.id, "the target pane", |_| true).await;
    let r = recorded(&t).await;
    let (pane, tab, window) = spawned(
        r.act(ActionRequest::SplitPane {
            pane: target.id,
            direction,
        })
        .await,
    );
    let _ours = FixturePane { t: &t, id: pane };
    assert_eq!((tab, window), (before.tab, before.window), "not a split of the target's tab");
    let new = t.wait_listed(pane, "the new pane", |_| true).await;
    let old = t.listed(target.id).expect("the split pane is still listed");
    let placed = match direction {
        SplitDirection::Right => {
            new.left_col > old.left_col && new.top_row == old.top_row && old.cols < before.cols
        }
        SplitDirection::Down => {
            new.top_row > old.top_row && new.left_col == old.left_col && old.rows < before.rows
        }
    };
    assert!(
        placed,
        "{flag}: before {before:?}, after {old:?}, new {new:?}"
    );
    let ours = only_action(r.finish().await);

    let (stdout, cli) = cli_action(
        &t,
        &["split-pane", "--pane-id", &target.id.to_string(), flag],
    )
    .await;
    let _theirs = cli_pane(&t, &stdout);
    assert!(matches!(ours, Pdu::SplitPane(_)), "{ours:?}");
    assert_eq!(ours, cli);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn split_right_sends_what_cli_split_pane_right_sends() {
    split_sends_what_cli_split_pane_sends(SplitDirection::Right, "--right").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn split_down_sends_what_cli_split_pane_bottom_sends() {
    split_sends_what_cli_split_pane_sends(SplitDirection::Down, "--bottom").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn kill_pane_sends_what_cli_kill_pane_sends() {
    let t = throwaway();
    let victim = t.spawn_shell();
    t.wait_listed(victim.id, "the pane", |_| true).await;
    let r = recorded(&t).await;
    assert_eq!(
        r.act(ActionRequest::KillPane { pane: victim.id }).await,
        Ok(ActionOutcome::Done)
    );
    t.wait_unlisted(victim.id).await;
    let ours = only_action(r.finish().await);

    let (_, cli) = cli_action(&t, &["kill-pane", "--pane-id", &victim.id.to_string()]).await;
    assert!(matches!(ours, Pdu::KillPane(_)), "{ours:?}");
    assert_eq!(ours, cli);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn rename_tab_sends_what_cli_set_tab_title_sends() {
    let t = throwaway();
    let pane = t.spawn_shell();
    let tab = t.wait_listed(pane.id, "the pane", |_| true).await.tab;
    let title = format!("renamed-{}", unique());
    let r = recorded(&t).await;
    assert_eq!(
        r.act(ActionRequest::RenameTab {
            tab_id: tab,
            title: title.clone(),
        })
        .await,
        Ok(ActionOutcome::Done)
    );
    t.wait_listed(pane.id, "the new tab title", |p| p.tab_title == title)
        .await;
    let ours = only_action(r.finish().await);

    let (_, cli) = cli_action(&t, &["set-tab-title", "--tab-id", &tab.to_string(), &title]).await;
    assert!(matches!(ours, Pdu::TabTitleChanged(_)), "{ours:?}");
    assert_eq!(ours, cli);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn rename_workspace_sends_what_cli_rename_workspace_sends() {
    let t = throwaway();
    let old = format!("act-old-{}", unique());
    let new = format!("act-new-{}", unique());
    let pane = t.spawn_window(&old);
    t.wait_listed(pane.id, "the pane", |_| true).await;
    let r = recorded(&t).await;
    assert_eq!(
        r.act(ActionRequest::RenameWorkspace {
            old: old.clone(),
            new: new.clone(),
        })
        .await,
        Ok(ActionOutcome::Done)
    );
    t.wait_listed(pane.id, "the renamed workspace", |p| p.workspace == new)
        .await;
    let ours = only_action(r.finish().await);

    let (_, cli) = cli_action(&t, &["rename-workspace", "--workspace", &old, &new]).await;
    assert!(matches!(ours, Pdu::RenameWorkspace(_)), "{ours:?}");
    assert_eq!(ours, cli);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn show_on_desktop_sends_what_cli_activate_pane_sends_on_its_own_session() {
    let t = throwaway();
    let shown = t.spawn_shell();
    let mut r = recorded(&t).await;
    // A split through iWez registers the session's client id, and the new pane becomes the tab's
    // active pane.
    let (other, _, _) = spawned(
        r.act(ActionRequest::SplitPane {
            pane: shown.id,
            direction: SplitDirection::Right,
        })
        .await,
    );
    let _other = FixturePane { t: &t, id: other };
    t.wait_listed(other, "the new pane active", |p| p.active)
        .await;
    assert!(!t.listed(shown.id).unwrap().active);
    let clients = t.clients();
    assert!(
        clients.iter().any(|(host, _)| *host == r.hostname),
        "the main session registered no client: {clients:?}"
    );

    r.show_on_desktop(shown.id)
        .await
        .expect("show on desktop");
    t.wait_listed(shown.id, "the shown pane active", |p| p.active)
        .await;
    // §4.3: the side session never registers, and the main session has no focused pane.
    let clients = t.clients();
    assert!(
        clients
            .iter()
            .filter(|(host, _)| host.starts_with("iWez"))
            .all(|(_, focused)| focused.is_none()),
        "an iWez client has a focused pane: {clients:?}"
    );
    let mut sent = r.finish().await;
    assert_eq!(sent.side.len(), 1, "one side session");
    let main: Vec<&str> = sent.main.iter().flat_map(|s| non_read(s)).collect();
    assert_eq!(main, ["SetClientId", "SplitPane"]);
    let ours = sent.side.remove(0).remove(1).pdu;

    let (_, cli) = cli_action(&t, &["activate-pane", "--pane-id", &shown.id.to_string()]).await;
    assert!(matches!(ours, Pdu::SetFocusedPane(_)), "{ours:?}");
    assert_eq!(ours, cli);
}

// ---------------------------------------------------------------- resize to phone (§10.6)

/// The phone size the resize-to-phone tests ask for: smaller than either half of a split tab.
const PHONE_COLS: u16 = 37;
const PHONE_ROWS: u16 = 19;

/// A shell pane split right by `wezterm cli split-pane`: (the left pane, the right pane), both
/// listed, the right one the tab's active pane.
async fn split_tab(t: &Throwaway) -> (FixturePane<'_>, FixturePane<'_>) {
    let left = t.spawn_shell();
    t.wait_listed(left.id, "the pane", |_| true).await;
    let right = cli_pane(
        t,
        &t.cli(&["split-pane", "--pane-id", &left.id.to_string(), "--right"]),
    );
    t.wait_listed(right.id, "the new pane active", |p| p.active)
        .await;
    (left, right)
}

/// Every pane of `tab` as `wezterm cli list` shows it, by pane id: (pane, cols, rows, left_col,
/// top_row, active, zoomed).
fn tab_layout(t: &Throwaway, tab: u64) -> Vec<(u64, u64, u64, u64, u64, bool, bool)> {
    let mut panes: Vec<_> = t
        .list()
        .into_iter()
        .filter(|p| p.tab == tab)
        .map(|p| (p.pane, p.cols, p.rows, p.left_col, p.top_row, p.active, p.zoomed))
        .collect();
    panes.sort();
    panes
}

/// `pdu` is `SetPaneZoomed { containing_tab_id: tab, pane_id: pane, zoomed }`.
fn assert_set_pane_zoomed(pdu: &Pdu, tab: u64, pane: u64, zoomed: bool) {
    match pdu {
        Pdu::SetPaneZoomed(z) => assert_eq!(
            (z.containing_tab_id as u64, z.pane_id as u64, z.zoomed),
            (tab, pane, zoomed),
            "SetPaneZoomed (tab, pane, zoomed)"
        ),
        other => panic!("want SetPaneZoomed: {other:?}"),
    }
}

/// scripts/pdu-trace-check.sh --expect passes on `lines` (written, with `expected` as the expect
/// file, into the throwaway directory).
fn assert_trace_check_passes(t: &Throwaway, lines: &[String], expected: &[&str]) {
    let id = unique();
    let trace = t.dir.join(format!("trace-{id}.log"));
    let expect = t.dir.join(format!("trace-{id}.expect"));
    std::fs::write(&trace, lines.join("\n") + "\n").unwrap();
    std::fs::write(&expect, expected.join("\n") + "\n").unwrap();
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../scripts/pdu-trace-check.sh");
    let out = Command::new("/bin/bash")
        .arg(script)
        .arg("--expect")
        .arg(&expect)
        .arg(&trace)
        .output()
        .unwrap();
    let _ = std::fs::remove_file(&trace);
    let _ = std::fs::remove_file(&expect);
    assert!(
        out.status.success(),
        "pdu-trace-check.sh failed ({}):\n{}{}\ntrace:\n{}",
        out.status,
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr),
        lines.join("\n")
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn resize_to_phone_sends_what_cli_zoom_pane_zoom_sends_then_resize() {
    let t = throwaway();
    let (left, right) = split_tab(&t).await;
    let tab = t.listed(right.id).unwrap().tab;
    let r = recorded(&t).await;
    assert_eq!(
        r.act(ActionRequest::ResizeToPhone {
            tab_id: tab,
            pane: right.id,
            cols: PHONE_COLS,
            rows: PHONE_ROWS,
        })
        .await,
        Ok(ActionOutcome::Done)
    );
    let phone = (u64::from(PHONE_COLS), u64::from(PHONE_ROWS));
    let zoomed = t
        .wait_listed(right.id, "the pane zoomed at the phone size", |p| {
            p.zoomed && (p.cols, p.rows) == phone
        })
        .await;
    assert!(zoomed.active, "the zoomed pane is not active: {zoomed:?}");
    let other = t.listed(left.id).expect("the other pane is still listed");
    assert!(!other.zoomed, "the other pane is zoomed: {other:?}");

    let granted = granted_pdus(r.finish().await);
    let granted_names: Vec<&str> = granted.iter().map(Pdu::pdu_name).collect();
    assert_eq!(granted_names, ["SetClientId", "SetPaneZoomed", "Resize"]);
    let ours = &granted[1];
    assert_set_pane_zoomed(ours, tab, right.id, true);
    match &granted[2] {
        Pdu::Resize(resize) => assert_eq!(
            (
                resize.containing_tab_id as u64,
                resize.pane_id as u64,
                resize.size.cols as u64,
                resize.size.rows as u64
            ),
            (tab, right.id, phone.0, phone.1),
            "Resize (tab, pane, cols, rows)"
        ),
        other => panic!("want Resize: {other:?}"),
    }

    let (_, cli) = cli_action(
        &t,
        &["zoom-pane", "--pane-id", &right.id.to_string(), "--zoom"],
    )
    .await;
    assert_eq!(*ours, cli);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn restore_pane_size_sends_what_cli_zoom_pane_unzoom_sends_and_restores_every_pane() {
    let t = throwaway();
    let (_left, right) = split_tab(&t).await;
    let tab = t.listed(right.id).unwrap().tab;
    let before = tab_layout(&t, tab);
    assert_eq!(before.len(), 2, "a split tab: {before:?}");
    assert!(before.iter().all(|p| !p.6), "a pane is zoomed already: {before:?}");
    let r = recorded(&t).await;
    let trace = r.trace.clone();
    assert_eq!(
        r.act(ActionRequest::ResizeToPhone {
            tab_id: tab,
            pane: right.id,
            cols: PHONE_COLS,
            rows: PHONE_ROWS,
        })
        .await,
        Ok(ActionOutcome::Done)
    );
    t.wait_listed(right.id, "the pane zoomed at the phone size", |p| {
        p.zoomed && (p.cols, p.rows) == (u64::from(PHONE_COLS), u64::from(PHONE_ROWS))
    })
    .await;
    assert_eq!(
        r.act(ActionRequest::RestorePaneSize {
            tab_id: tab,
            pane: right.id,
        })
        .await,
        Ok(ActionOutcome::Done)
    );
    t.wait_listed(right.id, "the pane unzoomed", |p| !p.zoomed)
        .await;
    assert_eq!(
        tab_layout(&t, tab),
        before,
        "every pane's (pane, cols, rows, left_col, top_row, active, zoomed) after the restore"
    );

    let granted = granted_pdus(r.finish().await);
    let granted_names: Vec<&str> = granted.iter().map(Pdu::pdu_name).collect();
    assert_eq!(
        granted_names,
        ["SetClientId", "SetPaneZoomed", "Resize", "SetPaneZoomed"]
    );
    let ours = &granted[3];
    assert_set_pane_zoomed(ours, tab, right.id, false);
    assert_trace_check_passes(
        &t,
        &trace.lines(),
        &[
            "pdu=SetClientId class=input",
            "pdu=SetPaneZoomed class=action zoomed=true",
            "pdu=Resize class=action",
            "pdu=SetPaneZoomed class=action zoomed=false",
        ],
    );

    let (_, cli) = cli_action(
        &t,
        &["zoom-pane", "--pane-id", &right.id.to_string(), "--unzoom"],
    )
    .await;
    assert_eq!(*ours, cli);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn resize_to_phone_refuses_a_pane_that_is_not_the_tabs_active_pane() {
    let t = throwaway();
    let (left, right) = split_tab(&t).await;
    let tab = t.listed(left.id).unwrap().tab;
    let before = tab_layout(&t, tab);
    assert!(
        before.iter().any(|p| p.0 == left.id && !p.5),
        "the left pane is the active pane: {before:?}"
    );
    let r = recorded(&t).await;
    r.live.wait_pane_known(0, right.id).await;
    let refused = r
        .act(ActionRequest::ResizeToPhone {
            tab_id: tab,
            pane: left.id,
            cols: PHONE_COLS,
            rows: PHONE_ROWS,
        })
        .await;
    assert!(refused.is_err(), "not refused: {refused:?}");
    assert_eq!(r.traced_actions(), 0, "action PDUs traced for a refused request");
    assert_eq!(tab_layout(&t, tab), before, "the tab changed");
    let granted = granted_pdus(r.finish().await);
    let granted_names: Vec<&str> = granted.iter().map(Pdu::pdu_name).collect();
    assert!(
        granted_names.is_empty(),
        "a refused resize to phone sent {granted_names:?}"
    );
}

/// Whether `e` is a model that shows `pane` zoomed.
fn model_shows_zoomed(e: &Event, pane: u64) -> bool {
    match e {
        Event::Model { workspaces, .. } => workspaces
            .iter()
            .flat_map(|w| &w.tabs)
            .flat_map(|t| &t.panes)
            .any(|p| p.pane_id == pane && p.is_zoomed),
        _ => false,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn resize_to_phone_refuses_a_tab_the_desktop_zoomed_while_connected() {
    // §4.3: the zoom is refused unsent when the tab is already zoomed. The desktop zooms the
    // tab's active pane after the phone's session is up, so the refusal depends on the real mux
    // telling the session about the zoom, not on the first ListPanes.
    let t = throwaway();
    let (_left, right) = split_tab(&t).await;
    let tab = t.listed(right.id).unwrap().tab;
    let r = recorded(&t).await;
    let from = r.live.wait_pane_known(0, right.id).await;
    t.cli(&["zoom-pane", "--pane-id", &right.id.to_string(), "--zoom"]);
    let zoomed = t
        .wait_listed(right.id, "the desktop's zoom", |p| p.zoomed)
        .await;
    r.live
        .wait(from, "a model showing the desktop's zoom", |e| {
            model_shows_zoomed(e, right.id)
        })
        .await;
    let before = tab_layout(&t, tab);
    let refused = r
        .act(ActionRequest::ResizeToPhone {
            tab_id: tab,
            pane: right.id,
            cols: PHONE_COLS,
            rows: PHONE_ROWS,
        })
        .await;
    assert!(
        refused
            .as_ref()
            .is_err_and(|e| e.contains("already has a zoomed pane")),
        "not refused as an already zoomed tab: {refused:?}"
    );
    assert_eq!(r.traced_actions(), 0, "action PDUs traced for a refused request");
    assert_eq!(tab_layout(&t, tab), before, "the tab changed");
    let still = t.listed(right.id).expect("the zoomed pane is still listed");
    assert_eq!(
        (still.cols, still.rows, still.zoomed),
        (zoomed.cols, zoomed.rows, true),
        "the desktop's zoom changed"
    );
    let granted = granted_pdus(r.finish().await);
    let granted_names: Vec<&str> = granted.iter().map(Pdu::pdu_name).collect();
    assert!(
        granted_names.is_empty(),
        "a refused resize to phone sent {granted_names:?}"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn a_desktop_unzoom_during_the_hold_cancels_the_resize_to_phone() {
    // §10.6: the Resize of a resize to phone is held after the zoom's reply. The desktop unzooms
    // the tab as soon as the phone's model shows the zoom, well inside the 500 ms hold. A Resize
    // of the unzoomed pane would rewrite the tab's split sizes, which no unzoom undoes, so none
    // may go out, and the action fails.
    let t = throwaway();
    let (_left, right) = split_tab(&t).await;
    let tab = t.listed(right.id).unwrap().tab;
    let before = tab_layout(&t, tab);
    assert!(before.iter().all(|p| !p.6), "a pane is zoomed already: {before:?}");
    let r = recorded(&t).await;
    let from = r.live.wait_pane_known(0, right.id).await;
    let id = r.live.client.action(ActionRequest::ResizeToPhone {
        tab_id: tab,
        pane: right.id,
        cols: PHONE_COLS,
        rows: PHONE_ROWS,
    });
    r.live
        .wait(from, "a model showing the phone's zoom", |e| {
            model_shows_zoomed(e, right.id)
        })
        .await;
    t.cli(&["zoom-pane", "--pane-id", &right.id.to_string(), "--unzoom"]);
    let (_, found) = r
        .live
        .wait(from, &format!("the result of action {id}"), |e| {
            matches!(e, Event::ActionResult { id: got, .. } if *got == id)
        })
        .await;
    let Event::ActionResult { result, .. } = found.event else {
        unreachable!()
    };
    assert_eq!(
        result,
        Err(format!(
            "pane {} is no longer the zoomed pane of tab {tab}; it was not resized",
            right.id
        ))
    );
    // Past the hold, so a Resize still held would have gone out.
    tokio::time::sleep(Duration::from_millis(800)).await;
    assert_eq!(
        tab_layout(&t, tab),
        before,
        "every pane's (pane, cols, rows, left_col, top_row, active, zoomed) after the unzoom"
    );
    let granted = granted_pdus(r.finish().await);
    let granted_names: Vec<&str> = granted.iter().map(Pdu::pdu_name).collect();
    assert_eq!(granted_names, ["SetClientId", "SetPaneZoomed"], "no Resize");
    assert_set_pane_zoomed(&granted[1], tab, right.id, true);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn a_restore_during_the_hold_cancels_the_resize_to_phone() {
    // §10.6: a restore sent while the Resize is held unzooms the tab at once; the held Resize
    // must not follow it, or it would rewrite the unzoomed tab's split sizes.
    let t = throwaway();
    let (_left, right) = split_tab(&t).await;
    let tab = t.listed(right.id).unwrap().tab;
    let before = tab_layout(&t, tab);
    assert!(before.iter().all(|p| !p.6), "a pane is zoomed already: {before:?}");
    let r = recorded(&t).await;
    let from = r.live.wait_pane_known(0, right.id).await;
    let id = r.live.client.action(ActionRequest::ResizeToPhone {
        tab_id: tab,
        pane: right.id,
        cols: PHONE_COLS,
        rows: PHONE_ROWS,
    });
    r.live
        .wait(from, "a model showing the phone's zoom", |e| {
            model_shows_zoomed(e, right.id)
        })
        .await;
    assert_eq!(
        r.act(ActionRequest::RestorePaneSize {
            tab_id: tab,
            pane: right.id,
        })
        .await,
        Ok(ActionOutcome::Done)
    );
    let (_, found) = r
        .live
        .wait(from, &format!("the result of action {id}"), |e| {
            matches!(e, Event::ActionResult { id: got, .. } if *got == id)
        })
        .await;
    let Event::ActionResult { result, .. } = found.event else {
        unreachable!()
    };
    assert_eq!(
        result,
        Err(format!(
            "restored before the resize went out; pane {} was not resized",
            right.id
        ))
    );
    // Past the hold, so a Resize still held would have gone out.
    tokio::time::sleep(Duration::from_millis(800)).await;
    assert_eq!(
        tab_layout(&t, tab),
        before,
        "every pane's (pane, cols, rows, left_col, top_row, active, zoomed) after the restore"
    );
    let granted = granted_pdus(r.finish().await);
    let granted_names: Vec<&str> = granted.iter().map(Pdu::pdu_name).collect();
    assert_eq!(
        granted_names,
        ["SetClientId", "SetPaneZoomed", "SetPaneZoomed"],
        "no Resize"
    );
    assert_set_pane_zoomed(&granted[1], tab, right.id, true);
    assert_set_pane_zoomed(&granted[2], tab, right.id, false);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn a_session_cut_during_the_hold_says_the_pane_stays_zoomed_and_a_new_session_restores_it() {
    // §10.6: the connection drops while the Resize is held. The mux keeps the pane zoomed, so the
    // result must say it stays zoomed (the app keeps offering the restore on that text), no
    // Resize may have gone out, and a restore from the next session returns every pane of the
    // tab to its size and position.
    let t = throwaway();
    let (_left, right) = split_tab(&t).await;
    let tab = t.listed(right.id).unwrap().tab;
    let before = tab_layout(&t, tab);
    assert!(before.iter().all(|p| !p.6), "a pane is zoomed already: {before:?}");
    let mut r = recorded(&t).await;
    let from = r.live.wait_pane_known(0, right.id).await;
    let id = r.live.client.action(ActionRequest::ResizeToPhone {
        tab_id: tab,
        pane: right.id,
        cols: PHONE_COLS,
        rows: PHONE_ROWS,
    });
    r.live
        .wait(from, "a model showing the phone's zoom", |e| {
            model_shows_zoomed(e, right.id)
        })
        .await;
    r.relay.cut();
    r.live.session_end().await;
    let (_, found) = r
        .live
        .wait(from, &format!("the result of action {id}"), |e| {
            matches!(e, Event::ActionResult { id: got, .. } if *got == id)
        })
        .await;
    let Event::ActionResult { result, .. } = found.event else {
        unreachable!()
    };
    let reason = result.expect_err("a resize whose session was cut during the hold");
    assert!(
        reason.contains(&format!("pane {} stays zoomed", right.id)),
        "the result does not say the pane stays zoomed: {reason}"
    );
    // Past the hold: the mux still has the pane zoomed, at the tab's size, not the phone's.
    tokio::time::sleep(Duration::from_millis(800)).await;
    let zoomed = t.listed(right.id).expect("the pane is still listed");
    assert!(zoomed.zoomed, "the mux unzoomed the pane: {zoomed:?}");
    assert_ne!(
        (zoomed.cols, zoomed.rows),
        (u64::from(PHONE_COLS), u64::from(PHONE_ROWS)),
        "the held Resize went out"
    );

    let from = r.live.reconnect(&r.relay.path).await;
    r.live
        .wait(from, "the next session's model showing the zoom", |e| {
            model_shows_zoomed(e, right.id)
        })
        .await;
    assert_eq!(
        r.act(ActionRequest::RestorePaneSize {
            tab_id: tab,
            pane: right.id,
        })
        .await,
        Ok(ActionOutcome::Done)
    );
    t.wait_listed(right.id, "the pane unzoomed", |p| !p.zoomed)
        .await;
    assert_eq!(
        tab_layout(&t, tab),
        before,
        "every pane's (pane, cols, rows, left_col, top_row, active, zoomed) after the restore"
    );

    let sent = r.finish().await;
    assert!(sent.side.is_empty(), "no side session");
    let granted: Vec<Vec<Pdu>> = sent
        .main
        .into_iter()
        .map(|s| {
            s.into_iter()
                .map(|d| d.pdu)
                .filter(|p| !READ_PDUS.contains(&p.pdu_name()))
                .collect()
        })
        .collect();
    let names: Vec<Vec<&str>> = granted
        .iter()
        .map(|s| s.iter().map(Pdu::pdu_name).collect())
        .collect();
    assert_eq!(
        names,
        [
            vec!["SetClientId", "SetPaneZoomed"],
            vec!["SetClientId", "SetPaneZoomed"]
        ],
        "no Resize in either session"
    );
    assert_set_pane_zoomed(&granted[0][1], tab, right.id, true);
    assert_set_pane_zoomed(&granted[1][1], tab, right.id, false);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn browsing_sends_no_action_pdu_and_each_action_sends_exactly_one() {
    let t = throwaway();
    let pane = t.spawn_fixture("busy.pl", &["50", "100"]);
    let tab = t.wait_listed(pane.id, "the pane", |_| true).await.tab;
    let mut r = recorded(&t).await;
    r.live.wait_pane_known(0, pane.id).await;
    r.live.client.subscribe(pane.id, proto::Lod::Full, 10.0);
    let (_, full) = r
        .live
        .wait(0, "a FULL frame", |e| is_live_full(e, pane.id))
        .await;
    let top = frame(&full.event, pane.id).unwrap().top;
    r.live.client.scrollback(pane.id, top, 20);
    r.live.client.probe(5);
    r.live.client.resync();
    r.live.client.mark_seen(pane.id);
    r.live
        .wait(0, "ProbeReply 5", |e| matches!(e, Event::ProbeReply { id: 5, .. }))
        .await;
    tokio::time::sleep(Duration::from_secs(1)).await;
    r.live.client.close();
    r.live.session_end().await;
    assert!(
        parse_trace(&r.trace.lines())
            .iter()
            .all(|l| pdu_class(&l.pdu) == Some("read")),
        "the browse-only session traced a non-read PDU"
    );

    r.live.reconnect(&r.relay.path).await;
    for n in 1..=3 {
        assert_eq!(
            r.act(ActionRequest::RenameTab {
                tab_id: tab,
                title: format!("grant-{n}"),
            })
            .await,
            Ok(ActionOutcome::Done)
        );
        assert_eq!(r.traced_actions(), n, "action PDUs after {n} actions");
    }
    let sent = r.finish().await;
    assert_eq!(sent.main.len(), 2);
    assert_eq!(
        non_read(&sent.main[0]),
        Vec::<&str>::new(),
        "the browse-only session"
    );
    assert_eq!(
        non_read(&sent.main[1]),
        [
            "SetClientId",
            "TabTitleChanged",
            "TabTitleChanged",
            "TabTitleChanged"
        ]
    );
}

const NO_MODS: KeyMods = KeyMods {
    shift: false,
    ctrl: false,
    alt: false,
    sup: false,
};

fn key(key: KeyName) -> InputRequest {
    InputRequest::Key { key, mods: NO_MODS }
}

fn key_with(key: KeyName, mods: KeyMods) -> InputRequest {
    InputRequest::Key { key, mods }
}

/// The pane of an input PDU.
fn input_pane(pdu: &Pdu) -> Option<usize> {
    match pdu {
        Pdu::SendKeyDown(k) => Some(k.pane_id),
        Pdu::SendPaste(p) => Some(p.pane_id),
        Pdu::WriteToPane(w) => Some(w.pane_id),
        Pdu::SendMouseEvent(m) => Some(m.pane_id),
        _ => None,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn input_needs_a_grant_and_reaches_the_pane_byte_for_byte() {
    let t = throwaway();
    let keys = t.spawn_keys().await;
    let other = t.spawn_shell();
    let r = recorded(&t).await;
    let c = &r.live.client;
    assert!(
        !c.send_input(keys.id, key(KeyName::Char('u'))),
        "input without a grant"
    );

    c.arm_input(keys.id);
    assert_eq!(c.armed_panes(), vec![keys.id]);
    let alt = KeyMods {
        alt: true,
        ..NO_MODS
    };
    let ctrl = KeyMods {
        ctrl: true,
        ..NO_MODS
    };
    let armed: Vec<(InputRequest, &[u8])> = vec![
        (key(KeyName::Enter), b"\r"),
        // keys.pl turned signals off: Ctrl-C arrives as the byte.
        (key_with(KeyName::Char('c'), ctrl), b"\x03"),
        (key(KeyName::Up), b"\x1b[A"),
        (key(KeyName::Down), b"\x1b[B"),
        (key(KeyName::Right), b"\x1b[C"),
        (key(KeyName::Left), b"\x1b[D"),
        (key_with(KeyName::Char('x'), alt), b"\x1bx"),
        // keys.pl never asks for bracketed paste.
        (
            InputRequest::Paste("paste ok é".into()),
            "paste ok é".as_bytes(),
        ),
        (InputRequest::Write(vec![0x01, 0x7f, 0x1b]), b"\x01\x7f\x1b"),
    ];
    let mut want = Vec::new();
    for (req, bytes) in armed {
        assert!(c.send_input(keys.id, req.clone()), "armed {req:?}");
        want.extend_from_slice(bytes);
    }
    assert!(
        !c.send_input(other.id, key(KeyName::Char('o'))),
        "input for a pane that is not armed"
    );
    // Disarming discards armed input not sent yet (§6.6), so let it all arrive first.
    t.wait_keys(keys.id, &want).await;
    c.disarm_input(keys.id);
    assert_eq!(c.armed_panes(), Vec::<u64>::new());
    assert!(
        !c.send_input(keys.id, key(KeyName::Char('d'))),
        "input after disarming"
    );
    assert!(c.send_input_once(keys.id, vec![key(KeyName::Char('z')), key(KeyName::Enter)]));
    want.extend_from_slice(b"z\r");
    assert_eq!(
        c.armed_panes(),
        Vec::<u64>::new(),
        "a one-shot grant does not arm input"
    );
    t.wait_keys(keys.id, &want).await;

    let sent = r.finish().await;
    let main: Vec<&DecodedPdu> = sent.main.iter().flatten().collect();
    let granted: Vec<&str> = main
        .iter()
        .map(|d| d.pdu.pdu_name())
        .filter(|n| !READ_PDUS.contains(n))
        .collect();
    let mut expected = vec!["SetClientId"];
    expected.extend(["SendKeyDown"; 7]);
    expected.extend(["SendPaste", "WriteToPane", "SendKeyDown", "SendKeyDown"]);
    assert_eq!(granted, expected);
    for d in main {
        if let Some(pane) = input_pane(&d.pdu) {
            assert_eq!(pane as u64, keys.id, "input for another pane: {:?}", d.pdu);
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn two_hundred_mixed_keys_arrive_in_order() {
    let t = throwaway();
    let keys = t.spawn_keys().await;
    let r = recorded(&t).await;
    let c = &r.live.client;
    c.arm_input(keys.id);
    let alt = KeyMods {
        alt: true,
        ..NO_MODS
    };
    let mut want = Vec::new();
    for i in 0..200u32 {
        let letter = char::from(b'a' + (i % 26) as u8);
        let (req, bytes): (InputRequest, Vec<u8>) = match i % 8 {
            0..=2 => (key(KeyName::Char(letter)), vec![letter as u8]),
            3 => (key(KeyName::Enter), b"\r".to_vec()),
            4 => (key(KeyName::Up), b"\x1b[A".to_vec()),
            5 => (key_with(KeyName::Char(letter), alt), vec![0x1b, letter as u8]),
            6 => (key(KeyName::Backspace), vec![0x7f]),
            _ => (key(KeyName::Tab), b"\t".to_vec()),
        };
        // Every fifth key is a key-row tap: its own one-shot grant, in line with the rest.
        let queued = if i % 5 == 0 {
            c.send_input_once(keys.id, vec![req])
        } else {
            c.send_input(keys.id, req)
        };
        assert!(queued, "key {i}");
        want.extend(bytes);
    }
    t.wait_keys(keys.id, &want).await;
    let sent = r.finish().await;
    let granted: Vec<&str> = sent.main.iter().flat_map(|s| non_read(s)).collect();
    assert_eq!(granted.len(), 201, "SetClientId and 200 keys: {granted:?}");
    assert!(granted[1..].iter().all(|n| *n == "SendKeyDown"));
}

fn wheel(direction: WheelDirection, column: u16, row: u16) -> InputRequest {
    InputRequest::Wheel {
        direction,
        column,
        row,
        mods: NO_MODS,
    }
}

/// Subscribes `pane` and waits for a live FULL frame of it: by then the client has handled a
/// render push of the pane, so its `mouse_grabbed` state is known. Returns that frame.
async fn watched(live: &Live, pane: u64) -> proto::PaneFrame {
    live.client.subscribe(pane, proto::Lod::Full, 10.0);
    let (_, found) = live
        .wait(0, &format!("a FULL frame for pane {pane}"), |e| {
            is_live_full(e, pane)
        })
        .await;
    frame(&found.event, pane).unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn a_wheel_reaches_a_mouse_grabbing_pane_only_while_it_is_armed_and_grabbed() {
    let t = throwaway();
    let mouse = t.spawn_mouse().await;
    let shell = t.spawn_shell();
    t.wait_listed(shell.id, "the shell pane", |_| true).await;
    let r = recorded(&t).await;
    let c = &r.live.client;
    let grabbed = watched(&r.live, mouse.id).await;
    assert_ne!(grabbed.mode_bits & proto::MODE_MOUSE_GRABBED, 0, "mouse.pl grabbed the mouse");
    let plain = watched(&r.live, shell.id).await;
    assert_eq!(plain.mode_bits & proto::MODE_MOUSE_GRABBED, 0, "a shell does not");

    assert!(
        !c.send_input(mouse.id, wheel(WheelDirection::Up, 4, 2)),
        "grabbed but not armed"
    );
    c.arm_input(mouse.id);
    c.arm_input(shell.id);
    assert!(
        !c.send_input(shell.id, wheel(WheelDirection::Up, 4, 2)),
        "armed but not grabbed"
    );
    assert!(
        !c.send_input_once(mouse.id, vec![wheel(WheelDirection::Up, 4, 2)]),
        "a wheel is never one-shot"
    );
    assert!(c.send_input(mouse.id, wheel(WheelDirection::Up, 4, 2)));
    assert!(c.send_input(mouse.id, wheel(WheelDirection::Down, 0, 0)));
    // wezterm's SGR (DECSET 1006) wheel report: ESC [ < 64 (up) or 65 (down) ; COL+1 ; ROW+1 M.
    t.wait_keys(mouse.id, b"\x1b[<64;5;3M\x1b[<65;1;1M").await;

    let sent = r.finish().await;
    let main: Vec<&DecodedPdu> = sent.main.iter().flatten().collect();
    let granted: Vec<&str> = main
        .iter()
        .map(|d| d.pdu.pdu_name())
        .filter(|n| !READ_PDUS.contains(n))
        .collect();
    assert_eq!(granted, ["SetClientId", "SendMouseEvent", "SendMouseEvent"]);
    for d in main {
        if let Some(pane) = input_pane(&d.pdu) {
            assert_eq!(pane as u64, mouse.id, "input for another pane: {:?}", d.pdu);
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn two_armed_panes_both_type_and_disarming_one_keeps_the_other_armed() {
    let t = throwaway();
    let first = t.spawn_keys().await;
    let second = t.spawn_keys().await;
    let r = recorded(&t).await;
    let c = &r.live.client;
    c.arm_input(first.id);
    c.arm_input(second.id);
    let mut armed = vec![first.id, second.id];
    armed.sort_unstable();
    assert_eq!(c.armed_panes(), armed);
    assert!(c.send_input(first.id, key(KeyName::Char('a'))));
    assert!(c.send_input(second.id, key(KeyName::Char('b'))));
    assert!(c.send_input(first.id, key(KeyName::Char('c'))));
    t.wait_keys(first.id, b"ac").await;
    t.wait_keys(second.id, b"b").await;

    c.disarm_input(first.id);
    assert_eq!(c.armed_panes(), vec![second.id]);
    assert!(!c.send_input(first.id, key(KeyName::Char('x'))), "disarmed");
    assert!(c.send_input(second.id, key(KeyName::Char('d'))), "still armed");
    t.wait_keys(second.id, b"bd").await;
    c.disarm_all_input();
    assert_eq!(c.armed_panes(), Vec::<u64>::new());
    assert!(!c.send_input(second.id, key(KeyName::Char('y'))));
    t.wait_keys(first.id, b"ac").await;

    let sent = r.finish().await;
    let granted: Vec<&str> = sent.main.iter().flat_map(|s| non_read(s)).collect();
    assert_eq!(
        granted,
        ["SetClientId", "SendKeyDown", "SendKeyDown", "SendKeyDown", "SendKeyDown"]
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a throwaway mux: make test-throwaway"]
async fn set_client_id_goes_once_per_session_at_the_first_grant_and_again_after_a_reconnect() {
    let t = throwaway();
    let keys = t.spawn_keys().await;
    let tab = t.wait_listed(keys.id, "the pane", |_| true).await.tab;
    let mut r = recorded(&t).await;

    // A browse-only session.
    r.live.wait_pane_known(0, keys.id).await;
    r.live.client.subscribe(keys.id, proto::Lod::Full, 10.0);
    r.live
        .wait(0, "a FULL frame", |e| is_live_full(e, keys.id))
        .await;
    r.live.client.close();
    r.live.session_end().await;

    // Input and an action: SetClientId once, before the first of them.
    r.live.reconnect(&r.relay.path).await;
    r.live.client.arm_input(keys.id);
    assert!(r.live.client.send_input(keys.id, key(KeyName::Char('a'))));
    assert!(r.live.client.send_input(keys.id, key(KeyName::Char('b'))));
    assert_eq!(
        r.act(ActionRequest::RenameTab {
            tab_id: tab,
            title: "client-id".into(),
        })
        .await,
        Ok(ActionOutcome::Done)
    );
    t.wait_keys(keys.id, b"ab").await;
    r.live.client.close();
    r.live.session_end().await;

    // The grant outlives the session; the next session sends SetClientId again.
    r.live.reconnect(&r.relay.path).await;
    assert!(r.live.client.send_input(keys.id, key(KeyName::Char('c'))));
    t.wait_keys(keys.id, b"abc").await;

    let sent = r.finish().await;
    let per_session: Vec<Vec<&str>> = sent.main.iter().map(|s| non_read(s)).collect();
    assert_eq!(
        per_session,
        [
            vec![],
            vec!["SetClientId", "SendKeyDown", "SendKeyDown", "TabTitleChanged"],
            vec!["SetClientId", "SendKeyDown"],
        ]
    );
}
