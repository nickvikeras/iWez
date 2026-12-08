# iWez: rules for contributors and agents

iWez is a native iOS 27 WezTerm client. `docs/DESIGN.md` is the plan and the source of truth: read it before you start, and cite its section numbers in plans, reviews and code comments.

The app knows nothing about particular programs or scripts (worktree scripts, omp, Claude Code): no parsing of their titles and no special cases for them (DESIGN §1.1, §1.4).

## Real WezTerm muxes hold live sessions
- Never start a mux server on the socket path of a live one: it unlinks and re-binds the socket and orphans every session in it (DESIGN §2.1 F7).
- Never kill or restart a mux you did not start: every session in it dies. Close only the panes, tabs and workspaces you created.
- Never run `wezterm cli` without `--no-auto-start`: without it, a CLI call can start a new, empty mux (DESIGN §2.1 F7, §9).
- Test against throwaway muxes: a 0700 `/tmp/iwez-*` directory, `--config-file`, a temporary `HOME` and a temporary `XDG_RUNTIME_DIR` (DESIGN §9). `scripts/throwaway.sh up` does all of this. Stop them when you finish.
- Before pointing a new build at a real mux, check its outgoing PDUs with `--trace-pdus` and `scripts/pdu-trace-check.sh` (DESIGN §4.3).

## Builds, simulator and devices
- **Builds:** on a shared machine, limit parallelism (for example `CARGO_BUILD_JOBS=2 NUM_JOBS=2 MAKEFLAGS=-j2` and `xcodebuild -jobs 2`) and run one heavy build at a time (DESIGN §9.1).
- **Rust:** `rust-toolchain.toml` pins the toolchain inside this repo.
- **Simulator:** one at a time, and only under the lock (DESIGN §9.1): `lockf -k -t 3600 /tmp/ios-simulator.lock <command>`. Run a whole session (boot, install, run, capture, shut down) as that one command, on a simulator you created, addressed by UDID. Leave simulators you did not create alone.
- **Devices:** a device session runs under its own lock file (`/tmp/ios-device-ipad.lock`, `/tmp/ios-device-iphone.lock`), as `scripts/device-session.sh` and `scripts/ui-tests.sh` do.
