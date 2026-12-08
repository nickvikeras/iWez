//! macOS harness for iwez-core: drives the exact FFI-facing `MuxHost` / `test_connection` with Rust
//! implementations of the foreign traits (a p256 software signer instead of the Secure Enclave).
//!
//!   iwez-core-cli pubkey <p256-scalar-hex> [comment]      → authorized_keys line
//!   iwez-core-cli run  <connection flags> [--secs N] [--subscribe PANE] [--resume-at SECS]
//!                      [--network-changed-at SECS]
//!   iwez-core-cli test <connection flags>
//!   iwez-core-cli upload <connection flags> --dir DIR --name NAME --file PATH
//!   iwez-core-cli forward <connection flags> --ports PORT[,PORT…] [--secs N]
//!   iwez-core-cli places <connection flags> --program PATH
//!
//! Connection flags: --host H --port P --user U --key-hex K [--pin SHA256:…] --socket S
//!                   [--exec-wezterm PATH] [--lan-host L] [--trace-pdus FILE]
//!
//! `run` prints one stdout line per observer or sink callback (`t=<s> <kind> …`) and a final
//! `summary` line. Like the app, it asks once for every image the subscribed pane's frames place
//! (§5) and prints each reply as an `image …` line. It ends after `--secs` (0 or absent: never),
//! on SIGINT/SIGTERM, or when the host reaches a terminal state; every run ends with a graceful
//! disconnect. Exit status: 0, or 2 if a terminal state (CodecMismatch, HostKeyUnknown,
//! HostKeyMismatch, AuthFailed, Offline without retry) ended the run. `test` prints one
//! `test …` line; exit 0 iff the result is `Ok`.
//! `upload` connects, waits up to 30 s for `Live`, then runs `MuxHost::upload_file` with PATH's
//! bytes (§10.5: DIR is absolute or `~/…`, NAME the remote file name), prints the observer lines
//! and one `upload ok=… path=… message=…` line, and disconnects; exit 0 iff the upload is ok.
//! `forward` connects, waits up to 30 s for `Live`, then runs `MuxHost::forward_loopback` for the
//! comma-separated PORTs (§4.9: each to `localhost:PORT` on the host), prints every forward event
//! and observer line until the forward ends, `--secs` pass or a signal arrives, then stops it and
//! disconnects; exit 0 iff the forward listened.
//! `places` connects, waits up to 30 s for `Live`, runs `MuxHost::list_places` with PATH (§7.12:
//! absolute or `~/…`), prints the observer lines, one `places ok=… bytes=… message=…` line and
//! then the program's output verbatim, and disconnects; exit 0 iff the run is ok.

use anyhow::{bail, Context};
use iwez_core::*;
use p256::ecdsa::signature::Signer;
use parking_lot::Mutex;
use std::collections::{HashMap, HashSet};
use std::process::ExitCode;
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};
use tokio::signal::unix::{signal, SignalKind};
use tokio::sync::mpsc;

struct SoftSigner(p256::ecdsa::SigningKey);

#[async_trait::async_trait]
impl SshSigner for SoftSigner {
    fn public_key_sec1(&self) -> Vec<u8> {
        self.0
            .verifying_key()
            .to_sec1_point(false)
            .as_bytes()
            .to_vec()
    }
    async fn sign(&self, data: Vec<u8>) -> Result<Vec<u8>, SignerError> {
        let sig: p256::ecdsa::Signature = self.0.sign(&data);
        Ok(sig.to_bytes().to_vec())
    }
}

fn key_from_hex(hex: &str) -> anyhow::Result<p256::ecdsa::SigningKey> {
    let hex = hex.trim();
    anyhow::ensure!(
        hex.len() == 64 && hex.bytes().all(|b| b.is_ascii_hexdigit()),
        "the key must be 64 hex digits (a P-256 scalar)"
    );
    let bytes = (0..32)
        .map(|i| u8::from_str_radix(&hex[2 * i..2 * i + 2], 16))
        .collect::<Result<Vec<u8>, _>>()?;
    Ok(p256::ecdsa::SigningKey::from_slice(&bytes)?)
}

