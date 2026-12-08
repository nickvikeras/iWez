//! One-shot commands on an exec channel of the host's live SSH connection (§6.2: never a second
//! connection): image paste's upload ([`crate::upload`], §10.5) and the places program
//! ([`crate::places`], §7.12). Each opens its own channel, runs one command, collects its stdout,
//! stderr and exit status, and closes. Nothing here is a mux transport: the mux channels run only
//! the validated [`crate::ssh::exec_proxy_command`], and nothing here sends a PDU (§4.3).

use crate::ssh::Handler;
use russh::client;
use russh::{ChannelMsg, ChannelReadHalf, ChannelWriteHalf};
use std::sync::Arc;
use std::time::Duration;

/// How much of a command's stderr is kept.
pub(crate) const MAX_STDERR_BYTES: usize = 4096;
/// How much of a command's stderr a failure message quotes.
pub(crate) const MAX_STDERR_MESSAGE_BYTES: usize = 300;
/// Bound on sending the channel close after a failure or a timeout.
const CLOSE_TIMEOUT: Duration = Duration::from_secs(1);

/// `s` as one quoted word that reads back as `s` in POSIX sh and in the login shells sshd may
/// run a command's wrapper with (fish, csh, tcsh): single quotes, with every `'` written as
/// `'\''`, every `\` as `'\\'` (fish reads `\\` and `\'` as escapes even inside single quotes)
/// and every `!` as `'\!'` (csh and tcsh expand history on `!` even inside single quotes).
pub(crate) fn quote(s: &str) -> String {
    let mut word = String::with_capacity(s.len() + 2);
    word.push('\'');
    for c in s.chars() {
        match c {
            '\'' => word.push_str(r"'\''"),
            '\\' => word.push_str(r"'\\'"),
            '!' => word.push_str(r"'\!'"),
            c => word.push(c),
        }
    }
    word.push('\'');
    word
}

/// A path that is absolute or `~`-relative (already validated) as one sh word: `~` →
/// `"$HOME"`, `~/rest` → `"$HOME"'/rest'`, any other (absolute) path single-quoted.
pub(crate) fn home_path_word(path: &str) -> String {
    if path == "~" {
        return "\"$HOME\"".into();
    }
    match path.strip_prefix('~') {
        Some(rest) => format!("\"$HOME\"{}", quote(rest)),
        None => quote(path),
    }
}

/// The first `limit` bytes of a stream; `overflow` is set if more arrived.
pub(crate) struct Capture {
    pub(crate) bytes: Vec<u8>,
    pub(crate) overflow: bool,
    limit: usize,
}

impl Capture {
    pub(crate) fn new(limit: usize) -> Self {
        Self {
            bytes: Vec::new(),
            overflow: false,
            limit,
        }
    }

    pub(crate) fn push(&mut self, data: &[u8]) {
        let room = self.limit - self.bytes.len();
        self.overflow |= data.len() > room;
        self.bytes.extend_from_slice(&data[..data.len().min(room)]);
    }
}

/// What the remote command left behind.
pub(crate) struct Outcome {
    pub(crate) stdout: Capture,
    pub(crate) stderr: Capture,
    pub(crate) exit_status: Option<u32>,
    pub(crate) exit_signal: Option<String>,
    /// Some once sending stdin and EOF finished (or failed).
    pub(crate) sent: Option<Result<(), russh::Error>>,
}

impl Outcome {
    /// Nothing yet; stdout keeps at most `stdout_limit` bytes, stderr [`MAX_STDERR_BYTES`].
    pub(crate) fn new(stdout_limit: usize) -> Self {
        Self {
            stdout: Capture::new(stdout_limit),
            stderr: Capture::new(MAX_STDERR_BYTES),
            exit_status: None,
            exit_signal: None,
            sent: None,
        }
    }

    /// Ok for exit status 0; otherwise why not, with the start of stderr (`what` names the
    /// command: "the upload command").
    pub(crate) fn exited_zero(&self, what: &str) -> Result<(), String> {
        let stderr = stderr_suffix(&self.stderr);
        if let Some(signal) = &self.exit_signal {
            return Err(format!("{what} was killed by signal {signal}{stderr}"));
        }
        match self.exit_status {
            None => Err(format!("{what} ended without an exit status{stderr}")),
            Some(0) => Ok(()),
            Some(status) => Err(format!("exit status {status}{stderr}")),
        }
    }
}

