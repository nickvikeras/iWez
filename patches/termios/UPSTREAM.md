# Upstream provenance

- Crate: `termios` 0.3.3 from crates.io (unmodified copy of the registry source).
- License: MIT; see `LICENSE`.

## iOS patch

Only `src/os/mod.rs` changes: the `macos` module (and the `target` re-export) is
enabled for `target_os = "ios"` too, because iOS uses the Darwin termios ABI.
Without it, termwiz (which depends on termios under `cfg(unix)`) fails for every
iOS target with 28 × E0432 `unresolved import os::target`.