fn authorized_key_line(key: &p256::ecdsa::SigningKey, comment: &str) -> anyhow::Result<String> {
    use russh::keys::ssh_key::{public::EcdsaPublicKey, PublicKey};
    let point = key.verifying_key().to_sec1_point(false);
    let line = PublicKey::from(EcdsaPublicKey::from_sec1_bytes(point.as_bytes())?).to_openssh()?;
    Ok(if comment.is_empty() {
        line
    } else {
        format!("{line} {comment}")
    })
}

/// What the observer tells `run`'s and `upload`'s main loops.
enum Stop {
    Live,
    Terminal,
    Closed,
}

struct Printer {
    t0: Instant,
    last_state: Mutex<String>,
    frames: Mutex<HashMap<u64, u64>>,
    stop: mpsc::UnboundedSender<Stop>,
}

impl Printer {
    fn line(&self, text: std::fmt::Arguments<'_>) {
        println!("t={:.3} {text}", self.t0.elapsed().as_secs_f64());
    }
}

fn model_summary(workspaces: &[MuxWorkspace]) -> String {
    let tabs: usize = workspaces.iter().map(|w| w.tabs.len()).sum();
    let panes: usize = workspaces
        .iter()
        .flat_map(|w| &w.tabs)
        .map(|t| t.panes.len())
        .sum();
    let detail: Vec<String> = workspaces
        .iter()
        .map(|w| {
            let tabs: Vec<String> = w
                .tabs
                .iter()
                .map(|t| {
                    let ids: Vec<String> = t.panes.iter().map(|p| p.pane_id.to_string()).collect();
                    format!("{:?}:{}", t.title, ids.join("+"))
                })
                .collect();
            format!("{:?}[{}]", w.name, tabs.join(","))
        })
        .collect();
    format!(
        "workspaces={} tabs={tabs} panes={panes} {}",
        workspaces.len(),
        detail.join(" ")
    )
}

