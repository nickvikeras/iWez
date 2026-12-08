//! Image paste upload (DESIGN §10.5 "upload to a directory you set per host, then type the path
//! into the pane"): one exec channel on the host's existing SSH connection ([`crate::exec`], §6.2:
//! never a second connection) runs [`upload_command`], with the file's bytes as that command's
//! stdin.
//!
//! Why this exec is safe beside the §3.2 exec fallback's validator:
//! - It is never a mux transport. The mux channels (the main one and the §4.3 side channel) run
//!   only the validated [`crate::ssh::exec_proxy_command`]; this module never calls it, and the
//!   mux paths never run [`upload_command`].
//! - Its shape is fixed. The only caller-controlled parts are `directory` and `file_name`, each
//!   checked by [`validate`] and then passed as single-quoted sh words ([`quote`]; a leading `~`
//!   becomes `"$HOME"`). Neither can add a command, a redirection or an expansion; `--` ends the
//!   options before each path operand, and the file name starts with `[A-Za-z0-9]`.
//! - The host's login shell only runs `exec /bin/sh -c <script>`, with the script as one quoted
//!   word: sshd runs an exec request as `<login shell> -c <command>`, and the script is POSIX
//!   sh, which fish, csh and tcsh cannot parse. Nushell cannot parse the `'\''` form of
//!   [`quote`], so on a nushell login the upload fails with the shell's error message.
//! - It sends nothing to the mux: no PDU, so the §4.3 allowlist and the PDU trace do not see it.
//! - `umask 077` makes the directory it creates 0700 and the file 0600; the bytes go to
//!   `<name>.part`, renamed into place only after stdin ended with exactly the bytes sent and
//!   removed when the command fails, so the path the command prints never names a partial file
//!   and a failed upload leaves none behind.

use crate::exec::{self, home_path_word, quote, truncate, Outcome, MAX_STDERR_MESSAGE_BYTES};
use crate::ssh::Handler;
use russh::client;
use std::sync::Arc;
use std::time::Duration;

/// The largest upload [`crate::MuxHost::upload_file`] accepts: 25 MiB.
pub(crate) const MAX_UPLOAD_BYTES: usize = 25 * 1024 * 1024;
/// Opening the channel, sending the bytes and the command's exit must all happen within this;
/// past it the channel is closed and the upload fails.
pub(crate) const UPLOAD_TIMEOUT: Duration = Duration::from_secs(60);
/// The longest `directory` accepted (PATH_MAX on Linux and macOS).
const MAX_DIRECTORY_BYTES: usize = 4096;
/// The longest file name accepted.
const MAX_FILE_NAME_BYTES: usize = 128;
/// How much of the command's stdout is kept.
const MAX_STDOUT_BYTES: usize = 4096;

/// Checks an upload before any channel opens:
/// - `directory`: non-empty, at most 4096 bytes, absolute (`/…`) or relative to the remote home
///   (`~` or `~/…`), with no NUL, CR or LF;
/// - `file_name`: `[A-Za-z0-9][A-Za-z0-9._-]{0,127}` (no slash, no leading dot);
/// - `data_len`: 1 to [`MAX_UPLOAD_BYTES`].
pub(crate) fn validate(directory: &str, file_name: &str, data_len: usize) -> Result<(), String> {
    if directory.is_empty() {
        return Err("the upload directory is empty".into());
    }
    if directory.contains(['\0', '\n', '\r']) {
        return Err(format!(
            "the upload directory contains a NUL or a line break: {directory:?}"
        ));
    }
    if !(directory.starts_with('/') || directory == "~" || directory.starts_with("~/")) {
        return Err(format!(
            "the upload directory must be absolute or start with ~/: {directory:?}"
        ));
    }
    if directory.len() > MAX_DIRECTORY_BYTES {
        return Err(format!(
            "the upload directory is longer than {MAX_DIRECTORY_BYTES} bytes"
        ));
    }
    let mut chars = file_name.chars();
    let name_ok = file_name.len() <= MAX_FILE_NAME_BYTES
        && chars.next().is_some_and(|c| c.is_ascii_alphanumeric())
        && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'));
    if !name_ok {
        return Err(format!(
            "invalid file name {file_name:?} (want [A-Za-z0-9][A-Za-z0-9._-]{{0,127}})"
        ));
    }
    if data_len == 0 {
        return Err("nothing to upload (0 bytes)".into());
    }
    if data_len > MAX_UPLOAD_BYTES {
        return Err(format!(
            "{data_len} bytes is over the {} MiB upload limit",
            MAX_UPLOAD_BYTES / (1024 * 1024)
        ));
    }
    Ok(())
}