/// At most `max` bytes of `s`, cut at a char boundary.
pub(crate) fn truncate(s: &str, max: usize) -> &str {
    let mut end = s.len().min(max);
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

/// `: <stderr>` (trimmed, at most 300 bytes), or nothing when stderr is empty.
fn stderr_suffix(stderr: &Capture) -> String {
    let text = String::from_utf8_lossy(&stderr.bytes);
    let text = truncate(text.trim(), MAX_STDERR_MESSAGE_BYTES).trim_end();
    if text.is_empty() {
        String::new()
    } else {
        format!(": {text}")
    }
}

/// Runs the exec request on an open channel: waits for the host to accept it, streams `data`
/// as stdin (russh keeps within the channel window) followed by EOF while collecting stdout,
/// stderr and the exit status, until the host closes the channel.
async fn exchange(
    rx: &mut ChannelReadHalf,
    tx: &ChannelWriteHalf<client::Msg>,
    command: String,
    data: Vec<u8>,
    stdout_limit: usize,
) -> Result<Outcome, String> {
    tx.exec(true, command)
        .await
        .map_err(|e| format!("exec request: {e}"))?;
    let mut outcome = Outcome::new(stdout_limit);
    let mut started = false;
    let send = async {
        tx.data_bytes(data).await?;
        tx.eof().await
    };
    tokio::pin!(send);
    loop {
        tokio::select! {
            // Sending first: once the command has read EOF, `sent` is set before its close.
            biased;
            sent = &mut send, if started && outcome.sent.is_none() => outcome.sent = Some(sent),
            msg = rx.wait() => match msg {
                Some(ChannelMsg::Success) => started = true,
                Some(ChannelMsg::Failure) if !started => {
                    return Err("the host refused the exec request".into())
                }
                Some(ChannelMsg::Data { data }) => outcome.stdout.push(&data),
                Some(ChannelMsg::ExtendedData { data, ext: 1 }) => outcome.stderr.push(&data),
                Some(ChannelMsg::ExitStatus { exit_status }) => {
                    outcome.exit_status = Some(exit_status)
                }
                Some(ChannelMsg::ExitSignal { signal_name, .. }) => {
                    outcome.exit_signal = Some(format!("{signal_name:?}"))
                }
                Some(ChannelMsg::Close) | None => return Ok(outcome),
                Some(_) => {}
            },
        }
    }
}

/// Runs `command` over a new exec channel on `handle`'s connection with `data` as its stdin,
/// keeping at most `stdout_limit` bytes of its stdout. Everything (opening the channel, sending
/// stdin, the command's exit) is bounded by `timeout`; on timeout or failure the channel is
/// closed. `channel` names the channel in errors ("opening the upload channel: …").
pub(crate) async fn run(
    handle: Arc<client::Handle<Handler>>,
    channel: &str,
    command: String,
    data: Vec<u8>,
    stdout_limit: usize,
    timeout: Duration,
) -> Result<Outcome, String> {
    let deadline = tokio::time::Instant::now() + timeout;
    let timed_out = || format!("timed out after {} s", timeout.as_secs());
    let opened = tokio::time::timeout_at(deadline, handle.channel_open_session())
        .await
        .map_err(|_| timed_out())?
        .map_err(|e| format!("opening the {channel} channel: {e}"))?;
    // Only the supervisor keeps the handle, so it can close the connection in full.
    drop(handle);
    let (mut rx, tx) = opened.split();
    match tokio::time::timeout_at(deadline, exchange(&mut rx, &tx, command, data, stdout_limit))
        .await
    {
        Ok(Ok(outcome)) => Ok(outcome),
        Ok(Err(reason)) => {
            let _ = tokio::time::timeout(CLOSE_TIMEOUT, tx.close()).await;
            Err(reason)
        }
        Err(_) => {
            let _ = tokio::time::timeout(CLOSE_TIMEOUT, tx.close()).await;
            Err(timed_out())
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use std::io::Write;
    use std::os::unix::fs::PermissionsExt;
    use std::path::{Path, PathBuf};
    use std::process::{Command, Stdio};

    /// A fresh 0700 scratch directory under the system temp dir, symlinks resolved (macOS's temp
    /// dir is under /var → /private/var), so it compares equal to what `pwd -P` prints.
    pub(crate) fn scratch(label: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "iwez-{label}-test-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir(&dir).unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        dir.canonicalize().unwrap()
    }

    /// The login shells sshd may run a command with (`<shell> -c`) that exist here: /bin/sh,
    /// /bin/zsh and /bin/bash, plus fish, csh and tcsh when found on `PATH`. Prints which run
    /// and which are absent (visible with `--nocapture`).
    pub(crate) fn shells() -> Vec<PathBuf> {
        let on_path = |name: &str| {
            std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
                .map(|dir| dir.join(name))
                .find(|path| path.is_file())
        };
        let candidates = [
            ("sh", Some(PathBuf::from("/bin/sh"))),
            ("zsh", Some(PathBuf::from("/bin/zsh"))),
            ("bash", Some(PathBuf::from("/bin/bash"))),
            ("fish", on_path("fish")),
            ("csh", on_path("csh")),
            ("tcsh", on_path("tcsh")),
        ];
        let (mut found, mut absent) = (Vec::new(), Vec::new());
        for (name, path) in candidates {
            match path.filter(|path| path.is_file()) {
                Some(path) => found.push(path),
                None => absent.push(name),
            }
        }
        eprintln!("login shells: ran {found:?}, absent {absent:?}");
        found
    }

    /// Runs the command the way sshd does (`<shell> -c`), with `home` as `$HOME`.
    pub(crate) fn run_sh(
        shell: &Path,
        command: &str,
        home: &Path,
        stdin: &[u8],
    ) -> std::process::Output {
        let mut child = Command::new(shell)
            .arg("-c")
            .arg(command)
            .env("HOME", home)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(stdin).unwrap();
        child.wait_with_output().unwrap()
    }
}