impl HostObserver for Printer {
    fn on_state(&self, state: HostState) {
        self.line(format_args!("state {state:?}"));
        let name = format!("{state:?}");
        *self.last_state.lock() = name
            .split([' ', '{'])
            .next()
            .unwrap_or_default()
            .to_string();
        let stop = match state {
            HostState::CodecMismatch { .. }
            | HostState::HostKeyUnknown { .. }
            | HostState::HostKeyMismatch { .. }
            | HostState::AuthFailed { .. }
            | HostState::Offline {
                will_retry: false, ..
            } => Some(Stop::Terminal),
            HostState::Closed => Some(Stop::Closed),
            HostState::Live { .. } => Some(Stop::Live),
            _ => None,
        };
        if let Some(stop) = stop {
            let _ = self.stop.send(stop);
        }
    }
    fn on_model(&self, generation: u64, workspaces: Vec<MuxWorkspace>) {
        self.line(format_args!(
            "model gen={generation} {}",
            model_summary(&workspaces)
        ));
    }
    fn on_title(&self, pane: u64, title: String) {
        self.line(format_args!("title pane={pane} {title:?}"));
    }
    fn on_activity(&self, a: PaneActivity) {
        self.line(format_args!(
            "activity pane={} bell={} notification={:?} progress={:?} new_output={}",
            a.pane, a.bell, a.notification, a.progress, a.new_output
        ));
    }
    fn on_marks_dropped(&self) {
        self.line(format_args!("marks_dropped"));
    }
    fn on_alert(&self, a: PaneAlert) {
        self.line(format_args!(
            "alert pane={} ts_ms={} kind={:?}",
            a.pane, a.ts_ms, a.kind
        ));
    }
    fn on_open_url(&self, o: OpenUrlRequest) {
        let ports: Vec<String> = o.callback_ports.iter().map(u16::to_string).collect();
        let ports = if ports.is_empty() { "-".to_string() } else { ports.join(",") };
        self.line(format_args!(
            "open-url pane={} ts_ms={} ports={ports} url={:?}",
            o.pane, o.ts_ms, o.url
        ));
    }
    fn on_palette(&self, p: PanePalette) {
        self.line(format_args!(
            "palette pane={} fg={:06x} bg={:06x} colors={}",
            p.pane,
            p.fg,
            p.bg,
            p.colors.len()
        ));
    }
    fn on_links(&self, pane: u64, links: Vec<PaneLink>) {
        self.line(format_args!("links pane={pane} count={}", links.len()));
    }
    fn on_image(&self, pane: u64, image: PaneImage) {
        let detail = match image.content {
            PaneImageContent::Rgba {
                width,
                height,
                frames,
            } => {
                let ms: Vec<String> = frames.iter().map(|f| f.duration_ms.to_string()).collect();
                format!(
                    "rgba {width}x{height} frames={} bytes={} durations_ms={}",
                    frames.len(),
                    frames.iter().map(|f| f.rgba.len()).sum::<usize>(),
                    ms.join(",")
                )
            }
            PaneImageContent::Encoded { bytes } => {
                let magic: String = bytes.iter().take(8).map(|b| format!("{b:02x}")).collect();
                format!("encoded bytes={} magic={magic}", bytes.len())
            }
            PaneImageContent::Unavailable { reason } => format!("unavailable reason={reason:?}"),
        };
        self.line(format_args!("image pane={pane} id={:016x} {detail}", image.id));
    }
    fn on_pane_gone(&self, pane: u64) {
        self.line(format_args!("pane_gone pane={pane}"));
    }
    fn on_warning(&self, message: String) {
        self.line(format_args!("warning {message}"));
    }
    fn on_ingest(&self, s: IngestSample) {
        let top: Vec<String> = s
            .top_panes
            .iter()
            .map(|p| format!("{}:{:.0}", p.pane, p.bytes_per_s))
            .collect();
        self.line(format_args!(
            "ingest bytes_per_s={:.0} messages_per_s={:.1} tcp_bytes_per_s={:.0} top=[{}]",
            s.bytes_per_s,
            s.messages_per_s,
            s.tcp_bytes_per_s,
            top.join(",")
        ));
    }
    fn on_resume(&self, outcome: ResumeOutcome) {
        self.line(format_args!("resume {outcome:?}"));
    }
    fn on_ssh_event(&self, message: String) {
        self.line(format_args!("ssh {message}"));
    }
    fn on_action_result(&self, result: ActionResult) {
        self.line(format_args!("action-result {result:?}"));
    }
}

struct Sink {
    pane: u64,
    printer: Arc<Printer>,
    /// Weak: the host holds this sink.
    host: Weak<MuxHost>,
    requested_images: Mutex<HashSet<u64>>,
}

impl FrameSink for Sink {
    fn on_frame(&self, frame: Vec<u8>) {
        let n = {
            let mut frames = self.printer.frames.lock();
            let n = frames.entry(self.pane).or_default();
            *n += 1;
            *n
        };
        let detail = match iwez_proto::PaneFrame::decode(&frame) {
            Ok(f) => {
                let placements: Vec<&iwez_proto::ImagePlacement> =
                    f.rows_data.iter().flat_map(|r| &r.images).collect();
                if let Some(host) = self.host.upgrade() {
                    let mut requested = self.requested_images.lock();
                    for p in &placements {
                        if requested.insert(p.image) {
                            host.request_image(self.pane, p.image);
                        }
                    }
                }
                format!(
                    "seq={} flags={}{}{} size={}x{} rows={} epoch={} images={}",
                    f.seq,
                    if f.flags & iwez_proto::FRAME_FULL != 0 {
                        "F"
                    } else {
                        "-"
                    },
                    if f.flags & iwez_proto::FRAME_TEXT_ONLY != 0 {
                        "T"
                    } else {
                        "-"
                    },
                    if f.flags & iwez_proto::FRAME_SCROLLBACK != 0 {
                        "S"
                    } else {
                        "-"
                    },
                    f.cols,
                    f.rows,
                    f.rows_data.len(),
                    f.layout_epoch,
                    placements.len()
                )
            }
            Err(e) => format!("undecodable: {e}"),
        };
        self.printer.line(format_args!(
            "frame pane={} n={n} bytes={} {detail}",
            self.pane,
            frame.len()
        ));
    }
}