/// The upload command for a [`validate`]d `directory` and `file_name`, `data_len` bytes: the
/// login shell runs only `exec /bin/sh -c <quoted script>`, and /bin/sh runs the script:
///
/// `umask 077 && mkdir -p -- DIR && cd -- DIR && trap "rm -f -- 'NAME.part'" EXIT
/// && cat > 'NAME.part' && n=$(wc -c < 'NAME.part') && if [ $n -ne LEN ]; then
/// echo "short upload: $n of LEN bytes" >&2; exit 1; fi && mv -f -- 'NAME.part' 'NAME'
/// && trap - EXIT && printf '%s/%s\n' "$(pwd -P)" 'NAME'`
///
/// The EXIT trap removes `NAME.part` whenever the script ends before the rename: `cat` failing
/// (a full disk, a quota, a file size limit), `mv` failing, or the short count below. The file
/// name is `[A-Za-z0-9._-]` only, so the double-quoted trap action holds it as one word.
/// The byte count guards against a stream cut short: when the channel closes early, `cat` sees
/// EOF and succeeds, so only the count keeps the partial file from being renamed into place.
/// `$n` is unquoted on purpose: word splitting drops the padding macOS `wc` prints.
/// On success its stdout is exactly one line: the file's absolute path, symlinks resolved.
pub(crate) fn upload_command(directory: &str, file_name: &str, data_len: usize) -> String {
    let dir = home_path_word(directory);
    let part = quote(&format!("{file_name}.part"));
    let name = quote(file_name);
    let script = format!(
        "umask 077 && mkdir -p -- {dir} && cd -- {dir} && trap \"rm -f -- {part}\" EXIT \
         && cat > {part} && n=$(wc -c < {part}) \
         && if [ $n -ne {data_len} ]; then \
         echo \"short upload: $n of {data_len} bytes\" >&2; exit 1; fi \
         && mv -f -- {part} {name} && trap - EXIT && printf '%s/%s\\n' \"$(pwd -P)\" {name}"
    );
    format!("exec /bin/sh -c {}", quote(&script))
}

/// The uploaded file's absolute path, or why the upload failed: ok only for exit status 0 with
/// all of stdin sent and stdout exactly `<absolute path ending in /file_name>\n`.
fn conclude(outcome: Outcome, file_name: &str, data_len: usize) -> Result<String, String> {
    outcome.exited_zero("the upload command")?;
    match outcome.sent {
        Some(Ok(())) => {}
        Some(Err(e)) => return Err(format!("sending the {data_len} bytes: {e}")),
        None => {
            return Err(format!(
                "the upload command exited before all {data_len} bytes were sent"
            ))
        }
    }
    let stdout = std::str::from_utf8(&outcome.stdout.bytes)
        .ok()
        .filter(|_| !outcome.stdout.overflow);
    let path = stdout
        .and_then(|s| s.strip_suffix('\n'))
        .filter(|p| {
            p.starts_with('/') && !p.contains('\n') && p.ends_with(&format!("/{file_name}"))
        });
    match path {
        Some(path) => Ok(path.to_string()),
        None => {
            let shown = String::from_utf8_lossy(&outcome.stdout.bytes);
            Err(format!(
                "exit status 0, but stdout is not one absolute path: {:?}",
                truncate(&shown, MAX_STDERR_MESSAGE_BYTES)
            ))
        }
    }
}

