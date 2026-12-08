//! The harness script once the run has ended (`iwez-mux-host` USAGE: "When the run ends first,
//! no further step starts and `# steps left N` counts the scripted steps that never finished").
//! A fake mux (`--serve-fake-codec` with this build's codec version) never answers an action, so
//! the `--secs` deadline ends the run while the first scripted action is awaited. Needs no
//! throwaway mux: the fake runs on a socket in this test's own 0700 /tmp/iwez-* directory.

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

const HARNESS: &str = env!("CARGO_BIN_EXE_iwez-mux-host");

/// A 0700 /tmp/iwez-* directory, removed when dropped.
struct Throwaway(PathBuf);

impl Throwaway {
    fn new(name: &str) -> Throwaway {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = PathBuf::from(format!("/tmp/iwez-{name}-{}-{nanos}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        Throwaway(dir)
    }
}

impl Drop for Throwaway {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// `iwez-mux-host --serve-fake-codec`, stopped with SIGTERM (it then removes its socket) when
/// dropped.
struct FakeMux(Child);

impl FakeMux {
    fn start(socket: &Path) -> FakeMux {
        let child = Command::new(HARNESS)
            .arg("--serve-fake-codec")
            .arg(iwez_mux::CODEC_VERSION.to_string())
            .arg("--socket")
            .arg(socket)
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        let fake = FakeMux(child);
        let deadline = Instant::now() + Duration::from_secs(10);
        while !socket.exists() {
            assert!(Instant::now() < deadline, "the fake mux did not bind within 10 s");
            std::thread::sleep(Duration::from_millis(20));
        }
        fake
    }
}

impl Drop for FakeMux {
    fn drop(&mut self) {
        // SAFETY: signalling our own child, which has not been reaped yet.
        unsafe { libc::kill(self.0.id() as libc::pid_t, libc::SIGTERM) };
        let _ = self.0.wait();
    }
}

#[test]
fn no_step_starts_after_the_run_ends() {
    let dir = Throwaway::new("script-end");
    let socket = dir.0.join("fake.sock");
    let _fake = FakeMux::start(&socket);
    let out = Command::new(HARNESS)
        .arg("--socket")
        .arg(&socket)
        .args(["--secs", "2"])
        .args(["--action", "kill-pane:1"])
        .args(["--once", "1:paste:a", "--once", "1:paste:b"])
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        stdout.contains("# step 1 action id=1 --action kill-pane:1"),
        "the script never started:\n{stdout}"
    );
    // The awaited action fails when the run closes its session; nothing queued behind it runs.
    assert!(
        stdout.contains("action id=1 ok=false"),
        "no result for the awaited action:\n{stdout}"
    );
    assert!(
        !stdout.contains("input step="),
        "a step started after the run ended:\n{stdout}"
    );
    // The two `--once` steps; the flush probe the parser appends is not a step.
    assert!(
        stdout.lines().any(|line| line == "# steps left 2"),
        "want `# steps left 2`:\n{stdout}"
    );
    assert_eq!(out.status.code(), Some(4), "{stdout}");
}