/// Minimal `--flag value` parser.
struct Args {
    values: HashMap<String, String>,
}

impl Args {
    fn parse(args: &[String], allowed: &[&str]) -> anyhow::Result<Self> {
        let mut values = HashMap::new();
        let mut it = args.iter();
        while let Some(flag) = it.next() {
            let name = flag
                .strip_prefix("--")
                .with_context(|| format!("unexpected argument {flag:?}"))?;
            if !allowed.contains(&name) {
                bail!("unknown flag --{name}");
            }
            let value = it
                .next()
                .with_context(|| format!("--{name} needs a value"))?;
            values.insert(name.to_string(), value.clone());
        }
        Ok(Args { values })
    }

    fn get(&self, name: &str) -> Option<&str> {
        self.values.get(name).map(String::as_str)
    }

    fn required(&self, name: &str) -> anyhow::Result<&str> {
        self.get(name)
            .with_context(|| format!("--{name} is required"))
    }

    /// A non-negative number of seconds that fits a deadline from now.
    fn secs(&self, name: &str) -> anyhow::Result<Option<Duration>> {
        self.get(name)
            .map(|v| {
                let s: f64 = v.parse().with_context(|| format!("--{name} {v:?}"))?;
                let d = Duration::try_from_secs_f64(s)
                    .map_err(|e| anyhow::anyhow!("--{name} {v:?}: {e}"))?;
                anyhow::ensure!(
                    Instant::now().checked_add(d).is_some(),
                    "--{name} {v:?} is too large"
                );
                Ok(d)
            })
            .transpose()
    }
}

const CONNECTION_FLAGS: [&str; 9] = [
    "host",
    "port",
    "user",
    "key-hex",
    "pin",
    "socket",
    "exec-wezterm",
    "lan-host",
    "trace-pdus",
];

fn host_config(a: &Args) -> anyhow::Result<(HostConfig, p256::ecdsa::SigningKey)> {
    let host = a.required("host")?.to_string();
    let config = HostConfig {
        host_id: format!("cli:{host}"),
        ssh_host: host,
        lan_host: a.get("lan-host").map(str::to_string),
        port: a.get("port").unwrap_or("22").parse().context("--port")?,
        user: a.required("user")?.to_string(),
        pinned_host_key: a.get("pin").map(str::to_string),
        socket_path: a.required("socket")?.to_string(),
        exec_wezterm_path: a.get("exec-wezterm").map(str::to_string),
        pdu_trace_path: a.get("trace-pdus").map(str::to_string),
        client_name: "iWez (iwez-core-cli)".to_string(),
    };
    Ok((config, key_from_hex(a.required("key-hex")?)?))
}

