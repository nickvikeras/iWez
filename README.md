# iWez

A native iOS and iPadOS client for the [WezTerm](https://wezterm.org) multiplexer. iWez connects over SSH to the `wezterm-mux-server` on each of your hosts and shows every workspace, tab and pane. You can read and type into any pane, and create, split, close and rename tabs, panes and workspaces. Nothing is installed on the hosts beyond sshd and the mux server.

The app has a Rust core (`crates/`) that speaks WezTerm's own client protocol over SSH, wrapped in an xcframework through UniFFI, and a SwiftUI app with a Metal terminal renderer (`ios/`). [`docs/DESIGN.md`](docs/DESIGN.md) is the design record: architecture, protocol, UX, host setup and milestones.

## Requirements

- An Apple-silicon Mac with Xcode 27 (the app targets iOS 27).
- [rustup](https://rustup.rs). `rust-toolchain.toml` installs the pinned toolchain and the iOS targets.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
- On each host: `wezterm-mux-server` on a unix socket, reachable over SSH. iWez builds against [`nickvikeras/wezterm`](https://github.com/nickvikeras/wezterm), upstream WezTerm plus a resize fix and a tab-title fix (DESIGN §4); hosts should run a WezTerm with those fixes. DESIGN §8 is the host setup runbook.

## Build

```sh
scripts/fetch-wezterm.sh
make test-swift
make core
make ios
```

- `scripts/fetch-wezterm.sh` clones the pinned WezTerm revision into `vendor/wezterm` and applies `patches/wezterm-ios.patch`. The Rust workspace uses WezTerm's crates from there.
- `make test-swift` runs the Swift package tests on macOS. It needs no signing and no network.
- `make core` builds the Rust core for the device and simulator slices.
- `make ios` generates `ios/iWez.xcodeproj` and builds the app for the simulator.
- `make host` builds the macOS test harness binaries, and `make test-throwaway` runs the contract tests against a throwaway mux under `/tmp/iwez-*`.

Builds default to two jobs, because the Mac they were tuned on is shared. Raise `CARGO_BUILD_JOBS` and `NUM_JOBS` on a dedicated machine.

## Running on a device

1. Copy `ios/Local.xcconfig.example` to `ios/Local.xcconfig` and set your Apple Developer Team ID. The file is gitignored.
2. Change the bundle IDs (`dev.nickv.iwez*` in `ios/project.yml` and the session scripts) to ones your team can register.
3. `make ios-device`.

iCloud sync of the host list uses the iCloud key-value store entitlement, which needs a paid developer account. With a free account, remove `ios/App/iWez.entitlements` and the `entitlements:` block in `ios/project.yml`.

## Test scripts

The session scripts under `scripts/` (`sim-session.sh`, `device-session.sh`, `ui-tests.sh`) drive whole simulator and device runs. They take devices, hosts and output paths from the environment, or from a gitignored `local.env` at the repository root or in `~/.config/iwez/` (`scripts/local-env.sh`); `local.env.example` lists every variable. Output goes under `$IWEZ_RUN_DIR` (default `~/.local/state/iwez-run`) and the gitignored `results/`. The throwaway muxes these scripts and `make test-throwaway` start use the WezTerm installed at `/opt/homebrew/bin/wezterm` and `/opt/homebrew/bin/wezterm-mux-server`. `scripts/upgrade-wezterm.sh` is maintainer tooling for upgrading WezTerm on a Linux host and a Mac.

## License

MIT; see [LICENSE](LICENSE). Third-party parts keep their own licenses:

- WezTerm (MIT, Wez Furlong): the Rust crates fetched into `vendor/wezterm`, `patches/wezterm-ios.patch`, the custom glyph code ported in `ios/Packages/IWezRender/Sources/IWezRender/CustomGlyphs/`, and the app icon (`ios/App/NOTICE-AppIcon.txt`).
- `patches/termios`: the `termios` crate (MIT, David Cuddeback) with an iOS patch.
- Symbols Nerd Font Mono (SIL OFL 1.1): `ios/Packages/IWezRender/Sources/IWezRender/Fonts/`.
- The Rust dependencies listed in `Cargo.lock` carry their own licenses. The WezTerm crates pull in libssh (LGPL-2.1), which is statically linked into the built core.
