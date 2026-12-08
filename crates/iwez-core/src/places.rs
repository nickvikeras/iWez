//! The host's places program (DESIGN §7.12): one exec channel on the host's existing SSH
//! connection ([`crate::exec`], §6.2) runs the program the host record names, with no arguments
//! and empty stdin, and returns its stdout. The app parses that output (the §7.12 format); the
//! core only runs the program.
//!
//! Why this exec is safe beside the §3.2 exec fallback's validator:
//! - It is never a mux transport, and it sends nothing to the mux: no PDU, so the §4.3 allowlist
//!   and the PDU trace do not see it.
//! - Its shape is fixed. The only caller-controlled part is the program's path, checked by
//!   [`validate`] and passed as one single-quoted sh word (a leading `~/` becomes `"$HOME"`), so
//!   it can add no argument, command, redirection or expansion.
//! - The host's login shell only runs `exec /bin/sh -c <script>`, with the script as one quoted
//!   word, as the upload does (fish, csh and tcsh cannot parse POSIX sh).

use crate::exec::{self, home_path_word, quote, Outcome};
use crate::ssh::Handler;
use russh::client;
use std::sync::Arc;
use std::time::Duration;

/// The program must exit within this; past it the channel is closed and the run fails.
pub(crate) const PLACES_TIMEOUT: Duration = Duration::from_secs(10);
/// The most stdout the program may print: 1 MiB.
pub(crate) const MAX_PLACES_OUTPUT_BYTES: usize = 1024 * 1024;
/// The longest program path accepted (PATH_MAX on Linux and macOS).
const MAX_PROGRAM_BYTES: usize = 4096;

/// Checks the program's path before any channel opens: non-empty, at most 4096 bytes, absolute
/// (`/…`) or under the remote home (`~/…`), with no NUL, CR or LF.
pub(crate) fn validate(program: &str) -> Result<(), String> {
    if program.is_empty() {
        return Err("the places program is empty".into());
    }
    if program.contains(['\0', '\n', '\r']) {
        return Err(format!(
            "the places program contains a NUL or a line break: {program:?}"
        ));
    }
    if !(program.starts_with('/') || program.starts_with("~/")) {
        return Err(format!(
            "the places program must be absolute or start with ~/: {program:?}"
        ));
    }
    if program.len() > MAX_PROGRAM_BYTES {
        return Err(format!(
            "the places program is longer than {MAX_PROGRAM_BYTES} bytes"
        ));
    }
    Ok(())
}

/// The command for a [`validate`]d `program`: the login shell runs only
/// `exec /bin/sh -c <quoted script>`, and /bin/sh runs `exec PROGRAM` with no arguments.
pub(crate) fn places_command(program: &str) -> String {
    let script = format!("exec {}", home_path_word(program));
    format!("exec /bin/sh -c {}", quote(&script))
}

/// The program's stdout, or why the run failed: ok only for exit status 0 with at most
/// [`MAX_PLACES_OUTPUT_BYTES`] of UTF-8 on stdout. Whether the program read its (empty) stdin
/// does not matter.
fn conclude(outcome: Outcome) -> Result<String, String> {
    outcome.exited_zero("the places program")?;
    if outcome.stdout.overflow {
        return Err(format!(
            "the places program printed more than {} KiB",
            MAX_PLACES_OUTPUT_BYTES / 1024
        ));
    }
    String::from_utf8(outcome.stdout.bytes)
        .map_err(|_| "the places program's output is not UTF-8".to_string())
}

