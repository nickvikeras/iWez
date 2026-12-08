//! `test_connection` (host setup's "test connection", §10.3): connect, check the host key,
//! authenticate, open the mux channel, handshake and one `ListPanes`, then close gracefully.
//! Only §4.3 read PDUs are sent.

use crate::ssh::{self, SshCounters, SshEventFn};
use crate::trace::PduTraceFile;
use crate::{HostConfig, SshSigner, TestObserver, TestResult, RUNTIME};
use iwez_mux::{ClientConfig, Event, MuxClient, PduTrace, SessionEnd};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Bound on handshake + first model once the channel is open.
const SESSION_TIMEOUT: Duration = Duration::from_secs(15);
/// How long the session may take to return after `close()`.
const SESSION_CLOSE_TIMEOUT: Duration = Duration::from_secs(1);

/// Tests a host record; the result arrives on `observer` (from the core's runtime, never on the
/// caller's thread). Uses its own connection and mux session, separate from any [`crate::MuxHost`].
#[uniffi::export]
pub fn test_connection(
    config: HostConfig,
    signer: Arc<dyn SshSigner>,
    observer: Arc<dyn TestObserver>,
) {
    RUNTIME.spawn(async move {
        let result = run_test(&config, &signer).await;
        observer.on_result(result);
    });
}

fn failed(stage: &str, reason: impl Into<String>) -> TestResult {
    TestResult::Failed {
        stage: stage.to_string(),
        reason: reason.into(),
    }
}

async fn run_test(cfg: &HostConfig, signer: &Arc<dyn SshSigner>) -> TestResult {
    let trace = match cfg
        .pdu_trace_path
        .as_deref()
        .map(PduTraceFile::open)
        .transpose()
    {
        Ok(t) => t.map(Arc::new),
        Err(e) => return failed("config", format!("PDU trace: {e}")),
    };
    let counters = Arc::new(SshCounters::default());
    let events: SshEventFn = Arc::new(|_| {});
    let started = Instant::now();
    let (result, _tailscale_down) = ssh::establish(cfg, signer, &counters, &events, &|_| {}).await;
    let est = match result {
        Ok(est) => est,
        Err(ssh::ConnectError::HostKeyUnknown {
            host,
            port,
            offered,
        }) => {
            return TestResult::HostKeyUnknown {
                host,
                port,
                offered,
            }
        }
        Err(ssh::ConnectError::HostKeyMismatch {
            host,
            port,
            expected,
            offered,
        }) => {
            return TestResult::HostKeyMismatch {
                host,
                port,
                expected,
                offered,
            }
        }
        Err(e) => return failed(e.stage(), e.to_string()),
    };

    if let Some(trace) = &trace {
        trace.write_session_header(&est.via, cfg.port, est.transport, &cfg.socket_path);
    }
    let pdu_trace = trace.map(|t| Arc::new(move |line: &str| t.write_line(line)) as PduTrace);
    let client = MuxClient::new(ClientConfig {
        pdu_trace,
        ..Default::default()
    });
    let (reader, writer) = tokio::io::split(est.stream);
    let session = client.run_session(reader, writer);
    tokio::pin!(session);

    let mut handshake: Option<(u32, String)> = None;
    let mut session_ended = false;
    let deadline = tokio::time::sleep(SESSION_TIMEOUT);
    tokio::pin!(deadline);
    let outcome = loop {
        tokio::select! {
            ev = client.next_event() => match ev {
                Event::Handshake { codec, version } => handshake = Some((codec, version)),
                Event::Model { workspaces, .. } => {
                    let Some((codec, wezterm_version)) = handshake.clone() else {
                        break failed("handshake", "model before the codec handshake");
                    };
                    let panes = workspaces.iter().flat_map(|w| &w.tabs).map(|t| t.panes.len() as u32).sum();
                    break TestResult::Ok {
                        wezterm_version,
                        codec,
                        via: est.via.clone(),
                        transport: est.transport.to_string(),
                        host_key: est.host_key.clone(),
                        connect_ms: started.elapsed().as_secs_f64() * 1e3,
                        panes,
                    };
                }
                _ => {}
            },
            end = &mut session => break {
                session_ended = true;
                match end {
                SessionEnd::CodecMismatch { server_version } => TestResult::CodecMismatch {
                    server_version,
                    client_version: iwez_mux::CODEC_VERSION as u32,
                },
                SessionEnd::Closed => failed("handshake", "session closed"),
                SessionEnd::Eof(r) => failed(if handshake.is_some() { "list_panes" } else { "handshake" }, r),
                SessionEnd::FellBehind(r) | SessionEnd::Protocol(r) => failed("session", r),
                }
            },
            _ = &mut deadline => break failed(
                if handshake.is_some() { "list_panes" } else { "handshake" },
                format!("no {} within {} s", if handshake.is_some() { "ListPanes reply" } else { "codec handshake" }, SESSION_TIMEOUT.as_secs()),
            ),
        }
    };
    if !session_ended {
        client.close();
        let _ = tokio::time::timeout(SESSION_CLOSE_TIMEOUT, &mut session).await;
    }
    ssh::close(est.handle, &events, &est.via).await;
    outcome
}