const USAGE: &str = "usage: iwez-core-cli pubkey <hex> [comment]\n       \
     iwez-core-cli run --host H --port P --user U --key-hex K [--pin SHA256:…] --socket S \
     [--exec-wezterm PATH] [--lan-host L] [--trace-pdus FILE] [--secs N] [--subscribe PANE] \
     [--resume-at SECS] [--network-changed-at SECS]\n       \
     iwez-core-cli test --host H --port P --user U --key-hex K [--pin SHA256:…] --socket S \
     [--exec-wezterm PATH] [--lan-host L] [--trace-pdus FILE]\n       \
     iwez-core-cli upload --host H --port P --user U --key-hex K [--pin SHA256:…] --socket S \
     [--exec-wezterm PATH] [--lan-host L] [--trace-pdus FILE] --dir DIR --name NAME --file PATH\n       \
     iwez-core-cli forward --host H --port P --user U --key-hex K [--pin SHA256:…] --socket S \
     [--exec-wezterm PATH] [--lan-host L] [--trace-pdus FILE] --ports PORT[,PORT…] [--secs N]\n       \
     iwez-core-cli places --host H --port P --user U --key-hex K [--pin SHA256:…] --socket S \
     [--exec-wezterm PATH] [--lan-host L] [--trace-pdus FILE] --program PATH";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("pubkey") => pubkey(&args[1..]),
        Some("run") => run(&args[1..]),
        Some("test") => test(&args[1..]),
        Some("upload") => upload(&args[1..]),
        Some("forward") => forward(&args[1..]),
        Some("places") => places(&args[1..]),
        _ => Err(anyhow::anyhow!("{USAGE}")),
    };
    match result {
        Ok(code) => code,
        Err(e) => {
            eprintln!("iwez-core-cli: {e:#}");
            ExitCode::from(64)
        }
    }
}

fn pubkey(args: &[String]) -> anyhow::Result<ExitCode> {
    let key = key_from_hex(args.first().context(USAGE)?)?;
    let comment = args.get(1).map(String::as_str).unwrap_or("iwez-core-cli");
    println!("{}", authorized_key_line(&key, comment)?);
    Ok(ExitCode::SUCCESS)
}