/// Uploads `data` as `directory/file_name` over a new exec channel on `handle`'s connection
/// (inputs already [`validate`]d). Returns the file's absolute path on the host, or why it
/// failed. Everything is bounded by [`UPLOAD_TIMEOUT`]; on timeout the channel is closed.
pub(crate) async fn upload(
    handle: Arc<client::Handle<Handler>>,
    directory: &str,
    file_name: &str,
    data: Vec<u8>,
) -> Result<String, String> {
    let data_len = data.len();
    let command = upload_command(directory, file_name, data_len);
    let outcome = exec::run(
        handle,
        "upload",
        command,
        data,
        MAX_STDOUT_BYTES,
        UPLOAD_TIMEOUT,
    )
    .await?;
    conclude(outcome, file_name, data_len)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::exec::tests::{run_sh, shells};
    use std::os::unix::fs::PermissionsExt;
    use std::path::{Path, PathBuf};

    fn scratch() -> PathBuf {
        crate::exec::tests::scratch("upload")
    }

    #[test]
    fn refuses_bad_directories_names_and_sizes() {
        let bad_dirs = [
            "",
            "uploads",
            "./uploads",
            "~user/uploads",
            "$HOME/uploads",
            "/tmp/a\nb",
            "/tmp/a\0b",
            "/tmp/a\rb",
        ];
        for dir in bad_dirs {
            assert!(validate(dir, "a.png", 1).is_err(), "directory accepted: {dir:?}");
        }
        assert!(validate(&format!("/{}", "a".repeat(4096)), "a.png", 1).is_err());
        let too_long = "a".repeat(129);
        let bad_names = [
            "",
            ".png",
            "-rf",
            "_a",
            "a/b",
            "a b",
            "a'b",
            "a$b",
            "é.png",
            too_long.as_str(),
        ];
        for name in bad_names {
            assert!(validate("/tmp", name, 1).is_err(), "name accepted: {name:?}");
        }
        assert!(validate("/tmp", "a.png", 0).is_err());
        assert!(validate("/tmp", "a.png", MAX_UPLOAD_BYTES + 1).is_err());

        for dir in ["/", "~", "~/", "~/Pictures/iWez uploads", "/tmp/it's here"] {
            assert!(validate(dir, "a.png", 1).is_ok(), "directory refused: {dir:?}");
        }
        assert!(validate("/tmp", &"a".repeat(128), MAX_UPLOAD_BYTES).is_ok());
        assert!(validate("/tmp", "Screenshot_2026-09-27.at.10.png", 1).is_ok());
    }

    #[test]
    fn the_command_writes_the_file_under_every_login_shell() {
        let root = scratch();
        let data: Vec<u8> = (0..70_000u32).map(|i| (i * 7 % 256) as u8).collect();
        let cases = [
            (
                format!("{}/it's a dir/$x `y` a\\\\b\\'c !d", root.display()),
                "shot.png",
            ),
            (format!("{}/ends in \\", root.display()), "a.png"),
            ("~/Pictures/iWez uploads".to_string(), "b.png"),
            ("~".to_string(), "c.png"),
        ];
        for shell in shells() {
            for (directory, name) in &cases {
                validate(directory, name, data.len()).unwrap();
                let command = upload_command(directory, name, data.len());
                let out = run_sh(&shell, &command, &root, &data);
                assert!(out.status.success(), "{shell:?} {directory:?}: {out:?}");
                let expected_dir = match directory.strip_prefix('~') {
                    Some(rest) => format!("{}{rest}", root.display()),
                    None => directory.clone(),
                };
                let path = format!("{expected_dir}/{name}");
                assert_eq!(
                    String::from_utf8(out.stdout).unwrap(),
                    format!("{path}\n"),
                    "{shell:?}"
                );
                assert_eq!(std::fs::read(&path).unwrap(), data, "{shell:?} {path}");
                let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
                assert_eq!(mode, 0o600, "{shell:?} {path}");
                assert!(!Path::new(&format!("{path}.part")).exists());
                std::fs::remove_file(&path).unwrap();
            }
        }
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn a_short_stream_leaves_no_file() {
        let root = scratch();
        let directory = root.join("uploads");
        for shell in shells() {
            let command = upload_command(&directory.display().to_string(), "a.png", 1000);
            let out = run_sh(&shell, &command, &root, &[7u8; 600]);
            assert_eq!(out.status.code(), Some(1), "{shell:?}: {out:?}");
            assert!(out.stdout.is_empty(), "{shell:?}: {out:?}");
            let stderr = String::from_utf8(out.stderr).unwrap();
            assert!(stderr.contains("short upload") && stderr.contains("600 of 1000"), "{stderr}");
            assert_eq!(std::fs::read_dir(&directory).unwrap().count(), 0, "{shell:?}");
        }
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn a_failed_write_leaves_no_file() {
        // A file size limit stops `cat` part-way, as a full disk or a quota would; SIGXFSZ is
        // ignored so the write fails with EFBIG instead of killing `cat`. 8 KiB is over the
        // limit (1 block of 512 or 1024 bytes) and fits in the stdin pipe's buffer.
        let root = scratch();
        let directory = root.join("uploads");
        let data = [7u8; 8192];
        let command = upload_command(&directory.display().to_string(), "a.png", data.len());
        let limited = format!("trap '' XFSZ; ulimit -f 1; {command}");
        let out = run_sh(Path::new("/bin/sh"), &limited, &root, &data);
        assert!(!out.status.success(), "{out:?}");
        assert!(out.stdout.is_empty(), "{out:?}");
        // `cat` failed, before the byte count ran.
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(!stderr.contains("short upload"), "{stderr}");
        let left: Vec<_> = std::fs::read_dir(&directory)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert!(left.is_empty(), "left behind: {left:?}");
        std::fs::remove_dir_all(&root).unwrap();
    }

    fn done(stdout: &[u8], exit_status: Option<u32>, stderr: &[u8]) -> Outcome {
        let mut outcome = Outcome::new(MAX_STDOUT_BYTES);
        outcome.exit_status = exit_status;
        outcome.sent = Some(Ok(()));
        outcome.stdout.push(stdout);
        outcome.stderr.push(stderr);
        outcome
    }

    #[test]
    fn only_exit_zero_with_one_matching_absolute_path_is_ok() {
        let ok = conclude(done(b"/home/u/up/a.png\n", Some(0), b""), "a.png", 1);
        assert_eq!(ok.unwrap(), "/home/u/up/a.png");
        for stdout in [
            &b""[..],
            b"/home/u/up/a.png",
            b"motd\n/home/u/up/a.png\n",
            b"up/a.png\n",
            b"/home/u/up/b.png\n",
        ] {
            let r = conclude(done(stdout, Some(0), b""), "a.png", 1);
            assert!(r.is_err(), "accepted stdout {stdout:?}");
        }
        let long = "x".repeat(1000);
        let err = conclude(done(b"", Some(1), long.as_bytes()), "a.png", 1).unwrap_err();
        assert_eq!(err, format!("exit status 1: {}", "x".repeat(300)));
        let err = conclude(done(b"", None, b""), "a.png", 1).unwrap_err();
        assert!(err.contains("without an exit status"), "{err}");
        let mut unsent = done(b"/u/a.png\n", Some(0), b"");
        unsent.sent = None;
        assert!(conclude(unsent, "a.png", 1).is_err());
    }
}