/// Runs the [`validate`]d `program` over a new exec channel on `handle`'s connection and returns
/// its stdout, or why it failed. Bounded by [`PLACES_TIMEOUT`]; on timeout the channel is closed.
pub(crate) async fn list(
    handle: Arc<client::Handle<Handler>>,
    program: &str,
) -> Result<String, String> {
    let outcome = exec::run(
        handle,
        "places",
        places_command(program),
        Vec::new(),
        MAX_PLACES_OUTPUT_BYTES,
        PLACES_TIMEOUT,
    )
    .await?;
    conclude(outcome)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::exec::tests::{run_sh, scratch, shells};
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn refuses_paths_that_are_not_absolute_or_under_home() {
        for program in [
            "",
            "places",
            "./places",
            "~",
            "~user/bin/places",
            "$HOME/bin/places",
            "/bin/a\nb",
            "/bin/a\0b",
            "/bin/a\rb",
        ] {
            assert!(validate(program).is_err(), "accepted: {program:?}");
        }
        assert!(validate(&format!("/{}", "a".repeat(4096))).is_err());
        for program in [
            "/usr/local/bin/places",
            "~/bin/places",
            "/opt/it's here/places",
        ] {
            assert!(validate(program).is_ok(), "refused: {program:?}");
        }
    }

    /// The program runs with no arguments and empty stdin under every login shell, whatever its
    /// path holds, and its stdout comes back byte for byte.
    #[test]
    fn the_command_runs_the_program_alone_under_every_login_shell() {
        let root = scratch("places");
        let dir = root.join("bin/it's $x `y` a\\b !d");
        std::fs::create_dir_all(&dir).unwrap();
        let program = dir.join("places");
        std::fs::write(
            &program,
            "#!/bin/sh\nprintf '{\"version\":1,\"args\":%s,\"stdin\":%s}\\n' \"$#\" \"$(wc -c | tr -d ' ')\"\n",
        )
        .unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
        let home_relative = format!(
            "~/{}",
            program.strip_prefix(&root).unwrap().to_str().unwrap()
        );
        for shell in shells() {
            for path in [program.to_str().unwrap().to_string(), home_relative.clone()] {
                validate(&path).unwrap();
                let out = run_sh(&shell, &places_command(&path), &root, b"");
                assert!(out.status.success(), "{shell:?} {path:?}: {out:?}");
                assert_eq!(
                    String::from_utf8(out.stdout).unwrap(),
                    "{\"version\":1,\"args\":0,\"stdin\":0}\n",
                    "{shell:?} {path:?}"
                );
            }
        }
        std::fs::remove_dir_all(&root).unwrap();
    }

    fn done(stdout: &[u8], exit_status: Option<u32>, stderr: &[u8]) -> Outcome {
        let mut outcome = Outcome::new(MAX_PLACES_OUTPUT_BYTES);
        outcome.exit_status = exit_status;
        outcome.stdout.push(stdout);
        outcome.stderr.push(stderr);
        outcome
    }

    #[test]
    fn only_exit_zero_with_utf8_output_within_the_limit_is_ok() {
        assert_eq!(conclude(done(b"{}\n", Some(0), b"")).unwrap(), "{}\n");
        // The program did not have to read its stdin.
        assert_eq!(conclude(done(b"", Some(0), b"")).unwrap(), "");
        let err = conclude(done(b"{}", Some(127), b"sh: 1: exec: /x: not found\n")).unwrap_err();
        assert_eq!(err, "exit status 127: sh: 1: exec: /x: not found");
        let err = conclude(done(b"", None, b"")).unwrap_err();
        assert!(err.contains("without an exit status"), "{err}");
        let mut killed = done(b"", None, b"");
        killed.exit_signal = Some("KILL".into());
        assert!(conclude(killed).unwrap_err().contains("killed by signal"));
        let err = conclude(done(&[0xff, 0xfe], Some(0), b"")).unwrap_err();
        assert!(err.contains("not UTF-8"), "{err}");
        let mut big = Outcome::new(MAX_PLACES_OUTPUT_BYTES);
        big.exit_status = Some(0);
        big.stdout.push(&vec![b' '; MAX_PLACES_OUTPUT_BYTES + 1]);
        assert!(conclude(big).unwrap_err().contains("more than 1024 KiB"));
    }
}