fn run(args: &[String]) -> anyhow::Result<ExitCode> {
    let mut allowed = CONNECTION_FLAGS.to_vec();
    allowed.extend(["secs", "subscribe", "resume-at", "network-changed-at"]);
    let a = Args::parse(args, &allowed)?;
    let (config, key) = host_config(&a)?;
    let secs = a.secs("secs")?.filter(|d| !d.is_zero());
    let resume_at = a.secs("resume-at")?;
    let network_changed_at = a.secs("network-changed-at")?;
    let subscribe: Option<u64> = a
        .get("subscribe")
        .map(str::parse)
        .transpose()
        .context("--subscribe")?;

    println!(
        "config host={} port={} lan_host={} socket={} exec={} pin={} trace={} {}",
        config.ssh_host,
        config.port,
        config.lan_host.as_deref().unwrap_or("-"),
        config.socket_path,
        config.exec_wezterm_path.as_deref().unwrap_or("-"),
        config.pinned_host_key.as_deref().unwrap_or("-"),
        config.pdu_trace_path.as_deref().unwrap_or("-"),
        core_info()
    );
    let (stop_tx, mut stop_rx) = mpsc::unbounded_channel();
    let t0 = Instant::now();
    let printer = Arc::new(Printer {
        t0,
        last_state: Mutex::new("-".into()),
        frames: Mutex::default(),
        stop: stop_tx,
    });
    let host = MuxHost::new(
        config,
        Arc::new(SoftSigner(key)),
        Arc::clone(&printer) as Arc<dyn HostObserver>,
    );
    host.connect();
    let _subscription = subscribe.map(|pane| {
        host.subscribe(
            pane,
            Lod::Full,
            30.0,
            Arc::new(Sink {
                pane,
                printer: Arc::clone(&printer),
                host: Arc::downgrade(&host),
                requested_images: Mutex::default(),
            }),
        )
    });

    let terminal = runtime().block_on(async {
        let mut sigterm = signal(SignalKind::terminate()).context("SIGTERM handler")?;
        let start = tokio::time::Instant::now();
        let at = |d: Option<Duration>| d.map(|d| start + d);
        let (end, mut resume, mut network) = (at(secs), at(resume_at), at(network_changed_at));
        loop {
            tokio::select! {
                _ = tokio::signal::ctrl_c() => { printer.line(format_args!("signal: disconnecting")); return anyhow::Ok(false) }
                _ = sigterm.recv() => { printer.line(format_args!("signal: disconnecting")); return Ok(false) }
                _ = tokio::time::sleep_until(end.unwrap_or(start)), if end.is_some() => return Ok(false),
                _ = tokio::time::sleep_until(resume.unwrap_or(start)), if resume.is_some() => {
                    resume = None;
                    printer.line(format_args!("action resume"));
                    host.resume();
                }
                _ = tokio::time::sleep_until(network.unwrap_or(start)), if network.is_some() => {
                    network = None;
                    printer.line(format_args!("action network_changed"));
                    host.network_changed();
                }
                stop = stop_rx.recv() => match stop {
                    Some(Stop::Live) => {}
                    Some(Stop::Terminal) => return Ok(true),
                    Some(Stop::Closed) | None => return Ok(false),
                },
            }
        }
    })?;

    host.disconnect();
    let closed = runtime().block_on(async {
        tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(stop) = stop_rx.recv().await {
                if matches!(stop, Stop::Closed) {
                    return;
                }
            }
        })
        .await
        .is_ok()
    });
    let s = host.stats();
    let el = t0.elapsed().as_secs_f64().max(1e-3);
    let frames: Vec<String> = {
        let mut f: Vec<_> = printer
            .frames
            .lock()
            .iter()
            .map(|(p, n)| (*p, *n))
            .collect();
        f.sort();
        f.iter().map(|(p, n)| format!("{p}:{n}")).collect()
    };
    println!(
        "summary secs={el:.1} last_state={} closed={} reconnects={} kex={} rekeys={} mux_in={} mux_out={} tcp_in={} tcp_out={} \
         pdus_in={} pushes_full={} pushes_head={} frames_out={} frame_bytes_out={} skipped_frames={} fell_behind={} \
         frames=[{}] core_cpu_s={:.3} process_cpu_s={:.3} footprint_mb={:.1} core_threads={}",
        printer.last_state.lock(),
        if closed { "yes" } else { "no" },
        s.reconnects,
        s.kex_count,
        s.rekey_count,
        s.mux_bytes_in,
        s.mux_bytes_out,
        s.tcp_bytes_in,
        s.tcp_bytes_out,
        s.pdus_in,
        s.pushes_full,
        s.pushes_head,
        s.frames_out,
        s.frame_bytes_out,
        s.skipped_frames,
        s.fell_behind,
        frames.join(","),
        s.core_cpu_s,
        s.process_cpu_s,
        s.phys_footprint_bytes as f64 / 1e6,
        s.core_threads,
    );
    Ok(if terminal {
        ExitCode::from(2)
    } else {
        ExitCode::SUCCESS
    })
}

struct TestPrinter(std::sync::mpsc::Sender<TestResult>);

impl TestObserver for TestPrinter {
    fn on_result(&self, result: TestResult) {
        let _ = self.0.send(result);
    }
}

fn test(args: &[String]) -> anyhow::Result<ExitCode> {
    let a = Args::parse(args, &CONNECTION_FLAGS)?;
    let (config, key) = host_config(&a)?;
    let (tx, rx) = std::sync::mpsc::channel();
    let t0 = Instant::now();
    test_connection(config, Arc::new(SoftSigner(key)), Arc::new(TestPrinter(tx)));
    let result = rx
        .recv_timeout(Duration::from_secs(90))
        .context("no test result within 90 s")?;
    println!("t={:.3} test {result:?}", t0.elapsed().as_secs_f64());
    Ok(if matches!(result, TestResult::Ok { .. }) {
        ExitCode::SUCCESS
    } else {
        ExitCode::from(1)
    })
}

struct UploadReply(std::sync::mpsc::Sender<UploadResult>);

impl UploadObserver for UploadReply {
    fn on_upload_result(&self, result: UploadResult) {
        let _ = self.0.send(result);
    }
}

