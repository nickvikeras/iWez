use std::path::PathBuf;
use std::process::Command;

/// A fresh directory under the system temp dir, removed (with only what it holds) on drop.
struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Scratch {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir =
            std::env::temp_dir().join(format!("iwez-golden-test-{}-{nanos}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        Scratch(dir)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
fn golden_tool_removes_only_its_own_stale_vectors() {
    let dir = Scratch::new();
    let foreign = ["notes.txt", "README.md", "vector.bin", "1-short.bin", "Cargo.toml"];
    for name in foreign.iter().chain(&["98-stale-vector.bin"]) {
        std::fs::write(dir.0.join(name), b"x").unwrap();
    }
    let status = Command::new(env!("CARGO_BIN_EXE_iwez-golden"))
        .arg(&dir.0)
        .status()
        .unwrap();
    assert!(status.success());
    for name in foreign {
        assert!(dir.0.join(name).exists(), "{name} was removed");
    }
    assert!(
        !dir.0.join("98-stale-vector.bin").exists(),
        "a stale vector survived"
    );
    for (name, bytes) in iwez_proto::golden::files() {
        assert_eq!(std::fs::read(dir.0.join(&name)).unwrap(), bytes, "{name}");
    }
}