fn upload(args: &[String]) -> anyhow::Result<ExitCode> {
    let mut allowed = CONNECTION_FLAGS.to_vec();
    allowed.extend(["dir", "name", "file"]);
    let a = Args::parse(args, &allowed)?;
    let (config, key) = host_config(&a)?;
    let directory = a.required("dir")?.to_string();
    let file_name = a.required("name")?.to_string();
    let file = a.required("file")?;
    let data = std::fs::read(file).with_context(|| format!("--file {file}"))?;

    let (stop_tx, mut stop_rx) = mpsc::unbounded_channel();
    let printer = Arc::new(Printer {
        t0: Instant::now(),
        last_state: Mutex::new("-".into()),
        frames: Mutex::default(),
        stop: stop_tx,
    });
    let host = MuxHost::new(
        config,
        Arc::new(SoftSigner(key)),
        Arc::clone(&printer) as Arc<dyn HostObserver>,
    );
    host.connect();
    let live = runtime().block_on(async {
        tokio::time::timeout(Duration::from_secs(30), async {
            while let Some(stop) = stop_rx.recv().await {
                match stop {
                    Stop::Live => return true,
                    Stop::Terminal | Stop::Closed => return false,
                }
            }
            false
        })
        .await
        .unwrap_or(false)
    });
    if !live {
        printer.line(format_args!("not live: uploading anyway, expecting \"not connected\""));
    }

    let (tx, rx) = std::sync::mpsc::channel();
    printer.line(format_args!(
        "action upload bytes={} dir={directory:?} name={file_name:?}",
        data.len()
    ));
    host.upload_file(directory, file_name, data, Arc::new(UploadReply(tx)));
    let result = rx.recv_timeout(Duration::from_secs(90));

    host.disconnect();
    runtime().block_on(async {
        let _ = tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(stop) = stop_rx.recv().await {
                if matches!(stop, Stop::Closed) {
                    return;
                }
            }
        })
        .await;
    });
    let result = result.context("no upload result within 90 s")?;
    printer.line(format_args!(
        "upload ok={} path={:?} message={:?}",
        result.ok, result.path, result.message
    ));
    Ok(if result.ok {
        ExitCode::SUCCESS
    } else {
        ExitCode::from(1)
    })
}

struct ForwardPrinter {
    printer: Arc<Printer>,
    events: mpsc::UnboundedSender<LoopbackForwardEvent>,
}

impl LoopbackForwardObserver for ForwardPrinter {
    fn on_forward_event(&self, event: LoopbackForwardEvent) {
        self.printer.line(format_args!("forward-event {event:?}"));
        let _ = self.events.send(event);
    }
}

fn forward(args: &[String]) -> anyhow::Result<ExitCode> {
    let mut allowed = CONNECTION_FLAGS.to_vec();
    allowed.extend(["ports", "secs"]);
    let a = Args::parse(args, &allowed)?;
    let (config, key) = host_config(&a)?;
    let port_list = a.required("ports")?;
    let ports = port_list
        .split(',')
        .map(str::parse)
        .collect::<Result<Vec<u16>, _>>()
        .context("--ports PORT[,PORT…]")?;
    let secs = a.secs("secs")?.filter(|d| !d.is_zero());

    let (stop_tx, mut stop_rx) = mpsc::unbounded_channel();
    let printer = Arc::new(Printer {
        t0: Instant::now(),
        last_state: Mutex::new("-".into()),
        frames: Mutex::default(),
        stop: stop_tx,
    });
    let host = MuxHost::new(
        config,
        Arc::new(SoftSigner(key)),
        Arc::clone(&printer) as Arc<dyn HostObserver>,
    );
    host.connect();
    // The first stop the observer reports decides: Live, or a terminal state or Closed.
    let live = runtime().block_on(async {
        let first = tokio::time::timeout(Duration::from_secs(30), stop_rx.recv()).await;
        matches!(first, Ok(Some(Stop::Live)))
    });
    if !live {
        printer.line(format_args!("not live: forwarding anyway"));
    }

    let (events_tx, mut events) = mpsc::unbounded_channel();
    printer.line(format_args!("action forward ports={port_list}"));
    let handle = host.forward_loopback(
        ports,
        Arc::new(ForwardPrinter {
            printer: Arc::clone(&printer),
            events: events_tx,
        }),
    );
    let listened = runtime().block_on(async {
        let mut sigterm = signal(SignalKind::terminate()).context("SIGTERM handler")?;
        let end = secs.map(|d| tokio::time::Instant::now() + d);
        let mut listened = false;
        loop {
            tokio::select! {
                _ = tokio::signal::ctrl_c() => break,
                _ = sigterm.recv() => break,
                _ = tokio::time::sleep_until(end.unwrap_or_else(tokio::time::Instant::now)), if end.is_some() => break,
                event = events.recv() => match event {
                    Some(LoopbackForwardEvent::Listening { .. }) => listened = true,
                    Some(LoopbackForwardEvent::Served) => {}
                    Some(LoopbackForwardEvent::Failed { .. } | LoopbackForwardEvent::Ended { .. }) | None => {
                        return anyhow::Ok(listened)
                    }
                },
            }
        }
        handle.stop();
        while let Some(event) = events.recv().await {
            if matches!(event, LoopbackForwardEvent::Ended { .. }) {
                break;
            }
        }
        Ok(listened)
    })?;

    host.disconnect();
    runtime().block_on(async {
        let _ = tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(stop) = stop_rx.recv().await {
                if matches!(stop, Stop::Closed) {
                    return;
                }
            }
        })
        .await;
    });
    Ok(if listened {
        ExitCode::SUCCESS
    } else {
        ExitCode::from(1)
    })
}

struct PlacesReply(std::sync::mpsc::Sender<PlacesResult>);

impl PlacesObserver for PlacesReply {
    fn on_places_result(&self, result: PlacesResult) {
        let _ = self.0.send(result);
    }
}

fn places(args: &[String]) -> anyhow::Result<ExitCode> {
    let mut allowed = CONNECTION_FLAGS.to_vec();
    allowed.push("program");
    let a = Args::parse(args, &allowed)?;
    let (config, key) = host_config(&a)?;
    let program = a.required("program")?.to_string();

    let (stop_tx, mut stop_rx) = mpsc::unbounded_channel();
    let printer = Arc::new(Printer {
        t0: Instant::now(),
        last_state: Mutex::new("-".into()),
        frames: Mutex::default(),
        stop: stop_tx,
    });
    let host = MuxHost::new(
        config,
        Arc::new(SoftSigner(key)),
        Arc::clone(&printer) as Arc<dyn HostObserver>,
    );
    host.connect();
    // The first stop decides: `Live`, or a terminal or closed host.
    let live = runtime().block_on(async {
        tokio::time::timeout(Duration::from_secs(30), stop_rx.recv())
            .await
            .is_ok_and(|stop| matches!(stop, Some(Stop::Live)))
    });
    if !live {
        printer.line(format_args!("not live: listing anyway, expecting \"not connected\""));
    }

    let (tx, rx) = std::sync::mpsc::channel();
    printer.line(format_args!("action places program={program:?}"));
    host.list_places(program, Arc::new(PlacesReply(tx)));
    let result = rx.recv_timeout(Duration::from_secs(30));

    host.disconnect();
    runtime().block_on(async {
        let _ = tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(stop) = stop_rx.recv().await {
                if matches!(stop, Stop::Closed) {
                    return;
                }
            }
        })
        .await;
    });
    let result = result.context("no places result within 30 s")?;
    printer.line(format_args!(
        "places ok={} bytes={} message={:?}",
        result.ok,
        result.output.len(),
        result.message
    ));
    print!("{}", result.output);
    Ok(if result.ok {
        ExitCode::SUCCESS
    } else {
        ExitCode::from(1)
    })
}
