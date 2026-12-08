# iWez: design and build plan

This is the design record for iWez. It describes an example setup of three hosts: a Linux host, a Mac, and a devbox reachable only through a gateway. The app has no code for any of them.

This document is the plan for building iWez. It records the architecture decision, the measured tradeoff between the two candidate architectures, the UX, the host setup, and the milestones, so that each piece of work below can be started without re-opening the question of how.

Status: design complete. Both candidate architectures were built as runnable end-to-end prototypes ("spikes") and measured. The document was then fact-checked against the evidence by five adversarial reviewers, and their findings are folded in.

The research notes, prototypes and run logs behind this design are not published.

Notation:

- **`~`** marks a modelled or estimated number.
- **[INFERENCE]** marks a claim that was not verified.
- Fact IDs (F, A, B, E) refer to §2.
- Milestones are written M-1, M0 … M3. "Apple M1" always means the chip.

---

## 0. TL;DR

**What.** iWez is a native iOS 27 WezTerm client for iPhone 17 Pro and iPad Pro. It attaches to the WezTerm multiplexer (the "mux") on each host: the Linux host first, the Mac once it runs a unix-domain mux server, and later the devbox. It shows every workspace, tab and pane, lets you read and type into any pane with a Termius-style terminal, and can create, split, close and rename tabs, panes and workspaces. It uses what WezTerm itself provides, plus, where a host names one, a program that lists the places you can open there in a format iWez defines (§7.12), so it is not tied to any worktree script or to any program running in the panes.

**Two architectures were built end to end in the iOS 27 simulator and measured:**

- **Path A, phone-direct.** The app contains a Rust core. The core speaks WezTerm's own client protocol ("codec") to each host's mux over SSH, using the russh library. Nothing is installed on the hosts.
- **Path B, relay.** A small daemon, `iwezd`, runs on each host next to the mux and sends the phone only what it asks for.

**Decision: build Path A now, keeping the Rust core ready so any single host can switch to a relay later without a rewrite.** The final three-lens judge panel voted for this unanimously ("option C": C 8.5 / 8.5 / 7.5, against A 7.5 / 7 / 6 and B 5 / 6 / 5). The reasons:

- **Path A works end to end** and had the best measured latency.
- **It is one artifact** with nothing running on the hosts.
- **The mux-facing code is reusable.** `iwez-mux`, the code that talks to the mux, has no transport or FFI types, so it is also exactly what a relay would run. It already runs unchanged on a host.
- **Its one cost is accepted.** While the app is open, the phone receives every busy pane's updates (40–50 KB/s with 3 busy agents). iWez is for short checks, so this is fine (§1.1).
- **A relay gets built** for a host only when a written trigger fires (§3.5).

```
 iPhone / iPad: iWez
   SwiftUI + CoreText renderer + input          ← Swift
   IWezCore (Rust xcframework, UniFFI):         ← Rust
     iwez-core : russh (one SSH connection per host; the Secure Enclave key signs through a Swift callback)
     iwez-mux  : codec 45 client with no FFI types (message allowlist, subscriptions, early drop,
                 pane activity) → iwez-proto events + packed PaneFrame rows
   │ SSH over Tailscale. direct-streamlocal channel to the mux socket
   │ (fallback: exec "env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=<sock> <abs>/wezterm cli --prefer-mux --no-auto-start proxy")
   ▼
 each host ─────────────────────────────────────────────────────────────────────────
   wezterm-mux-server (unix domain)   ◄── the desktop WezTerm GUI is attached here too
   (only if a trigger fires: iwezd = iwez-mux on the host, serving the iWez protocol)
```

**The two paths, head to head.** Details and sources are in §3.4.

| | Path A: phone-direct | Path B: relay |
|---|---|---|
| Installed on hosts | nothing beyond sshd and the mux server | the `iwezd` binary and a supervised watcher, on every host |
| Connect → Board (sim, warm) | **76–156 ms** (streamlocal) | 184–378 ms typical |
| Keystroke echo, median (p50) | 4.6–4.9 ms | 5.4–6.3 ms |
| Phone data on the Board, agents as they are today | 24–29 KB/s (fixture); 40–50 KB/s (a real mux) | **~0–0.14 KB/s** |
| Phone data while watching one busy pane | 155–240 MB/h ~ as today; 8–34 MB/h ~ with agent config (every pane still streams) | **4–6 MB/h ~** at 10 Hz |
| Phone CPU | Rust core 1–3 % of one Apple M1 core; UI redraw dominates | core ~0 %; same UI redraw |
| App size and build | +5.1 MB stripped; Rust core 7.8 min clean, 15–19 s incremental | pure Swift in the spike (~70 s clean); a relay host under C keeps the Rust core anyway |
| WezTerm upgrade | a codec change means an app rebuild (none in 18.5 months; hosts are upgraded together) | rebuild `iwezd` on that host |
| Moving parts | 1 (the app) | 3 (app, `iwezd serve`, watcher), plus a second protocol to version |

**Rules for the desktop, on both paths: looking around never changes what the desktop sees, and an action does exactly what the matching `wezterm cli` command does.**

- Browsing sends only reads: no resize, pane focus, zoom or palette change. The one exception is opt-in: with "Resize to phone automatically" on in Settings, staying on a pane resizes it to the phone (§10.6, U11).
- Input is sent only while you are explicitly typing (§6.6).
- Actions (new tab or workspace, split, close, rename, show on desktop) send one message each, only when you take them (§7.10).
- `iwez-mux` enforces this with a type-level allowlist of the messages it may send.
- Throwaway test servers never touch the real mux sockets (§9).

**Milestones** (§10):

| Milestone | What it covers |
|---|---|
| M-1 | Host prep on the Linux host (linger, sshd settings). The Mac joins once it moves to a unix-domain mux server (§8.1). |
| Week 1 | Device checks, using the Path A spike extended for real hardware. |
| M0 | Read-only "glance" build (an internal gate). |
| M1 | Typing and actions (new tab or workspace, split, close, rename, show on desktop): the first build for daily use. |
| M2 | Polish. |
| M3 | Resize to phone, the devbox, and a relay for any host whose trigger fired. |

**Start here.** Do §8.2 (the Linux host), then the gates in §10.1, then §10.2. §8.1 (the Mac) waits until the Mac is migrated.

---

## 1. Scope and constraints

### 1.1 Product constraints
- **iOS 27 only, universal** (iPhone 17 Pro and iPad Pro: hardware keyboard, trackpad, Stage Manager).
  - The iOS 27 SDK makes the scene-based lifecycle and a launch screen mandatory.
- **Navigation:** swipe through workspaces, tabs within a workspace, and panes within a tab.
- **Interaction:** Termius-like input.
- **Hosts:** the Linux host's mux server first. The Mac becomes a host once it moves to a unix-domain mux server (§8.1). Until then, development and tests use the Linux host and throwaway mux servers on the Mac. The devbox comes later (§8.4).
- **A design with no host daemon is preferred.** That preference is honoured. The costs are measured, and there is a documented way out.
- **Usage: quick checks on what runs in the panes (mostly coding agents) while away from the desk**, not all-day coding. **Phone data volume is not a constraint.**
- **Apple Developer Program:** a paid account.
- **A general WezTerm client, not an app for one workflow.** iWez uses what WezTerm itself provides: workspaces, tabs, panes, titles, working directories, bells, notifications and progress. It has no code for worktree scripts, omp or Claude Code. A particular workflow is served by general features plus things you configure: a workspace prefix per host, a key row, custom key mappings, saved commands, and a places program per host (§7.12). The places program is a contract iWez defines and a script on the host implements (`~/bin/places`, §1.3).
- **One protocol version.** The design stays general, but the app speaks only the protocol version the hosts run (codec 45). Supporting WezTerm's last stable release (20240203, codec 42) as well would need multi-version linking (E4).
- **The desktop rule:** looking around never changes what the desktop shows, unless you turn on "Resize to phone automatically" (§10.6, U11). An action you take does exactly what the matching `wezterm cli` command does, and the desktop sees the result (§7.10).
- **No push notifications.** The app shows what terminals signal while it is open (§4.7).

### 1.2 Hosts as they are today

| Host | Mux | Reachability | Notes |
|---|---|---|---|
| **Mac** (Apple M1, macOS 27) | the desktop GUI's built-in mux (`~/.local/share/wezterm/gui-sock-<pid>`); **no unix-domain mux server yet** | Remote Login on :22; **not on the tailnet**; `pmset sleep 1`, no autologin | See below |
| **Linux host** (Ubuntu 24.04, x86_64, glibc 2.39) | `wezterm-mux-server` at `/run/user/1000/wezterm/sock`, same nightly | LAN and **tailnet** (`devhost.example.ts.net`) | See below |
| **devbox** | a mux server | not on the tailnet; reachable only through another machine | Out of MVP scope (§3.5, trigger T4). Its WezTerm version is unknown. |

- **Mac:**
  - WezTerm is `20261020-080636-b8f0d52e` (the fork, §4.2), an app bundle copied in by hand. Homebrew still records the stable 20240203 release, which speaks codec 42.
  - The GUI mux serves clients from the GUI's main thread. New connections were seen to stall for 14 s or more.
- **Linux host:**
  - WezTerm is `wezterm-nightly 20260929-100308-8e4f87f7`, a deb built from the fork (§4.2) and held: one commit behind the pin, a fix in the desktop client only, which runs on the Mac.
  - `Linger=yes`; the §8.2 `systemd --user` unit `wezterm-mux-server` starts the mux at boot.
  - It runs OpenSSH 9.6.

The tailnet already contains the Linux host, the iPhone (a direct connection on the LAN) and the iPad. WezTerm is upgraded by hand, on both hosts together. The desktop GUI already requires matching codec versions.

### 1.3 An example WezTerm setup (context only; the app has no code for it)
- **Workspaces:** a worktree script keeps one workspace per repository. Locally it is named `<repo>`; on remote domains the desktop names it `<domain>:<repo>` (e.g. `devhost:iWez`), and a domain's home workspace is `<domain>` or `default`.
- **Tabs:** the script titles one tab per worktree; `master` tabs are often untitled. The general naming rule (§7.1) shows them as the worktree's folder name or `master`.
- **Splits:** split tabs are common, e.g. two 149-column panes in a 299-column tab.
- **Programs:** agents such as omp and Claude Code put their state in the pane title. The app shows titles verbatim, plus the bells, notifications and progress that programs send (§4.7).
- **Places:** `~/bin/places` prints the worktrees of each repository the script manages, and the commands that create one (`git worktree add ../{name} && cd ../{name}`), in the §7.12 format. It is the places program of the hosts that use the script.

### 1.4 Non-goals
- A local shell, or SSH to arbitrary hosts without a mux.
- Any knowledge of particular programs or scripts (worktree scripts, omp, Claude Code): no parsing of their titles or output, and no special cases for them. What the mux cannot tell the app, a host program reports in a format iWez defines (places, §7.12).
- Push notifications while the app is closed.
- Resizing or zooming panes from the phone before milestone M3 (§10.6).
- The devbox before M3, and an Android client.

---

## 2. Verified facts

These come from four kinds of source:

- reading the WezTerm source at the servers' commit (`b09b56c29`);
- spikes on throwaway servers;
- read-only observation of the real muxes;
- where marked: agent bundles and docs (E2), published measurements (E5), and upstream issue reports (E6).

### 2.1 The WezTerm mux

| # | Fact | Evidence |
|---|---|---|
| F1 | The wire protocol is the `codec` crate, `CODEC_VERSION = 45`, and clients require an exact match. There has been no version bump in the 18.5 months since 2025-03-08. The one layout change without a bump since then (`Pattern::CaseSmartString`, 2026-07-31) affects only scrollback search. | `codec/src/lib.rs:445` |
| F2 | The mux pushes render updates for **every pane with output to every connected client**. Clients cannot subscribe or filter. | `dispatch.rs:111-113`; a read-only probe |
| F3 | On a real GUI mux with 3 busy omp agents, a passive client received **40–50 KB/s**. Each frame of omp's title spinner fans out into a render push, 2 × `NotifyAlert` and a `WindowTitleChanged`. | a read-only probe of the real mux |
| F4 | Alerts (bell, OSC 9/777 toast, progress, user vars) reach every connected client but are **not stored**. | WezTerm source |
| F5 | **Size, active tab/pane, zoom and palette are shared server state.** `Resize` and `SetPaneZoomed` resize the pane for everyone. `SetFocusedPane` switches the desktop's tab. Upstream's own client (`ClientPane::new`) sends `SetPalette` for every pane, which recolors the desktop. | spikes on throwaway servers |
| F6 | `SendKeyDown` is encoded **by the server**, using the pane's own keyboard modes (DECCKM, kitty/CSI-u). `SendPaste` is bracketed on the server. The exact bytes were verified. | spikes on throwaway servers |
| F7 | `wezterm cli proxy` without `--no-auto-start` **starts a new, empty mux**. `wezterm cli` never reads `wezterm.lua` to find its socket. A second `wezterm-mux-server` **unlinks and re-binds an existing socket path**, which orphans the live server. | `local.rs:80-89` |
| F8 | The GUI's built-in mux serves clients on the GUI's main thread. New connections were seen to stall for 14 s or more. | a read-only probe of the real mux |
| F9 | The mux's outgoing queue per client is **unbounded**. A stalled or half-open client can grow memory inside the mux process. | `dispatch.rs:49-58` |
| F10 | Each attached client makes the mux compute and encode pushes for every busy pane: **+3.3–3.8 % of one Apple M1 core per client** (measured with 3 fake-omp panes and 1 log pane). | spikes on throwaway servers |
| F11 | On the exec-proxy transport the server **replaces a client's `ssh_auth_sock` with the proxy's own** and prefers proxy entries. If `SSH_AUTH_SOCK` is set in that environment, typing from the phone repoints the mux's SSH-agent link for every desktop pane. | `sessionhandler.rs:310-319`; `ssh_agent.rs:145-203` |

### 2.2 Path A (phone-direct), end to end

| # | Fact |
|---|---|
| A1 | **One UniFFI Rust core** (codec 45 thin client + russh 0.63.3) drives a Swift 6 SwiftUI app in the iOS 27 simulator. It showed the live workspace → tab → pane tree, rendered a busy pane, typed into a pane and showed the echo, and refused a wrong pinned host key. |
| A2 | Both transports carry the codec stream. **russh supports `direct-streamlocal`** (`channel_open_direct_streamlocal`): 1–46 ms from channel open to the codec reply, with nothing running on the host. The exec proxy took 44–132 ms. |
| A3 | Signing shaped like the Secure Enclave's works. russh calls a Swift `SshSigner` (CryptoKit P-256) through an async UniFFI callback trait. There was no deadlock in about 26 connects, 6+ of them with a signer that suspends and hops to the main actor. Not yet tried with a real SE key on a device. |
| A4 | Connect → Board: 76–156 ms (streamlocal, warm). Echo p50: 4.6–4.9 ms. Reconnect after the SSH session was killed: 58–80 ms at moderate load, 171–219 ms under heavy load, with subscriptions restored. |
| A5 | The Rust core uses 1–3 % of one Apple M1 core on the Board (1.1 % in "Blind" early-drop mode). While watching, the process is at 11–16 %, but that is the Swift redraw, which is identical on Path B. Memory is 26–37 MB. |
| A6 | Ingest was 24–29 KB/s on the fixture whatever the phone did. Early drop saves CPU, not bytes (F2). |
| A7 | The stripped app is 5.84 MB, of which the core adds 5.1 MB. Lua, OpenSSL and both C SSH libraries are dead-stripped from the binary but still built. A clean core build takes 467 s (463 crates); incremental builds 15–19 s; generating the Swift bindings 1.6 s. |
| A8 | **The session core (`iwez-mux`) has no FFI or SSH types.** The same code runs on a host over a unix socket (`iwez-mux-host`), which is what a relay would embed. |
| A9 | Bug found: `wezterm cli proxy` uses request serial 1 for its own `SetClientId`, and can forward that reply to the client. Fix: client serials start at 100. Streamlocal is not affected. |
| A10 | The Swift that UniFFI 0.32.2 generates for **async callback traits fails Swift 6 checks**, so it is compiled as a separate Swift-5-mode module. |

### 2.3 Path B (relay), end to end

| # | Fact |
|---|---|
| B1 | A relay (`iwezd`) run read-only on a real GUI mux cut Board traffic from 43 KB/s to 0. Watching the busiest agent at 10 Hz with streaming DEFLATE, traffic fell from ~24 KB/s to 0.68 KB/s. On a *throwaway* mux, alerts missed during a 25 s disconnect were replayed from the journal. The watcher never ran against the real mux. |
| B2 | `iwezd` builds and runs on the Linux host (356 s cold; the binary needs glibc ≥ 2.39). Over the LAN with SSH in the loop, hello arrived in 0.26–0.38 s and echo p50 was about 5 ms. |
| B3 | A pure-Swift phone (SwiftNIO SSH + Compression.framework) works in the simulator. But SwiftNIO SSH has **no client keepalive and no direct-streamlocal; it never starts a rekey itself, has no post-quantum key exchange or ChaCha20, and signs synchronously on its event loop**. |

### 2.4 Mitigations, coupling and energy

| # | Fact |
|---|---|
| E1 | **Agent configuration cuts ingest about 13× on the fixture.** For 3 fake-omp panes, a static title and no footer animation took it from 19.1 to 1.46 KB/s, and from 159 to 5.6 pushes/s.<br>omp's settings are `display.shimmer: disabled`, plus a static-title extension that keeps `>`/`!`. The extension is specified but **not yet written or run**.<br>For the real mux, ~3–5 KB/s is extrapolated, not measured. |
| E2 | Claude Code (2.1.71 bundle): its title changes about once a second, and only while its terminal has focus. By default it sends no notification under WezTerm. `preferredNotifChannel` makes the mux deliver toasts. Hooks (`Stop`, `PermissionRequest`, `StopFailure`) can post to ntfy. |
| E3 | Attention can be rebuilt after a reconnect from one `ListPanes` plus a per-device record of what you last saw. **Do not use `seqno` to detect new output:** every spinner write bumps it. |
| E4 | One binary can link **several WezTerm revisions**. Four were built into one macOS binary with no native-library conflicts; iOS is inferred. |
| E5 | **CPU does not separate the two paths; radio time and data volume do.** These figures are modelled from older Android studies and could be off by 2–3×.<br>On Wi-Fi, a Path A Board that *polls* (every 10 s, as modelled) matches B (≤0.05 %/h). A Board that *streams*, with configured agents, costs 0.1–1.6 %/h, against B's ≤0.03 %/h.<br>Data stays higher: ~7–14× on a Board polled every 25 s (0.7–1.4 vs ~0.1 MB/h; 20–40× at 10 s), and ~1.5–8× while watching (8–34 vs 4–6 MB/h).<br>Keepalives of 10 s or less keep LTE/5G fully awake; 25 s or more lets it idle. |
| E6 | Claude Code reportedly duplicates its conversation into scrollback on every resize (SIGWINCH). A phone-side resize would therefore permanently damage the desktop's scrollback. Source: anthropics/claude-code#40555, #49086, #51828 and #55762, as cited by the UX judges; not reproduced locally. |

---

## 3. Architecture

### 3.1 What both paths share
1. **The Swift app:** SwiftUI screens, the CoreText renderer, input, actions and lifecycle (§6–7).
2. **`iwez-proto`:** event types and packed **`PaneFrame`** rows (§5).
   - In Path A they cross the Rust→Swift boundary as bytes; in a relay they cross SSH.
   - The Swift `PaneFrame` decoder is the same either way. It was copied unchanged between the spikes.
3. **`iwez-mux`:** the session core with no FFI types (§4). The phone runs it in Path A; `iwezd` runs it in Path B.
4. **Host prep:** a unix-domain mux on the Mac, Tailscale, host keys, and the safety rules.

### 3.2 Path A: phone-direct (chosen)
- **Transport.** By default russh opens a **direct-streamlocal** channel to the host's mux socket on the host's single SSH connection:
  - the Mac, once it runs a unix-domain mux server (§8.1): `/Users/alice/.local/share/wezterm/sock`;
  - the Linux host: `/run/user/1000/wezterm/sock`.

  No remote process runs, and nothing can auto-start a mux. The fallback is an exec channel running `env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET=<mux socket path> <abs wezterm> cli --prefer-mux --no-auto-start proxy`, with client serials ≥ 100 (A9, F11).
- **Session.** `iwez-mux` does the handshake (requires codec 45), lists panes, fetches the screen of subscribed panes, handles pushes and resyncs. It emits iwez-proto events plus packed `PaneFrame` bytes, only for subscribed panes and at a capped rate.
- **Ingest.** The phone cannot filter pushes (F2), so while the app is open it receives every busy pane's updates: 40–50 KB/s on a real mux with 3 busy omp agents (F3), about 150–180 MB an hour. This is accepted, because iWez is for short checks (§1.1). **Early drop** (§4.4) keeps the phone's CPU cost at 1–3 % of a core (A5). If data ever matters, agent configuration cuts it about 13× with no app change (E1).
- **Activity.** Titles, bells, notifications and progress are shown as WezTerm reports them, plus a "new output" mark the app keeps per pane (§4.7). Nothing is delivered while the app is closed.

### 3.3 Path B: relay (documented; built per host only on a trigger)
- **Processes.** `iwezd serve` runs `iwez-mux` next to the mux, one per phone session, over an SSH exec channel. `iwezd watch`, supervised, keeps an alert journal.
- **Phone side.** The phone's core switches that host to a **relay transport**. It speaks the iWez protocol (iwez-proto) instead of codec and hands Swift *the same* events and `PaneFrame` bytes, so no Swift changes. Under C the app keeps its Rust core.
- **Reference design:** §11.

### 3.4 Head-to-head (measured unless marked `~`)

| Dimension | Path A (spike) | Path B (spikes) | Favours |
|---|---|---|---|
| Host install | none | `iwezd` + a supervised watcher per host; the binary needs glibc ≥ 2.39, or a build per host | A |
| Connect → Board | 76–156 ms streamlocal; 98–243 ms exec (170–331 ms after the A9 fix, under load) | 184–378 ms typical (iPhone sim up to 800 ms) | A (one hop fewer) |
| Echo p50 | 4.6–4.9 ms | 5.4–6.3 ms | tie |
| Reconnect | 58–80 ms (171–219 ms under heavy load), subscriptions restored | not measured | — |
| Board data, agents as today | 24–29 KB/s fixture; 40–50 KB/s real mux | 0–0.14 KB/s | B |
| Board data, with agent config | 1.5 KB/s fixture; ~3–5 KB/s real (extrapolated); polling ~2–4 MB/h ~ at 10 s, ~0.7–1.4 MB/h ~ at the designed 25 s or more | ~0.1 MB/h ~ | B, smaller gap |
| Watching data | ~155–240 MB/h as today; ~8–34 MB/h with agent config (every pane streams) | ~4–6 MB/h at 10 Hz | B |
| Energy on Wi-Fi (Board) | streaming Blind with configured agents 0.1–1.6 %/h ~; polling ≤0.05 %/h ~ | ≤0.03 %/h ~ | B, unless A polls |
| Upgrade coupling | a codec change needs an app rebuild (none in 18.5 months); multi-revision linking possible (E4) | rebuild `iwezd` on that host | about a tie when hosts are upgraded together |
| Phone build | Rust core: 7.8 min clean, 15–19 s incremental, 3 carried patches, a Swift-5 glue module | Swift only in the spike; under C the app keeps the Rust core anyway | B (spike) / tie (under C) |
| Host load | +1 mux client only while the phone is attached (F10) | the watcher is attached around the clock (+50–60 mW on an Apple M1 while agents are busy) | A |
| Debugging | 1 process on the phone + a host harness | 3 processes, 2 protocols | A |

### 3.5 Decision and relay triggers
**Decision: C.** Build Path A, keep `iwez-mux` ready for a relay, and build a relay for a host **only** when one of these triggers fires. The final panel was unanimous.

| Trigger | Signal | Action |
|---|---|---|
| **T1: heavier use** | iWez comes into use for long sessions on cellular, and data or battery starts to matter | Agent configuration first (E1); then relay that host |
| **T3: connect stalls** | Stalls of several seconds on new connections persist on a unix-domain mux server (§10.1 gate 2) | Relay with one persistent mux connection on that host |
| **T4: codec island** | The devbox runs a different codec, and multi-revision linking (E4) proves awkward | Relay on the devbox, or on a gateway machine |

**Do not build `iwezd` pre-emptively.** The session core is shared. The extra work is the daemon, serve hardening and host deployment (about 10–16 person-days), plus the protocol spec and golden vectors (about 3–4 person-days).

### 3.6 Other decisions

| ID | Decision | Source |
|---|---|---|
| D1 | **A thin client on `codec` with a type-level allowlist** of messages it may send. Never upstream's `ClientDomain` (F5). | 3/3 |
| D2 | **SSH is russh inside the Rust core**: streamlocal, keepalive, post-quantum key exchange and ChaCha20, async signing. SwiftNIO SSH is the fallback only if russh fails on a device: exec-channel bytes fed into `iwez-mux`. | final panel 3/3 |
| D2k | **One Secure Enclave P-256 key per device**, signing through `SshSigner`. Access control `.privateKeyUsage` only, with no per-signature prompt. Face ID gates *the app* when it unlocks. Host keys are trusted on first use and pinned by SHA256 fingerprint; a mismatch on the SSH host is a hard stop (§6.3). On the LAN fallback name it is only logged (§4.6). | 3/3 |
| D3 | **Renderer staged.** Milestone M1 draws CoreText rows off the main thread into per-row layers. A Metal glyph-atlas renderer (explained in §6.5) comes when device triggers fire. A full 149×61 redraw on the main thread took ~15 ms *in the simulator*, so only changed rows are redrawn from day one. | 2/3 staged |
| D6 | **Looking around never changes the desktop; an action does what the matching `wezterm cli` command does.** Browsing sends only reads. New tab or workspace, split, close, rename and "show on desktop" are explicit actions (§7.10). Resizing a pane to the phone is milestone M3, behind a spike (§12.3). | panel 3/3; actions added as a product decision |
| D7 | **Tab-major pane pager** on a bottom bar; a header swipe switches workspaces; two fingers on the terminal pan the view (§7.3). | 3/3 |
| D9 | **Activity is what terminals signal** (title, bell, notification, progress) plus the app's own "new output" mark. No program-specific parsing and no push notifications (§4.7). | product decision |
| D10 | **M-1 (host config) → week-1 device checks → M0 → M1 → M2 → M3**, scoped for Path A. | final panel 3/3 |
| D11 | **Tailscale MagicDNS for the Mac and the Linux host**, with the LAN as fallback; the devbox deferred (T4). | 2/3 |

### 3.7 Rejected alternatives

| Alternative | Why not | Revisit if |
|---|---|---|
| **Path B on every host from day one** | Three artifacts, a protocol to maintain, and watcher supervision on two OSes, before any trigger shows a need | Any §3.5 trigger |
| **Hybrid per host from day one** | Pays for both paths before either is needed | Two hosts trigger at once |
| **Upstream `ClientDomain`/`ClientPane`** (the Android port's approach) | Sends `SetPalette` for every pane, echoes titles, passes the real `SSH_AUTH_SOCK`, and sends Resize/SetFocusedPane on render and focus. Reattach deadlocks in that port | Never, without an allowlist wrapper |
| **Reimplementing the codec in Swift** | termwiz serde layouts can change silently; needs vendored zstd; 3–5k lines | — |
| **SwiftNIO SSH as the primary SSH library** | Gaps listed in B3 | russh fails on a device |
| **TLS domains** | Credentials regenerate on every mux restart; the certificate has no IP address; it opens a listening port; a pipelining stall bug | SSH reconnect proves bad on cellular |
| **SwiftTerm, libghostty or hterm views** | They encode input from their own terminal modes and keep a second scrollback, while the mux encodes keys on the server | A renderer that takes plain cell grids ships |
| **Rust wgpu renderer reusing wezterm-gui** | Tied to the `window` crate; `wezterm-font` does not build for iOS; no SF Mono or emoji | An Android client sharing the renderer |
| **Resize to phone in the MVP** | Changes the size for every client; some programs duplicate their scrollback on a resize (E6); zooming also focuses the pane | Milestone M3, after the §12.3 spike |
| **LAN only** | Kills "check from anywhere"; iOS Local Network permission pitfalls | Tailscale is disallowed on the Mac |

---

## 4. The Rust core

### 4.1 Crates

| Crate | Contents | Depends on |
|---|---|---|
| `iwez-proto` | Event types, `PaneFrame` encode and decode (§5), relay protocol types (§11), and an `iwez-golden` bin that writes golden test vectors | serde, flate2; **no WezTerm** |
| `iwez-mux` | The session core: `run_session(stream: AsyncRead + AsyncWrite, config) → events`. Handshake, allowlist, resync, pane cache, subscriptions, early drop, pane activity (§4.7), bounded outputs. **No FFI, no SSH, no runtime singletons.** | WezTerm `codec`, `mux`, `termwiz`, `wezterm-term` (§4.2); `iwez-proto` |
| `iwez-core` | UniFFI staticlib. One process-lifetime tokio runtime. A `MuxHost` per host: russh connect, host-key pinning, `SshSigner`, streamlocal or exec, reconnect with backoff, ingest meter. Callback traits `HostObserver` and `FrameSink`; `PaneSubscription.cancel()` | `iwez-mux`, russh and uniffi (both exact pins) |
| `iwez-mux-host` | Host and macOS harness: runs `iwez-mux` over a unix socket. It is the contract-test driver and the seed of `iwezd`. The `--listen`, `--trace-pdus` and `--no-client-id` flags are **new in milestone M0**. | `iwez-mux` |
| `uniffi-bindgen` | Tiny host-only bin that calls `uniffi::uniffi_bindgen_swift()` | uniffi `cli` |

**Build rules.**
- Build `iwez-proto`, `iwez-mux`, `iwez-core` and `iwez-mux-host` in **one cargo invocation per target**. Separate invocations unify features differently and rebuild the whole WezTerm tree.
- Build `uniffi-bindgen` **separately**, with its own `CARGO_TARGET_DIR`, so `uniffi/cli` never unifies into the core.

### 4.2 WezTerm dependency, patches and pins
- **WezTerm crates** come from a local checkout of `github.com/nickvikeras/wezterm`: upstream WezTerm plus a resize fix (`074bfa8c9`, `8e4f87f7a`) and a tab-title echo fix (`b8f0d52ef`), the revision the Mac runs.
  - The echo fix is in `wezterm-client`, the desktop's client domain: it stops the desktop sending a tab title the server just reported back to the server, which made two renames in flight flip the title forever. iWez builds none of `wezterm-client`, and the Linux host's server needs no change for it (§1.2).
  - `scripts/fetch-wezterm.sh` clones it at `b8f0d52ef` into `vendor/wezterm` (gitignored) and applies `patches/wezterm-ios.patch`. That 1-line `config` fix gates `RLIMIT_NPROC` with `not(target_vendor = "apple")`.
  - The workspace depends on those crates by path. `make core` runs the script first; the script does nothing when the checkout is already at the pinned revision with the patch applied.
- **In the iWez workspace:**
  - `[patch.crates-io] termios` → `patches/termios` (an `ios` arm, 2 lines);
  - a direct dependency `openssl = { version = "0.10", features = ["vendored"] }`, because `async_ossl` vendors OpenSSL only on macOS, Windows and musl.
- **Upstream PRs:**
  - the `config` cfg fix;
  - `async_ossl`'s cfg (adding `target_vendor = "apple"`);
  - an iOS arm for termios, or termwiz moving to `nix::sys::termios`.
- **Pins:**
  - russh `=0.63.3` with its prerelease `ssh-key =0.7.0-rc.11`, and `p256 = 0.14` (it must track that ssh-key);
  - UniFFI `=0.32.2`;
  - `rust-toolchain.toml` 1.98.1;
  - **seed `Cargo.lock` from WezTerm's lock at b09b56c29**, and keep `varbincode 0.1.0` / `zstd 0.11.2` at the server's versions (serde-relevant).
- **Optional trims:**
  - Dropping ssh2/libssh2 needs a **second change in the patch**, to WezTerm's root `Cargo.toml`: `wezterm-ssh = { path = "wezterm-ssh", default-features = false, features = ["libssh-rs", "vendored-openssl-libssh-rs"] }`. Features only add up across the graph, so iWez cannot turn them off from outside. Not built yet.
  - aws-lc-rs → ring saves 0.6 MB.

### 4.3 Message allowlist
- **Three capabilities on the same session.** `ReadConn`, `InputConn` and `ActionConn` are type-level capabilities on **the same mux session**, never a second long-lived session: a second session would double ingest and host cost (F2, F10). The one exception is `SetFocusedPane`, below.
  - `MuxWriter::send` takes read PDUs anytime.
  - Input PDUs require an `InputGrant` token, which exists only while input is armed (§6.6).
  - Action PDUs require an `ActionGrant`, created for exactly one message when you take an action (§7.10).
- **Read PDUs:** `GetCodecVersion`, `ListPanes`, `GetLines`, `GetPaneRenderChanges`, `GetPaneRenderableDimensions`, `GetImageCell` (§5.1), `Ping`.
- **Input PDUs:**
  - The first input or action grant sends `SetClientId{hostname: "iWez (<device>)", ssh_auth_sock: None}` once, mid-session.
  - After that: `SendKeyDown`, `SendPaste`, `WriteToPane`, and `SendMouseEvent` only as one wheel notch up or down to a pane with `MOUSE_GRABBED` (§7.3).
- **Action PDUs**, each the same message as its `wezterm cli` command (§7.10): `SpawnV2`, `SplitPane`, `KillPane`, `TabTitleChanged`, `RenameWorkspace`, `SetFocusedPane`.
  - `SetFocusedPane` goes on its **own short-lived mux session**: a second streamlocal channel on the same SSH connection, with no `SetClientId`, closed as soon as the reply arrives. The main session therefore never has a focused pane, so `wezterm cli` commands run outside a pane never target the phone. The §12.3 GUI check verifies this with `wezterm cli list-clients`.
- **Resize to phone (milestone M3, §10.6)** is the one form in which `Resize` and `SetPaneZoomed` are representable: `SetPaneZoomed{zoomed: true}` on the tab's active pane (refused unsent otherwise, and when the tab is already zoomed) returns a `PhoneResizeGrant` that allows exactly one `Resize` of that same pane, held for a fixed margin after the zoom's reply and never sent if the tab is restored or unzoomed first (§10.6); the restore is an unzoom (`SetPaneZoomed{zoomed: false}`) that cannot encode anything else. One `ActionGrant` covers the pair. Trace lines carry `zoomed=true|false`, and `scripts/pdu-trace-check.sh` fails any `Resize` that is not preceded by its own `zoomed=true` in the same session.
- **Never representable:**
  - a bare `Resize` or `SetPaneZoomed`, `SetPalette`;
  - `WindowTitleChanged`, `SetWindowWorkspace`, `MovePaneToNewTab`, `EraseScrollbackRequest`, `ActivatePaneDirection`, `AdjustPaneSize`;
  - any other `SendMouseEvent` (a click, drag, release or motion);
  - `SearchScrollbackRequest`, because of the silent `Pattern` change in F1.
- **Handshake.** Require `codec_vers == 45`; otherwise raise a typed `CodecMismatch{host, server_version}`. Hold the `ListPanes` result until the codec check passes, as the spike's `early_list` guard does.
- **Serials** start at 100 (A9).
- **Undecodable frames** are skipped by their length.
  - If a skipped frame's serial matches a pending request, that request fails and its inflight or fetching flags are cleared.
  - Skips are counted per ident and shown as a host warning.
- **Exec fallback:** always `env -u SSH_AUTH_SOCK` (F11).
- **Safety proof.** `--trace-pdus` (in the harness, and as a debug setting in the app) logs every outgoing PDU. Run it before pointing a new build at a real mux.

### 4.4 Session behaviour
- **Resync.** Send `ListPanes`:
  - on connect;
  - on `TabAddedToWindow`, `TabResized`, `PaneRemoved`, `TabTitleChanged`, `WindowWorkspaceChanged`/`RenameWorkspace` and `PaneFocused`;
  - on any push for an unknown pane id;
  - every 10 s while streaming, because tab order and the active tab are never pushed.
- **Subscriptions** are `(pane, lod ∈ {full, thumb}, max_hz)`.
  - The first frame is FULL, then only dirty rows follow.
  - Frames flush on the leading edge, then at most once per `1/max_hz`. Rows are deduplicated by hash.
  - A pane that was never pushed is fetched once with `GetPaneRenderChanges`, plus `GetLines` for missing rows.
  - **The palette is emitted before the first FULL frame of every subscription, through the same ordered stream.** The server sends `SetPalette` after the first push (`sessionhandler.rs:152-173`), so the FULL frame waits until the palette is cached.
- **Early drop**: pushes for panes that are not being watched are decoded **HeadOnly**: decompress, then read only `pane_id`, `mouse_grabbed`, `cursor_position`, `dimensions`, `dirty_lines` and `title`. That is enough for titles and the "new output" mark (§4.7). Watched panes are decoded in full. Early drop saves CPU, not bytes (A6).
- **Backpressure.** **The socket reader never blocks.**
  - It always drains the SSH channel. Otherwise the russh window fills, sshd stops reading the mux socket, and the mux's unbounded queue grows (F9).
  - The codec → core stage is bounded by *coalescing*: keep the latest push per pane, mark a watched pane `need_full` if its pushes were coalesced, and drop unwatched pushes.
  - The outputs to Swift are bounded queues: the latest frame per subscription, a coalesced model and status, and an alert ring.
  - If the core falls behind anyway, it closes the session rather than stop reading.
  - This replaces the spike's unbounded channels and is **required before milestone M0**.

### 4.5 Streaming and keepalive
- **The phone streams on every network** while the app is in the foreground. Unwatched panes are decoded HeadOnly (§4.4). An open pane streams at 30 Hz for about 1 s after input, then at 10 Hz.
- **SSH keepalive:** every 10 s.
- **Ingest meter** on the Debug screen, per host: bytes/s, messages/s, and the top panes.
- **Background:** close all sessions within the ~30 s grace period.
- **Hosts** set `ClientAliveInterval 30` / `ClientAliveCountMax 2`, so half-open sessions die within about 60 s (F9) (§8).

### 4.6 Reconnect and lifecycle
- **Reconnect** on EOF or error: retry immediately, then back off from 250 ms up to 8 s, restoring subscriptions.
  - **A host that does not answer is not retried.** When a TCP connect gets no answer within its 10 s timeout (no accept, no refusal), the host stops as `offline`, with `will_retry` false, and waits for "Reconnect now". The foreground and network changes leave it alone, like a terminal state (§6.3). A refusal or a failed resolve still retries with the backoff above, unless the LAN fallback name gets no answer too (below); an SSH or mux error always retries.
    - Why: on iOS, Tailscale stalls the whole tunnel when it is retried against a peer that never answers. Tailscale caps WireGuard at 64 packet buffers on iOS (`wgengine/wgcfg/mem_ios.go`, 1.104). Packets to a peer with no session wait in that peer's queue, and each new one restarts the 20-attempt handshake give-up. Once about 62 are waiting, the TUN reader blocks, and every peer and 100.100.100.100 stop for about 100 s, until the handshake gives up and frees them. A reproduction against Tailscale's wireguard-go (`417aef361226`) with an offline peer sent one packet every 1.5 s: the healthy peer stopped at 1 m 37 s and came back exactly 100 s later. Phone logs since Sep 29: 27 sessions lost in 134 min connected while iWez retried an offline host, against 3 in 151 min while it did not.
  - "Reconnect now" on a host that is still retrying cuts the backoff short. A connect attempt already running is left to finish; the next one starts at once. A host stopped in a terminal state (§6.3), stopped because it did not answer, closed, or not yet started is rebuilt from its record instead.
- **Foreground:** ping the existing session. If the `Pong` arrives within 10 s (the session's own ping limit), resync; otherwise reconnect.
  - A slow `Pong` is not a dead session. After a network change or a wake, a Tailscale path can take seconds to come back, and a new connection would wait for the same path. Phone logs from Oct 2026 show 19 sessions torn down by a 1.5 s limit, 16 of them in the background right after a path change.
- **Network changes** (`NWPathMonitor`) trigger the same ping or reconnect while the app is in the foreground. In the background they are ignored; the foreground ping covers them.
  - If `*.ts.net` fails to resolve, show "Tailscale not connected".
  - When a LAN name is configured, it races the SSH host in the same attempt (`race_lan` in `ssh.rs`). The SSH host runs alone for a 3 s head start. If it has no TCP connection by then, the LAN name starts alongside it, and whichever connects first wins while the other is dropped; an SSH host that already has its TCP connection when the head start ends has a working path and is not raced, however long its SSH handshake takes. If the SSH host cannot be reached (its name does not resolve, or no address accepts a TCP connection) before the head start ends, the LAN name starts at once. A resolving name does not prove the path works: phone logs from Oct 2026 show the MagicDNS names of both home hosts resolving while every TCP connect to them got no answer.
    - Measured on the Mac against a throwaway sshd, with the SSH host an address that never answers: the LAN connect took 10.05 s when the LAN name was tried only after the SSH host's TCP timeout, and 1.54 s with a 1.5 s head start; with 3 s it is the head start plus the LAN handshake. Whether the slow LAN connects on the phone while it is on another tailnet are spent on the SSH host's attempt (which the race shortens) or on the LAN attempt itself (which it does not) is not yet confirmed from the phone's SSH events.
    - The head start is the price of staying on Tailscale: a session over Tailscale survives leaving the Wi-Fi, while one on the LAN name does not. After a wake or a network change a Tailscale path can take seconds to come back (the 1.5 s Pong limit above tore down working sessions), so a shorter head start would put more of those reconnects on the LAN name.
    - An SSH, auth or mux error from the SSH host means the host answered, so its error decides: the LAN name is not started, or is dropped if it is still connecting. A LAN name that fails while the SSH host is still trying leaves the SSH host to finish.
    - If neither connects and the SSH host could not be reached, the LAN name's error decides whether the host retries. But if the SSH host got no answer, the host stops as described above: a retry would try that address again first.
    - Each attempt still tries each name once, so the race sends no more packets to a peer that does not answer than one connect per name. When both names get no answer (for example on cellular), the attempt ends when the later of the two gives up: the LAN name's 10 s TCP timeout runs from the end of the head start, and the SSH host's resolve and each of its addresses have 10 s each.
    - A session that came up on the LAN name does not remember it: each later reconnect starts with the SSH host again and reaches the LAN name after the head start.
  - The LAN name must present the same pinned host key. A LAN name that presents another key is another machine on a network that uses the same addresses (home routers share a few default ranges, such as 192.168.1.0/24), so iWez raises no host-key alarm: the SSH host's error stands, with the mismatch added to its reason.
- **Stall diagnostics** (`iwez-core` `stall.rs`): when a session is lost to silence (a missed `Pong`) or to a read error, one SSH-event line records the connection as the device saw it. It gives when bytes last arrived and left, and the kernel's TCP state for the socket (`TCP_CONNECTION_INFO`: retransmit timer, bytes not yet acknowledged, packet and retransmit counts).
  - Until a connection is established again or the host stops retrying (at most 3 minutes), the path to the session's address is probed every 5 s without SSH or the mux. Each round sends an ICMP echo and, for a Tailscale address, a DNS query to Tailscale's resolver at 100.100.100.100, which the device's own Tailscale answers.
  - Each new session runs one round while its path works (`stall probe baseline`), so an outage round is read against what the same probes return on a working path.
  - Together the lines tell a path that carries nothing from a host that stopped answering on its SSH port while the path still works, and show whether the device's own Tailscale is still passing packets.
- **Snapshot cache:** the model and recently viewed rows are kept on disk.
  - A cold start renders immediately with a "stale · 3 m" label.
  - Input is disabled until the session is live.

### 4.7 Pane activity (in `iwez-mux`, so a relay can run it unchanged)
The app shows what terminals themselves signal, as WezTerm does on the desktop. It has no knowledge of particular programs.

| Signal | Source | Shown as |
|---|---|---|
| Title | render pushes and `ListPanes` | the pane's title, live and verbatim |
| Bell | `NotifyAlert` bell (`BEL`) | 🔔 on the pane, rolled up to its tab, workspace and host, until you view the pane |
| Notification | `NotifyAlert` toast (OSC 9 or OSC 777) | an in-app banner with its text while the app is open (tap to jump), and the latest text on the pane's row until you view the pane |
| Progress | `NotifyAlert` progress (OSC 9;4) | a progress indicator on the pane and its tab |
| New output | cursor and scrollback movement in pushes (below) | • on the pane until you view it |

- **"New output" is app state, not a WezTerm signal.** The mux's `OutputSinceFocusLost` alert follows the desktop's focus, fires once per focus loss, and needs the desktop GUI attached, so it cannot say what the phone has seen. The core instead marks a pane when, since you last viewed it, its cursor moved to a later stable row or its `physical_top` grew. Both are HeadOnly fields. Title-only pushes do not count (spinner titles bump `seqno` constantly, E3), and neither do in-place redraws. This rule is unverified; the §12.1 contract tests check it, including that a spinner-only title write leaves the mark clear.
- **Viewed** means at least 50 % visible in a foreground scene for 1.5 s. Swift reports it with `mark_seen(host, pane)`, which clears the pane's marks.
- **Marks live in memory**, keyed by host and pane id, and are not saved when the app quits. All of a host's marks are dropped when its mux restarts (its highest pane id goes down). Bells and notifications raised while the app is disconnected are lost (F4).
- Events from the same pane within 1 s are coalesced.

### 4.8 The Swift boundary (UniFFI)
- **Exports** are synchronous functions that spawn onto the core's runtime: subscriptions, input, `mark_seen`, `request_image` (§5.1), the §7.10 actions (`spawn_tab`, `spawn_workspace`, `split_pane`, `kill_pane`, `rename_tab`, `rename_workspace`, `show_on_desktop`), `forward_loopback` (§4.9), which returns a `LoopbackForward` with `stop()`, and `list_places` (§7.12), which runs the host's places program on an exec channel of the live connection. The callback traits:
  - `HostObserver`: state, model, pane activity, palette, links, image (§5.1), alert, open URL (§4.9), pane gone, mux error, ingest;
  - `FrameSink`: `PaneFrame` bytes;
  - `SshSigner`: async.
- **Row data only ever crosses as packed `PaneFrame` bytes.** Records per cell cost 9–11 ms per frame.
- **The generated glue** lives in its own Swift-5-mode module, `IWezCoreSwift`, imported with `@preconcurrency import` (A10).
- **Ordering.** The core invokes all of a host's callbacks (`HostObserver` and `FrameSink`) sequentially from that host's session task. Swift's implementations `yield` synchronously into the host's single `AsyncStream` continuation, with no `Task {}` hop in between: per-callback `Task { @MainActor }` hops arrive out of order.
- **Cancellation.** Every stream has an explicit `cancel()` that also runs on drop. UniFFI does not propagate Swift Task cancellation.
- **One-shot observers:** `UploadObserver` (§10.5), `LoopbackForwardObserver` (§4.9) and `PlacesObserver` (§7.12) are called from the core's runtime, outside the host's ordered stream.

### 4.9 Browser logins (`open_url`)
A program on a host that opens a browser (such as a CLI's OAuth login) gets the login on the device it was typed on: the phone shows it, and the login's redirect reaches the program on the host. The desktop already does this through WezTerm; iWez follows the same contract, so the two never both open one login.

- **The contract (set up on the host; iWez does not change it).** On a host, `BROWSER` is a browser-helper script. It sets the pane's user var `open_url` (OSC 1337 SetUserVar) to `"<client hostname>\t<url>\t<ports>"`. The hostname is the `hostname` of the client with the lowest `idle_time` in `wezterm cli list-clients --format json` (the client that last sent input), with a trailing ` (via proxy pid N)` removed, or empty when the clients could not be listed. `<ports>` lists the loopback TCP ports that the program asking for the browser listens on, as comma-separated decimal ports, possibly empty (`8085`; Pulumi's `cli-login` reports two, `38965,41657`); a sender may leave the field out (`"<client hostname>\t<url>"`, as older senders do). The mux sends the user var to every attached client (F4), base64-decoded. The desktop's handler is a `user-var-changed` event in its `wezterm.lua` with a helper script: it opens the URL when the hostname is its own or empty, only for `https://` URLs, and forwards every listed port, or with none the port of a loopback `redirect_uri` in the URL.
  - Any program can set the user var; iWez reads a terminal signal with a fixed format, as it reads OSC 9 notifications, and has no code for the browser-helper script or for the programs that call it (§1.4).
- **Which client acts (`iwez-mux`, `open_url.rs`).** Everything before the first tab must equal this session's `SetClientId` hostname byte for byte (§4.3: `HostConnectionConfig.clientName(device:)`, `iWez (<UIDevice.current.name>)`). An empty hostname is the desktop's and another client's is not this one's; both are ignored. `SetClientId` goes out only before a session's first input (§4.3), so typing the command is what lists the phone as a client and makes it the most recent one.
  - Since iOS 16, `UIDevice.current.name` is the model name ("iPhone", "iPad") unless the app has the user-assigned device name entitlement, which iWez does not have. The iPhone's own app log shows `client_name=iWez (iPhone)` (iOS 27, 2026-10-23), and on streamlocal `list-clients` shows that hostname unchanged. The iPad is `iWez (iPad)` [INFERENCE: the `BrowserLoginTests` run prints its `list-clients` line]. Two iPhones of one user would share a name; a simulator uses the simulator device's name.
- **Which URLs.** The second field, and only `https://` followed by at least one character, with no whitespace or control character (the desktop's `^https://%S+$`).
- **Which ports.** The third field must match `^[0-9,]*$`; empty entries, ports outside 1–65535 and repeats are dropped. When the field is absent or lists no usable port, the core looks for a loopback redirect, as the desktop does: the first `redirect_uri=http://127.0.0.1:PORT` or `redirect_uri=http://localhost:PORT` after one round of percent-decoding, PORT 1–65535. Snowflake's SAML URL and Pulumi's `cli-login` URL have no `redirect_uri`, so their logins need the listed ports. The request carries the resulting list (`callback_ports`), possibly empty.
- **Compatibility: the parser is lenient and silent.** The sender on a host goes live when it is committed there; iWez changes only when the app is reinstalled. So every value that is not exactly `<this client's hostname>\t<https URL>`, optionally followed by `\t<ports>`, is ignored with no warning, banner or log line: a value with no tab (a bare URL from an older sender; the desktop opens those), a ports field with anything but digits and commas, a fourth field, any other shape, and a non-https URL. A change to the format updates the receivers first (the desktop's `wezterm.lua`, then iWez) and the browser-helper script last.
- **Delivery.** `Event::OpenUrl` → `HostObserver::on_open_url(OpenUrlRequest)`, in order with the host's other events. The outbox keeps a ring of 8; the Swift sink, the `HostActor` queue and `BrowserLoginStore` keep only the newest request (the user ran the program again).
- **The login sheet: `ASWebAuthenticationSession`, not Safari.** Handing the URL to Safari would take iWez to the background, where the background close (§4.5, §6.4) closes every connection after 10 s and iOS then suspends the app, loopback listener and all. The sheet keeps iWez in the foreground. It is not ephemeral, so it shares Safari's cookies: a signed-in identity-provider session or an authenticator app keeps working. iOS asks each time whether iWez may use the URL's site to sign in. Its callback scheme `iwez-login-done` is one nothing redirects to: the login finishes on the host, and `BrowserLoginController` closes the sheet itself once the redirect was served.
  - One login at a time. A newer request closes the login on screen (stopping its forward) and then shows its own; a request older than 5 minutes is dropped, since its program has stopped waiting (the CLI login this was built for waits 5 minutes), and so is one with no usable https URL: neither touches the login on screen. A scene shows a waiting request only while it is active and the app lock shows its content (§6.3); in Stage Manager the first such scene takes it.
- **The loopback forward: one `direct-tcpip` channel per connection.** While the sheet of a request with callback ports is up, `MuxHost::forward_loopback` listens on both of the device's loopback addresses (`127.0.0.1` and `::1`, since a listed port comes with no host and a browser may resolve `localhost` to either) on every port. Each accepted connection gets its own `direct-tcpip` channel to `localhost` on the port it came in on, on the host (`channel_open_direct_tcpip`), on the host's existing SSH connection (§6.2), as the desktop's `ssh -L PORT:…:PORT` does; the host's sshd resolves `localhost` and tries each of its addresses. It sends no PDU (§4.3), so the PDU trace does not see it.
  - **A port taken on the device** (an address still in use after the 1 s bind retry below) is skipped whole, both addresses, so the browser never reaches another program on the device through the forward's other address; the other ports still listen, and the forward fails only when nothing could be bound.
  - **Served** means a response from the host ended after at least one byte, or was still flowing 2 s after its first byte (a kept-alive connection). The core reports it once; the controller then closes the sheet and stops the forward.
  - **Limits:** the forward ends when the app stops it (the sheet closed, however it closed), as soon as its host is dropped (the record removed or replaced; `HostInner` holds a channel whose closing the forward watches), and at the latest after 5 minutes (the desktop forward's lifetime). Then it stops listening and closes its connections. When it ends on its own, the controller closes the sheet, since the login can no longer finish; when it never listens (every port is taken on the device), the sheet stays, as the desktop opens the URL even when its forward fails.
  - **Known limits, shared with the desktop's script:** in the `redirect_uri` fallback, `redirect_uri=` matches as a substring (so a `post_logout_redirect_uri=` would match too), and an `http://[::1]:PORT` redirect is not recognized. The 5 minutes are measured on a clock that may not run while the device sleeps [INFERENCE]; the app is in the background then anyway.
  - An accepted connection waits up to 15 s for a live SSH connection (the host reconnecting after the app came back from an authenticator app); a stopped forward's port is re-bound for up to 1 s, so a replacing login gets the same port; after an `accept` error it listens again (iOS may take away a suspended app's listening sockets [INFERENCE]).
  - **Host requirement:** sshd must allow TCP forwarding to the loopback (`AllowTcpForwarding yes`, `PermitOpen any` or the port). The devbox does for the iPhone's Tailscale address. A refused channel closes the browser's connection, and the sheet stays open.
  - **Why the listener is in the core, not an `NWListener`** (the plan named Network.framework): both are sockets in the app's process bound to the loopback, and both accept exactly while the process runs, so the device behaves the same. In the core the whole path is one piece of Rust: it is tested against an in-process sshd (`crates/iwez-core/tests/loopback_forward.rs`) and run by the macOS harness against a real OpenSSH (`iwez-core-cli forward`). An `NWListener` would need a streaming byte API across UniFFI (inbound data callbacks, writes, half-close, flow control) for each connection, with no device-side gain.
- **Lifecycle while the sheet is up.** The scene is at most `.foregroundInactive` while the sheet or its consent alert shows. `LifecycleController` acts only on `sceneDidEnterBackground` and counts an inactive scene as in the foreground; the app lock acts only on `.background` and `.active` (§6.4). So neither restores phone-sized panes (§10.6) nor closes connections. Leaving for another app (an authenticator app) is a background period like any other; on return the host reconnects, and the forward's next connection uses the new SSH connection.
  - **Verified so far:** in the simulator, the forward accepted the redirect while the consent alert kept the scene inactive, and the sheet closed with `reason=served`. The simulator shares the Mac's process model and network stack, so the device run (`BrowserLoginTests`, §12.2) and a real CLI login on the iPhone remain the device evidence.
- **Security.**
  - Only `https://` URLs, and only when the user var names this device exactly; the empty name is the desktop's.
  - The forward reaches only `localhost` on the host whose pane asked, and only the listed ports or the port the URL named; the device side listens on its own loopback, so only processes on the device reach it.
  - It runs only while a login sheet the user can see is up, and at most 5 minutes; the system's consent alert names the site before the page loads.
  - Remaining exposure, the same as on the desktop (which also opens for an empty name): `iWez (iPhone)` is easy to guess, so output in any pane (`cat` of a hostile file) can open an https page in a sheet on the phone. If the value lists ports or its URL names a loopback redirect, those ports on the host's loopback are reachable from the page while the sheet is up. The user sees the consent alert and the page, and can cancel either.
- **Logs.** The app logs `open-url` (the URL's host, never the whole URL), `forward-start` and `browser-login …` lines; the core logs `forward listening|connection|served|ended` lines with byte counts on `on_ssh_event`, never the forwarded bytes.

---

## 5. `PaneFrame` and events (`iwez-proto`)

`PaneFrame` is the packed form of a pane's rows. Today it crosses from Rust to Swift in-process; in a relay it crosses SSH (§11).

- **Milestone M0 shipped v2; v3 adds inline image placements (§5.1).** A v3 row without images is byte-identical to its v2 form, so the v2 golden vectors stay valid except the reserved-row-bits case. Regenerate the golden vectors whenever the layout changes.

| Part | v3 layout (little-endian) |
|---|---|
| Header | `pane:u64 seq:u32 flags:u8 cols:u16 rows:u16 top:i64 cursor_x:u16 cursor_row:i64 cursor_visible:u8 cursor_shape:u8 mode_bits:u8 layout_epoch:u32 scrollback_top:i64 input_serial:u64 n_inval:u16 {start:i64,end:i64}×n_inval n_rows:u16` |
| `flags` | `FULL` (rows cover the whole viewport and replace it; cached rows below the viewport are dropped, cached rows above it stay valid unless invalidated), `TEXT_ONLY` (thumbnails; rows omit `n_runs`, runs and images, as in v1), `SCROLLBACK` (a reply to a scrollback request) |
| `mode_bits` | `MOUSE_GRABBED`, `REVERSE_VIDEO`. The codec does **not** expose alternate-screen state (upstream's own client hard-codes it to false, `clientpane.rs:548-551`). |
| `layout_epoch` | Bumps when `cols` or the number of viewport rows change, or when `physical_top`/`scrollback_top` jump discontinuously. It drops every cached row of the pane. There is no `ALT_SCREEN` bit: the §12.3 spike (M3) found no reliable way to infer the alternate screen from what the codec delivers (a pane that never scrolled looks the same on both screens), and leaving the alternate screen already repaints every viewport row. |
| Row | `row:i64 (StableRowIndex) row_bits:u8 text_len:u32 text[utf8, trailing plain blanks trimmed] n_runs:u16 run×n_runs [n_images:u16 image×n_images if IMAGES]`. `row_bits`: bit0 `WRAPPED`, bit1 `DOUBLE_WIDTH`, bit2 `DOUBLE_HEIGHT_TOP`, bit3 `DOUBLE_HEIGHT_BOTTOM`, bit4 `IMAGES` (never in a `TEXT_ONLY` frame; `n_images` ≥ 1); the rest are reserved and must be 0. |
| Run | `bytes:u16 cols:u16 fg:u32 bg:u32 ul_color:u32 attrs:u16 link:u16`. If `attrs & CLUSTERS`: `n:u16 cluster_bytes:u8×n`, one byte length per cell, so Swift never segments graphemes itself. |
| Image | `col:u16 cols:u16 z:i32 image:u64 quad:f32×4 tex:f32×4` (48 bytes; `cols` ≥ 1, every float finite): an image placement, §5.1. |
| Colors | `0` = default, `0x01_0000ii` = palette index, `0x02_rrggbb` = truecolor. Resolved in Swift against the pane's `palette` event, so a palette change or a local theme costs O(1). |
| `attrs` | bold, dim, italic, underline style (3 bits: none, single, double, curly, dotted, dashed), reverse, strike, invisible, overline, blink (2 bits), `WIDE`, `CLUSTERS` |
| Links | A `links{id → url}` side table sent before first use. Semantic zones come later. |

- **Palette before the first FULL frame.** Every subscription's FULL frame is preceded by its `palette` event on the same ordered stream (§4.4).
- **Golden vectors.** `make golden` runs `cargo run -p iwez-proto --bin iwez-golden -- ios/Tests/Golden`, and XCTest decodes the output.

### 5.1 Inline images (kitty, iTerm2, sixel)
Programs draw images with the kitty graphics protocol (`kitten icat`), iTerm2's OSC 1337 (`imgcat`, `wezterm imgcat`) or sixel. The mux decodes all three into per-cell image slices, as WezTerm's GUI draws them; iWez shows them the same way and has no code for particular programs (§1.4).
- **What the mux sends.** `GetLines` replies and render pushes carry, per line, each cell's image references: texture coordinates into the image, z-index, pixel paddings and the image's SHA-256 (`SerializedImageCell`). The pixels come only from `GetImageCell{pane, line, cell, hash}`, a read PDU (§4.3).
  - The kitty protocol is decoded only with `enable_kitty_graphics`; WezTerm at the pinned revision and at the Linux host's (`8e4f87f7`) defaults it to true. A config that turns it off leaves `kitten icat` with no images, which iWez cannot change.
  - A pane with no pixel size (no GUI ever sized it, the default `PtySize`) refuses images: WezTerm needs the cell's pixel size to slice them.
- **Placements (`iwez-mux` `images.rs`).** Each row's image cells become `Image` placements (§5 table): neighbouring cells that continue the same slice of one image (same image, z and vertical texture range, left padding, contiguous texture x, no right padding before the last) merge into one span, so a full-width image costs one placement per row. `quad` is the drawn rectangle in cell units relative to the span's first cell: the paddings, measured in the mux's cell pixels (`pixel_width / cols`, `pixel_height / viewport_rows`; left out when the pane reports no pixel size), offset and shrink it as `populate_image_quad` does in WezTerm's GUI. Placements are sorted by z, so those under the text (`z < 0`) come first; WezTerm draws `z < 0` after the cell backgrounds and before the glyphs, and the rest after the glyphs. Row hashes include the placements, so a row whose only change is an image is resent. Thumbnails (`TEXT_ONLY`) carry none.
- **Image ids.** A placement names its image by the first 8 bytes (little-endian) of the SHA-256 WezTerm keys the image data by, so an id names the same image on every host and in every session, and one cache keyed by id serves them all.
  - **Known gap: kitty images that change after they are placed.** WezTerm takes that hash once, when the image is created. A kitty animation sent frame by frame (`kitten icat` of an animated GIF: frame 0 with `a=T`, each later frame with `a=f`) gains and edits frames under the same hash and the same cells, with no new push, so the app keeps whatever frames the mux held when it fetched (often the first). WezTerm's own mux client has the same limit: it caches image data by that hash too (`hydrate_lines`).
- **Fetching is pulled by the app.** `MuxHost::request_image(pane, id)` asks for an id the app needs and lacks; the core answers with `HostObserver::on_image(pane, PaneImage)`, in order with the host's other events. The core remembers, per client and across sessions, the cell that last showed each id (at most 4096 ids, least recently seen forgotten first); a request for an id no encoded row showed yet waits until one does (at most 256 waiting, oldest dropped). At most two `GetImageCell`s are in flight per session, and a request made while the same image is being fetched is answered by that fetch. Requests and replies can be lost (a reconnect, a full queue, the outbox's ring of 4 undelivered images), so the app asks again while it still needs an image.
- **Refused ids.** An id whose data can never be sent (too large, pixels that do not match their size, or a reply that does not decode) is refused for the client's lifetime (the newest 1024): later requests are answered `Unavailable` at once, without a fetch, since the same id always brings the same data.
- **The reply is decoded through mirror types** (`frames.rs` `ImageCellReply`), field for field like `GetImageCellResponse`/`ImageData`/`ImageDataType`, as `RenderHead` mirrors a push. WezTerm's own types deserialize an `EncodedLease` (how the mux keeps most iTerm2 images: the file bytes swapped out to its blob store) into a process-wide blob store that only a WezTerm process sets up, so through them most `imgcat` replies would fail to decode. The layout is the same at the pinned revision, at the Linux host's and at the Mac's (`cef582c7`).
  - **Bounded while decoding.** A file or frame over 128 MiB fails the decode before its bytes are read; an animation keeps frames only up to 128 MiB together and drops the rest one at a time. WezTerm caps each image frame at 100 MB of pixels but not an animation's total, so a reply can exceed the reader's 256 MiB frame limit: such a `GetImageCellResponse` is discarded as its bytes arrive (never buffered) and its request fails, where any other frame that long ends the session as a corrupt length. After a large reply the reader's buffer shrinks back.
- **What the app receives (`PaneImageContent`).** `Rgba{width, height, frames}`: straight-alpha sRGB RGBA8 frames with durations (sixel and kitty images, which the mux decodes; animations as frames). `Encoded{bytes}`: the image file as sent (iTerm2 images, PNG/JPEG/GIF/WebP), which the app decodes. `Unavailable{reason}`: the mux no longer holds it (the row changed or left the scrollback), or it is refused: a side over 16384, or more than 128 MiB of file or frames (an animation whose frames pass 128 MiB is sent as its first frame).
- **Liveness.** An image reply queued ahead of a `Pong` can take longer than the 10 s Ping timeout on a slow link; while a `GetImageCell` is in flight, bytes still arriving restart the Ping deadline like a liveness hold (§4.6).
- **In the app.** `HostEventForwarder.onImage` yields `.image(pane:image:)` into the host's ordered stream (the sink keeps a few undelivered images, counting drops like its other drops); `HostActor` hands it to the pane's feed consumer only (no replay: images are large, and a renderer asks again), and `TerminalPaneFeed` passes it to the app's one `TerminalImageCache` (owned by `TerminalSnapshotRegistry`; ids are content-derived, so one cache serves every host and pane).
  - **Cache (`IWezRender` `TerminalImageCache`).** Decodes off the main thread, at most two images at a time (the rest wait in arrival order): `Rgba` frames as sent, `Encoded` files with ImageIO, every frame of an animated GIF, APNG or WebP with its delay (under 20 ms, including 0, shows 100 ms as in browsers; an `Rgba` frame of 0 ms shows 100 ms). Frames are scaled to at most 4096 px per side and kept as premultiplied sRGB-encoded `rgba8Unorm` textures with mipmaps. Bytes that do not decode make the id undecodable for good; frames that decode but get no bitmap or texture count as unavailable (asked for again after 60 s). Memory is bounded by 128 MiB of textures: the least recently drawn images go first, never the image just loaded or one the latest frame of a registered renderer placed (drawing is on demand, so a still screen does not redraw what it shows); when the shown images alone pass the budget they all stay rather than panes evicting each other's. A dropped image is asked for again when drawn. Bookkeeping of old requests, old unavailable reports and all but the newest 1024 undecodable ids is pruned.
  - **Requests.** A renderer that draws a placement whose image the cache lacks reports the id with its pane's `request` closure (`HostActor.requestImage` → `MuxHost.request_image`); the cache asks once, again after 10 s while still needed, and after 60 s for one the host reported unavailable. When an image arrives, every renderer that lacked it draws again.
  - **Drawing (`MetalAtlasRenderer`).** A built row keeps its placements as quads (through the row's transform, like its other quads); the texture is looked up by id when a frame is encoded, so eviction or rebuilt rows never leave a stale one. A frame whose shown rows place images draws in layers: every row's backgrounds, the `z < 0` placements, every row's glyphs and decorations, the `z ≥ 0` placements, then the cursor (frames without images keep one draw per row). Image quads are clipped to the drawn region, not to their row: a padded placement reaches into the next row, as in WezTerm's GUI, so the rows just above and below the region draw their placements too. An animation shows the frame at `(now − first drawn) mod total duration` and schedules a frame at its next change, like a blink toggle. `.blocks` thumbnails draw no images. Known gap: on a double-height (DECDHL) row an image is not cut to the row's half.
- **Verified** against a throwaway mux (WezTerm `cef582c7`) with `iwez-mux-host` and `iwez-core-cli run` (over a throwaway sshd), which ask for every image a frame places: `wezterm imgcat` of a PNG and of an animated GIF arrive as `Encoded` (EncodedLease on the mux), a kitty PNG and a sixel as `Rgba`, all through read PDUs only (`scripts/pdu-trace-check.sh`). The app in an iPad simulator, connected to the same throwaway, drew all four in place, the GIF animating.

---

## 6. Phone app (Swift)

### 6.1 Modules

| Module | Contents |
|---|---|
| `IWezCore.xcframework` + `IWezCoreSwift` (Swift 5 mode) | The Rust core and its generated bindings |
| `IWezModel` (Swift 6) | One actor per host, fed by one ordered stream. `@MainActor @Observable` stores for hosts, the model, pane activity, alerts, ingest, and the snapshot cache |
| `IWezRender` | The `PaneFrame` decoder; `PaneRowStore` keyed by `(stable_row, layout_epoch)`; `MetalAtlasRenderer`, the one renderer (§10.6); `TerminalImageCache`, the inline images (§5.1); `CustomGlyphs` (box, block, braille and powerline glyphs as `CGPath`s, from WezTerm's MIT-licensed `customglyph.rs`) |
| `IWezInput` | `UIKey` → key names + modifiers; the key-input view (`UIKeyInput`, later `UITextInput`); the accessory bar; the client keymap |
| `IWezUI` | SwiftUI: Board, Terminal, Palette, Composer, Actions, Saved commands, Host setup, Settings, Debug (PDU trace, ingest meter, versions) |

### 6.2 Concurrency and scenes
- **Connections.** One SSH connection per host, owned by the Rust core and shared by every scene (iPad Stage Manager windows). Each extra connection would cost the host (F10).
- **Drawing.** Rows are rasterized on a background queue and assigned to layers on the main thread. `CADisplayLink` runs only while something is animating or dirty.

### 6.3 Keys and hosts
- **Device key.** The first run creates a Secure Enclave P-256 key with `SecAccessControl` `.privateKeyUsage` only, so the key itself never prompts.
  - Face ID (`LAContext.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics)`) gates the *app* at unlock and after N minutes in the background. This is app policy.
  - The alternative, `.privateKeyUsage | .userPresence` with a reuse window of 300 s or less, would prompt on any reconnect more than 5 min after unlock. Not recommended (U12).
- **Public key.** Host setup shows `ecdsa-sha2-nistp256 AAAA… iwez@<device>` with Copy, Share and QR buttons: 2 devices × 2 hosts = 4 `authorized_keys` lines. OpenSSH accepts this key type by default.
- **Simulator.** `SecureEnclave.isAvailable` is false there [INFERENCE], so the app creates a software P-256 key in the Keychain, labelled "dev key". Only a throwaway sshd's `authorized_keys` lists it.
- **Host record:**
  - alias;
  - SSH host (MagicDNS name plus LAN fallback), SSH port (default 22), user, pinned host-key fingerprint;
  - **mux socket path**;
  - exec fallback command;
  - workspace prefix (optional; hidden in names and added to new workspace names, e.g. `devhost:`, §7.1);
  - places program (optional; §7.12).
- **Host records sync through iCloud** key-value storage (`HostRecordCloudSync`), one value holding the whole list; the last device to write it wins.
  - Nothing leaves a device until Settings → iCloud → "Upload this device's hosts to iCloud" (asks first). Every other device then replaces its hosts with that list; from then on every local change uploads and every download replaces.
  - Runs launched with any `-iwez.` option (agent runs, UI tests) do not sync, so an agent run never replaces the user's hosts elsewhere. A normal launch adopts iCloud's list before anything connects, so a list an agent run left behind never uploads.
  - The device key does not sync (it cannot leave the Secure Enclave): each device's public key still goes on every host.
- **Info.plist:**
  - a scene manifest (multiple scenes) and `UILaunchScreen`;
  - `NSLocalNetworkUsageDescription` and `NSFaceIDUsageDescription`;
  - `CADisableMinimumFrameDurationOnPhone = YES`;
  - Entitlement: `com.apple.developer.ubiquity-kvstore-identifier` (iCloud key-value storage; needs the paid team, U1).

### 6.4 Lifecycle
See §4.6. The snapshot is saved on `sceneDidEnterBackground` inside `beginBackgroundTask`. Sessions close within the grace period. A login sheet (§4.9) leaves the scene at most `.foregroundInactive`, which counts as the foreground here.

### 6.5 Renderer (staged; D3)
- **Grid rules.** Server column positions are authoritative, and the cell advance snaps to device pixels. Fallback glyphs (⏺ ⎿ ✻, braille) are clamped into their cell.
- **Font:** SF Mono → bundled "Symbols Nerd Font Mono" → `CTFontCreateForString`.
- **Milestone M1, CoreText:**
  - Dirty rows (plus some overscan) are drawn off the main thread into `CGImage`s on recycled row layers.
  - Pinch and fit-width scale a container, then redraw once when the gesture ends.
  - The cursor has its own layer.
- **Later, a Metal glyph-atlas renderer.** A Swift/Metal renderer draws glyphs from a glyph atlas (a texture of pre-rendered glyphs) that CoreText rasterizes: R8 for text, BGRA for emoji. Each row has its own instance buffer; scrolling or zooming changes a single shader uniform.
- **Switch to Metal when any of these holds, measured on the device:**
  1. 120 Hz scrolling hitches on the iPad Pro (Instruments hitch ratio; set the threshold at the first measurement);
  2. a full CoreText redraw at 160×55 on the iPad takes more than 4 ms (p95);
  3. more than ~20 legible (non-block) live thumbnails are needed at once.

  Block-mode mini-renders (milestone M2) stay on CoreText.

### 6.6 Input
- **Arming.** Input is armed for the focused pane while either:
  - the soft keyboard or the accessory bar is up; the ⌨︎ button in the header raises the accessory bar without the keyboard; or
  - a hardware keyboard is attached and the terminal is focused, on iPhone or iPad. The first key press arms input and is itself sent.

  An "⌨︎ typing into mac › app › tests" chip shows the target.
- **Disarming.** Input disarms, and the `InputGrant` is dropped, when:
  - no arming condition holds any longer: the soft keyboard and the accessory bar are both dismissed, and no hardware keyboard is attached with the terminal focused;
  - the focused pane changes; or
  - the scene goes to the background.

  Browsing sends only reads.
- **Key row.** A row of keys you configure (default `[1] [2] [3] [⏎] [esc] [⇧tab] [✎]`, §7.5). By default it shows above the bottom navigation bar on every pane, even while input is off; Settings can limit it to while you are typing. It is shown only when:
  - the app is in the foreground and the device is unlocked; and
  - the pane has been on screen for at least 0.5 s.

  A tap takes a **one-shot grant**: it **sends that one key** and drops the grant immediately, unless the keyboard or accessory bar is already up. Keys ignore taps that start within 0.3 s of a scroll or page gesture, so a swipe never sends a key.
- **Soft keyboard mapping** (`UIKeyInput.insertText`):

  | Input | Sent as |
  |---|---|
  | `"\n"` | key `Enter` |
  | exactly one Unicode scalar | `SendKeyDown`, which honours the pane's kitty/CSI-u/DECCKM modes |
  | anything longer (emoji sequences, predictions, dictation) | `SendPaste` |
  | `deleteBackward` | `Backspace` |

  The key-input view sets `autocorrectionType = .no`, `autocapitalizationType = .none`, `smartQuotesType = .no`, `smartDashesType = .no`, `smartInsertDeleteType = .no` and `spellCheckingType = .no`.
- **Composer.** "Send" = `SendPaste(text)` then `SendKeyDown(Enter)`. "Insert" = `SendPaste` only. Drafts are kept per pane.
- **Hardware keyboard.** Keys are sent with `SendKeyDown`; Option acts as Meta.
- **Custom key mappings.** Settings can map a key chord to raw bytes sent with `WriteToPane`, for example Shift+Enter → `\x1b\r` or Alt+←/→ → `ESC b`/`ESC f`, as a desktop `wezterm.lua` can map them. None are set by default.
- **Paste** (not composer sends) asks for confirmation when it is longer than 5 lines or 2 KB.

---

## 7. UX specification
The UX research behind this section surveyed Termius, Blink and Moshi. Where that research disagreed with this section (Watch/Type/Drive modes, 2-finger tab swipe, pinch-to-overview, iPad splits in milestone M1), **this section wins**.

### 7.1 Names

| Raw | Shown |
|---|---|
| A workspace starting with the host's workspace prefix (e.g. `devhost:iWez` with prefix `devhost:`) | `iWez` (host shown separately) |
| Any other workspace, including `default` | verbatim |
| A tab with a title | the title |
| An untitled tab | the last folder of its active pane's working directory (`…/worktrees/relay` → `relay`, `…/master` → `master`); else the pane title |
| A pane | its title, verbatim (e.g. `π ⠹ Fix flaky test…`) |

- **Order:** `default` first, then alphabetical. Tabs keep the desktop's tab order; panes run top-to-bottom, then left-to-right.
- **Identity** is (host, server `pane_id`).

### 7.2 Screens
1. **Board** (the home screen; the sidebar on iPad):
   - host sections with a state chip: `● live`, `◌ connecting`, `⚠ offline · 12 m (reason)`, or `⚠ codec 46 ≠ 45`;
   - workspace rows with their tabs, each pane's title, and activity marks (§7.8).
2. **Terminal:**
   - a header capsule: `host · workspace › tab`, pane dots grouped by tab, the ⌨︎ button, and the input chip;
   - the content area;
   - the key row;
   - the bottom navigation bar;
   - the accessory bar, while input is armed.
3. **Jump palette** (Cmd+K or Cmd+Shift+W, or a tap on the bottom bar): fuzzy search over workspaces, tabs and panes across all hosts, plus the places and create commands of hosts that have a places program; most recently viewed first (§7.12).
4. **Actions** (§7.10), **saved commands** (§7.11), **composer**, **paste confirmation**, **host setup** (key, fingerprint, socket path, workspace prefix, image upload directory, places program, "test connection"), **Settings** (key row, key mappings), and **Debug** (PDU trace, ingest meter, versions).

### 7.3 Navigation (D7)
The pane sequence is **tab-major**: a workspace's panes in order, tab by tab.

- **Bottom navigation bar** (Safari-style, in thumb reach):
  - A horizontal swipe moves to the next or previous pane in that sequence, with a haptic that is stronger when it crosses a tab boundary.
  - A tap opens the palette.
  - From milestone M2, a long-press opens the workspace overview.
  - The bar collapses while the keyboard is up. The header's pane dots then become tappable (jump to that pane), and Cmd+Opt+←/→ pages. **The header swipe always switches workspaces.**
- **Paging recognizers:**
  - axis-locked, with speed above 400 pt/s or travel over 35 % of the width;
  - outside a 20 pt dead zone at the left edge;
  - a long-press beats a flick;
  - direct touches only.

  Tune on a device (§12.2).
- **Neighbour prefetch.** The ±1 neighbours in the sequence stay subscribed at `lod=full, max_hz≈2`, so a page never waits on a fetch.
- **Content gestures:**

  | Gesture | Action |
  |---|---|
  | 1-finger vertical | Local scrollback via `GetLines`. Wheel events to the pane come later, and only when input is armed and the pane has `MOUSE_GRABBED`. |
  | 1-finger horizontal | Pans when zoomed; **pages only in fit-width** |
  | 2 fingers | Always a local pan/scroll |
  | Pinch | Visual zoom only |
  | Double-tap | Toggle fit-width / 1:1 with follow-cursor |
  | Long-press | Selection (milestone M1: a "copy visible / last N lines" sheet; M2: native handles) |

- **Deferred behind an on-device prototype:** a 2-finger tab swipe and pinch-to-overview.
- **System conflicts:**
  - Disable `interactiveContentPopGestureRecognizer` on the terminal, but keep the left-edge swipe back to the Board.
  - Keep 24 pt clear of the top and bottom edges.
  - While the accessory bar is docked at the bottom with the keyboard hidden, the terminal's view controller returns `[.bottom]` from `preferredScreenEdgesDeferringSystemGestures`. In SwiftUI, surface it through the root controller's `childForScreenEdgesDeferringSystemGestures` and call `setNeedsUpdateOfScreenEdgesDeferringSystemGestures()` on change.
  - The key-input responder overrides `editingInteractionConfiguration` to return `.none`.
- **iPad:** no content swipes. Use the sidebar, the tab strip, Cmd shortcuts and pointer clicks. Trackpad scrolling only pans or scrolls.

### 7.4 Defaults per device
The arithmetic uses an SF Mono advance of ≈ 0.6 em.

| Device and orientation | Default | Why |
|---|---|---|
| iPhone portrait | 1:1 at 11 pt or larger, bottom-left, follow-cursor | Prompts and input lines usually sit there. Fit-width of 149 columns is ≈4.5 pt, a glance only. |
| iPhone landscape, 149-col panes | fit-width (≈8.4 pt) | |
| iPhone landscape, 299-col panes | 1:1 at 11 pt or larger with follow-cursor | Fit-width would be ≈4.2 pt. |
| iPad | fit-width | If that falls below 7 pt, hide the sidebar while the terminal is shown, or use 1:1. A 299-column pane is ≈7.7 pt full-screen on the 13″ iPad Pro, but ≈5.9 pt beside a sidebar. |

### 7.5 Accessory bar and key row (milestone M1)
- **Accessory bar:** `[esc] [ctrl] [alt] [tab] [←][↓][↑][→] [⇧⏎] [|] [~] [/] [-]`, then scrollable: `[paste] [pgup] [pgdn] [home] [end] [^C] [✎]`.
  - Modifiers: tap once for a one-shot, double-tap to lock.
  - `[paste]` shows the system edit menu at the key; its Paste pastes as Cmd+V does (§6.6): the text, or with no text an image (§10.5). Because that Paste is the system's own, iOS does not ask "Allow Paste?", as it would each time for a key that read `UIPasteboard` itself. The menu shows nothing while the pasteboard holds neither. (A `UIPasteControl` key would paste in one tap, but under XCUITest taps in the iPhone simulator it never called its target, wherever it was placed, so it could not be verified and is not used.) With the D-pad (milestone M2) the key comes right after `[✥]`, so both show without scrolling.
  - The bar is hidden when a hardware keyboard is attached.
- **Key row:** default `[1] [2] [3] [⏎] [esc] [⇧tab] [✎]`. In Settings you choose its keys, and whether it shows on every pane (the default) or only while you type. Tap behaviour is in §6.6.
- **Milestone M2:** a D-pad key, swipe-up alternates, accessory bar customization.

### 7.6 Hardware keyboard
Every key goes to the pane, except Cmd shortcuts, which are app commands.

| Action | Keys |
|---|---|
| Palette | Cmd+K |
| Workspaces | Cmd+Shift+W |
| Default workspace | Cmd+Shift+Y |
| Previous/next tab | Cmd+Shift+[ / ] |
| Last viewed tab | Cmd+Shift+T |
| Tab N | Cmd+1…9 |
| Previous/next pane | Cmd+Opt+← / → |
| Composer | Cmd+Shift+Return |
| Font size | Cmd+= / Cmd+- / Cmd+0 |
| Copy / Paste | Cmd+C / Cmd+V |
| Back to the Board | Cmd+Shift+B |
| New tab | Cmd+T |
| Split right / down | Cmd+D / Cmd+Shift+D |
| Close pane (asks first) | Cmd+W |

All shortcuts are `UIKeyCommand`s with a `discoverabilityTitle`, inserted into the main menu through `buildMenu(with:)` (SwiftUI `.commands`). They therefore appear in the iPadOS menu bar and in the overlay shown while Cmd is held.

### 7.7 iPad
- **Milestone M1:** a `NavigationSplitView` with the Board as the sidebar and the focused pane full-bleed in the detail area.
  - The tab strip shows per-tab pane dots, or a split minimap. Tapping one shows that pane, **locally only** (never `SetFocusedPane`).
- **Milestone M2:**
  - Real splits at 7 pt or larger with the sidebar auto-hidden (`columnVisibility = .detailOnly`); otherwise the focused pane plus a split minimap.
  - Multi-window: one window per workspace, all sharing one connection per host, with one input lock per pane.
- Layout follows the window's size class, because iOS 27 windows resize continuously.

### 7.8 Activity
- **Marks** come from §4.7: 🔔 bell, notification text, progress, and • new output. They roll up from pane to tab to workspace to host.
- **Spinners and progress** animate locally (`symbolEffect`), not by relayout.
- **Banner:** a notification from a pane you are not viewing shows as an in-app banner while the app is open; tap it to jump there.
- **Closed app:** nothing is delivered (§1.1).

### 7.9 Wireframes
- **Board:** hosts, their workspaces and tabs, each pane's title verbatim, and its marks.
  ```
  ┌─────────────────────────────────────┐
  │ iWez                         ⌕   ⚙︎  │
  │ devhost ● live ──────────────────── │
  │  iWez                          +    │
  │   master      π ⠹ Fix codec gate  • │
  │   relay  ⊞2   ~/…/worktrees/relay 🔔 │
  │  default                            │
  │   htop                              │
  │ mac   ○ not set up                  │
  └─────────────────────────────────────┘
  ```
  `⊞2` marks a split tab with two panes; `+` opens the new-tab and new-workspace actions.
- **Terminal:** the layout in §7.2, with the ⌨︎ button and input chip arming input; gestures follow §7.3; the accessory bar follows §7.5; the iPad in milestone M1 shows the focused pane full-bleed.

### 7.10 Actions (milestone M1)
**Rule:** looking around never changes what the desktop shows, except a pane you stay on while "Resize to phone automatically" is on (§10.6, U11). An action does exactly what the matching `wezterm cli` command does, so the desktop sees its effect. Destructive actions ask first.

| Action | Where | Sends (same as) | What the desktop sees |
|---|---|---|---|
| New tab | `+` on a workspace, the tab strip, Cmd+T | `SpawnV2` into that workspace's window, in the current pane's directory (`wezterm cli spawn --window-id … --cwd …`) | a new tab in that window |
| New workspace | `+` on a host | `SpawnV2` with a new window, a workspace name and a directory you pick (`wezterm cli spawn --new-window --workspace … --cwd …`) | a new workspace, shown when the desktop switches to it [INFERENCE] |
| Split right or down | pane menu, Cmd+D / Cmd+Shift+D | `SplitPane` (`wezterm cli split-pane`) | the tab splits and the existing pane shrinks. That is a resize: some programs redraw or duplicate their scrollback (E6). |
| Close pane | pane menu, Cmd+W; asks first | `KillPane` (`wezterm cli kill-pane`) | the pane and its program close |
| Close tab | tab menu; asks first | `KillPane` for each pane in the tab | the tab closes |
| Rename tab | tab menu | `TabTitleChanged` (`wezterm cli set-tab-title`) | the new title |
| Rename workspace | workspace menu | `RenameWorkspace` (`wezterm cli rename-workspace`) | the new name |
| Show on desktop | pane menu | `SetFocusedPane` (`wezterm cli activate-pane`), on its own short-lived session (§4.3) | the desktop jumps to that pane's tab |

- **Size.** `SpawnV2` carries a terminal size. `wezterm cli spawn` sends the initial size from the host's `wezterm.lua`, which the phone cannot read. The app sends the size of the target window's active tab; for a new window, the size of the largest tab on that host (the desktop's full-window size). It never sends the phone's own screen size. The desktop resizes a tab to its window when it shows it.
- **Directory.** "The current pane's directory" is its `working_dir` from `ListPanes`. The new-workspace sheet lists the directories of the host's open panes and accepts any path.
- **Workspace prefix.** A host's prefix (§6.3) is added to new workspace names.
- **"Show on desktop" leaves no trace.** It runs on its own short-lived session (§4.3), so the phone never becomes the default target for `wezterm cli` commands run outside a pane.
- **Allowlist:** one `ActionGrant` per message (§4.3).
- **The desktop does not switch to what an action creates** (§12.3, milestone M1): a new tab joins the end of the window's tab bar while the GUI keeps showing its current tab, and a new workspace shows only when you switch to it.

### 7.11 Saved commands (milestone M2)
Text you define, with `{placeholders}` the app asks for, sent to the pane you are viewing as a paste followed by Enter. For example, `git worktree add ../{name} && cd ../{name}`. The app does not interpret them. A places program's create commands (§7.12) follow the same template rules.

### 7.12 Palette order and places
**Order.** The palette lists what you were last looking at first, on every host, places program or not.
- **Visits.** Each pane a screen shows (`HostActor.show`, the focused one as the most recent) is recorded as a visit to the pane, to its tab (by the shown name, §7.1) and to its workspace (by the raw name). Visits are kept on the device, the newest 500, and survive a relaunch. Pane ids are unique only within one mux, so a pane's visit is dropped when the pane closes, all of a host's pane visits when its mux restarts (§4.7), and, at a run's first model of a host, those of panes the model does not list. Tab and workspace visits, keyed by name, stay.
- **Empty query.** Each section (Panes, Tabs, Workspaces, then New) lists the most recently visited first; rows never visited follow in display order, live rows before places with no tab. The pane, tab and workspace on display come last, so the first row is where you were before. A workspace or tab row opens its most recently visited pane, else its first.
- **Typing** ranks by match score; equal scores keep the empty-query order.
- **Return** in the search field opens the first row of the first section that has one.
- **Last viewed tab** (Cmd+Shift+T): the most recently visited pane that is not in the displayed tab, so two presses go back and forth between two tabs. It only goes to live panes; it never spawns.

**Places.** The mux knows only what is open. A host's *places program* lists what can be opened there: a workspace, a tab title and a directory per place, plus commands that create new places. The app reads this format and nothing else; `~/bin/places` (§1.3) is one program that writes it.
- **Setting.** Host setup → "Places program": an absolute path or `~/…` (at most 4096 bytes, no line breaks), run with no arguments. Empty turns places off for the host.
- **How it runs.** One exec channel on the host's live SSH connection (§6.2), as image paste's upload does (§10.5). The login shell runs only `exec /bin/sh -c 'exec <path>'`, with the path quoted (`~/` becomes `"$HOME"`). Stdin is empty. The program must exit 0 within 10 s and print at most 1 MiB. It sends nothing to the mux (§4.3). The shell is not interactive, so shell functions and aliases are not loaded: the program must be an executable file.
- **When.** Each time the host goes live, and when the palette opens if the host's list is older than 10 s; at most one run per host at a time, and a host that goes live during a run runs again after it. The last good list stays until a newer one replaces it. A failure is shown in the palette's Places section with the host's alias. The core logs every run on the Debug screen (`places bytes=… ok=true …`, or `places ok=false … reason=…`), and the app logs output that does not parse.
- **Format.** UTF-8 JSON on stdout:
  ```json
  {"version": 1,
   "places": [{"workspace": "iWez", "tab": "relay", "cwd": "/home/alice/src/iWez/worktrees/relay"}],
   "create": [{"workspace": "iWez", "label": "New worktree", "cwd": "/home/alice/src/iWez/master", "command": "git worktree add ../{name} && cd ../{name}"}]}
  ```
  - `version` is 1. `workspace` is the name without the host's workspace prefix (§7.1): the app adds the prefix. `tab` is the tab's title, `cwd` an absolute path, `label` what the palette shows, `command` a §7.11 template. Every string is non-empty, at most 4096 bytes, with no control characters. Keys the app does not know are ignored; `create` may be missing.
  - At most 2000 places and 200 create entries. Any invalid entry rejects the whole list, and the failure names the entry. A place repeating an earlier place's workspace and tab is left out.
- **Matching.** A place matches, in workspace `prefix + workspace`, the first tab titled `tab`, else the first untitled tab whose active pane's working directory is `cwd`. A tab matches at most one place. A matched place is shown as that tab's row; nothing is renamed, so looking around never changes the desktop (§1.1).
- **Rows.** A place with no tab is a row in Tabs marked "no tab". A workspace that has places but no window on the host is a row in Workspaces marked "not open". Place and create rows are off while their host is not live.
- **Opening a place with no tab** is an action (§7.10): `SpawnV2` at `cwd` into the workspace's window (that of its most recently visited pane, else of its first tab), sized as a new tab there; or, with no window, a new window with that workspace name, sized as a new workspace. Once the mux replies, `TabTitleChanged` gives the new tab the title `tab`, so the desktop's tab bar and the next match name it, and the app opens the new pane. A "not open" workspace row opens the workspace's first place.
- **Create.** One `+` row per entry in the New section, `label · workspace`. Choosing it asks for the command's `{placeholders}` (none: it runs at once), spawns a tab at `cwd` as above (with no title), and once the mux has replied with the new pane sends the rendered text as a paste followed by Enter (§7.11 template rules, with or without placeholders; values go in verbatim), then opens the pane. Whatever the command runs may title its tab.
- **Slow replies.** The new pane opens only if the reply and the pane come within 5 s (§7.10). The title or the typed command waits for the reply up to 60 s; with no reply by then the app says the tab was not titled or the command not typed.
- **Trust.** The program's path is part of the host record and syncs through iCloud (§6.3); whoever can change the hosts list can already point a host's connection elsewhere. The path runs with no arguments. The create commands come from the host and are typed into a new pane on that host only when you choose one.

---

## 8. Host runbook (M-1)

### 8.1 Mac
**Deferred until the Mac is migrated.** Until then the Mac is not an iWez host, and development uses the Linux host and throwaway mux servers (§9). To migrate, do the steps below, then run §10.1 gates 1 and 2 against the Mac. The Mac's own key is not authorized for ssh to itself, so run gate 1 from the Linux host with a temporarily authorized key.

1. **Move local sessions into a unix-domain mux server.** This is a **hard prerequisite for the Mac as an iWez host**: streamlocal needs a fixed socket path, and the GUI mux stalls (F8). All current local panes die, so:
   1. Finish or stop every omp and Claude session in local panes.
   2. Change `wezterm.lua`:
      - `unix_domains = {{name="unix"}}` with no `socket_path`, so the socket is at `~/.local/share/wezterm/sock`;
      - `default_gui_startup_args = {"connect","unix"}` on darwin;
      - remove `unix_domains` from `get_remote_domains()`;
      - an `is_local_domain()` helper for every part of the config that treats the local domain specially;
      - `switch_workspace` remaps local names to `LOCAL_SPAWN_DOMAIN` (`unix` on the Mac).
   3. Quit WezTerm (Cmd+Q) and relaunch it.
   4. Check: `wezterm cli --prefer-mux --no-auto-start list-clients` shows the GUI, and `ls -l ~/.local/share/wezterm/sock` exists.
   5. `rm ~/.local/share/wezterm/default-org.wezfurlong.wezterm`.
   6. Ctrl+Shift+Alt+D (`DetachDomain CurrentPaneDomain`) now detaches **every** local window. Rebind it, or accept that; reattach with Ctrl+Shift+D → local.
   7. Open a new pane and check `echo $PATH`: panes inherit the mux server's environment.

   Optionally, a LaunchAgent can supervise the mux. If you add one, **also** set `serve_command = {"/bin/launchctl","kickstart","gui/<uid>/com.example.wezterm-mux-server"}` in the `unix` domain entry. Otherwise the GUI's own `--daemonize` server and the launchd server fight over the socket (F7). Load the LaunchAgent only while no mux is running: a new server unlinks the live socket (F7).
2. **Tailscale:** join the tailnet (MagicDNS).
3. **Power:** `sudo pmset -a sleep 0` (or a `caffeinate` LaunchAgent), and optionally `autorestart 1`.
   - A sleeping Mac is unreachable.
   - After any reboot the Mac has **no mux until you log in**: there is no autologin, and the mux starts from the GUI (or from an Aqua-only LaunchAgent). With FileVault on, even the network waits for unlock. Treat "Mac rebooted" as needing a login.
4. **sshd:** create `/etc/ssh/sshd_config.d/iwez.conf` containing `ClientAliveInterval 30` and `ClientAliveCountMax 2`.
   - Run `sudo sshd -t`; it must print nothing.
   - No reload is needed on macOS, because sshd starts per connection.
   - Verify with `sudo sshd -T | grep -Ei 'clientalive|streamlocal'`. `allowstreamlocalforwarding` must be `yes`, the default.
5. **WezTerm version:** keep hand-installing one matching nightly on all hosts through the upgrade script (§9). **Never run `brew reinstall` or `brew upgrade --greedy` on the `wezterm` cask**: it installs 20240203, which speaks codec 42.
6. **Device keys** are added in week-1 step 0 (§10.2), because they only exist once the app runs on a device.

### 8.2 Linux host
1. `sudo loginctl enable-linger $USER`, then check with `loginctl show-user $USER -p Linger`.
   - Optional: a `systemd --user` unit with `ExecStart=/usr/bin/wezterm-mux-server` (no `--daemonize`), so the mux exists after a reboot; otherwise the phone shows "mux not running" until the Mac GUI connects.
     - Enable it with `systemctl --user enable wezterm-mux-server`, **without `--now`**, so it first starts at the next boot. Or stop the running mux first, which kills its panes.
     - Never start the unit while a mux is running: it unlinks the live socket (F7).
2. **sshd:** the same `iwez.conf`, then:
   - `sudo sshd -t && sudo systemctl restart ssh`, **with a second ssh session open** in case of a mistake;
   - verify with `sudo sshd -T | grep -Ei 'clientalive|streamlocal'`.
   - This also ends the Mac desktop's own ssh-domain session to the Linux host after about 60 s without network, because WezTerm SSH domains do not auto-reconnect.
3. `sudo apt-mark hold wezterm-nightly`. Upgrade only through the upgrade script, which runs `sudo apt-mark unhold wezterm-nightly && sudo apt install -y ./wezterm-nightly.Ubuntu24.04.deb && sudo apt-mark hold wezterm-nightly`.

### 8.4 Devbox (after the MVP)
Check its WezTerm/codec version first.
- Same codec: use the same app path, via Tailscale on the devbox or a jump through another machine.
- Different codec: multi-revision linking (E4), or a relay on the devbox or on that machine (T4).

---

## 9. Repository layout and build

```
Cargo.toml                 workspace: crates/*
rust-toolchain.toml        1.98.1 + aarch64-apple-ios{,-sim} + aarch64-apple-darwin
crates/iwez-proto/         events, PaneFrame v3, relay protocol, iwez-golden bin (no wezterm)
crates/iwez-mux/           the session core (wezterm path deps into vendor/wezterm)
crates/iwez-mux-host/      host harness: contract tests, --listen probe, --trace-pdus, --action, fake codec server
crates/iwez-core/          UniFFI staticlib: runtime, russh, transports, signer, observers; iwez-core-cli bin
crates/uniffi-bindgen/     host-only bindgen bin (built with its own CARGO_TARGET_DIR)
patches/termios/           [patch.crates-io] (iOS arm)
patches/wezterm-ios.patch  1-line config fix, applied by scripts/fetch-wezterm.sh
vendor/wezterm/            nickvikeras/wezterm at b8f0d52ef plus the patch (gitignored)
ios/project.yml            XcodeGen (committed); the .xcodeproj is generated
ios/App/                   the app target: composition, lifecycle, agent-run mode
ios/IWezCoreSwift/         generated glue module, Swift 5 mode (generated sources gitignored)
ios/Packages/IWez*/        IWezModel, IWezRender, IWezInput, IWezUI
ios/Tests/Golden/          written by `make golden` (committed)
ios/UITests/               XCUITest suite, run by scripts/ui-tests.sh
fixtures/                  throwaway-mux config and fixture programs
scripts/                   build (build-rust.sh, fetch-wezterm.sh, build-lock.sh), throwaway muxes
                           (throwaway.sh, remote-throwaway.sh), sessions (sim-session.sh, device-session.sh,
                           ui-tests.sh), checks (pdu-trace-check.sh, m*-exercise-check.sh),
                           upgrade-wezterm.sh, test-*.sh self-tests
results/                   run summaries the session scripts write (gitignored)
Makefile
docs/
```

**Make targets.**

| Target | What it does |
|---|---|
| `make core` | `build-rust.sh`: one cargo invocation per iOS slice, then bindgen, then the xcframework |
| `make core-if-stale` | `make core` only when Rust sources changed since the last core build started; Xcode's pre-build phase runs it |
| `make host` | macOS harness bins: `iwez-mux-host`, `iwez-core-cli`, `iwez-golden` |
| `make project` | `xcodegen` (after `core-if-stale`, which generates the glue sources it needs) |
| `make ios` / `make ios-device` | `xcodegen` + `xcodebuild` for the simulator / a signed device build |
| `make run-sim` | Build, then one whole simulator session under the simulator lock (§9.1); `run-sim-m1` and `run-sim-m3` run only those legs |
| `make device-m1 [WHERE=mac]`, `make device-m3 [DEVICE=phone] [WHERE=…]`, `make device-benchmark` | A `device-session.sh` leg on the test iPad (the iPhone with `DEVICE=phone`) under its device lock; each leg builds the signed app itself |
| `make golden` | `cargo run -p iwez-proto --bin iwez-golden -- ios/Tests/Golden` |
| `make test-throwaway` | Start a throwaway mux with fixtures, then run the `iwez-mux-host` contract tests plus the PDU trace. It **refuses to start** unless the resolved socket path starts with `/tmp/iwez-`. |
| `make test-swift` | `swift test` of the four packages on macOS |
| `make ingest-probe SOCK=… [HOST=h] [SECS=60]` | Runs `target/release/iwez-mux-host --no-client-id --listen --socket "$SOCK" --secs $SECS` (build it with `make host`) and prints its `# listen summary … B/s` line. With `HOST`, it first forwards the remote socket to `/tmp/fwd-h.sock` with `ssh -f -N -o ExitOnForwardFailure=yes -o StreamLocalBindUnlink=yes -L /tmp/fwd-h.sock:$SOCK h`, probes that, and removes the forward on exit. It refuses a forward path under `/tmp/iwez-`: those are throwaways, where more than reads is allowed. |
| `scripts/upgrade-wezterm.sh` | See below |

**`scripts/upgrade-wezterm.sh`:**
- **Run a full upgrade from Terminal.app or an ssh session, never from a WezTerm pane.** Restarting the Mac mux kills every pane, including the one running the script.
- It lists the panes on every host and **asks for confirmation**, and again before the mux restarts.
- Order:
  1. Install the nightly on both hosts (on the Linux host: unhold → `apt install` → hold, as in §8.2). The replaced WezTerm stays on each host for a rollback.
  2. Rebuild the app for devices (`make ios-device`) and reinstall it on each chosen device.
  3. Restart the Linux host's mux.
  4. Restart the Mac's mux last.
- `--app-only` runs step 2 alone, for a new app build without a WezTerm upgrade; it restarts no mux, so it may run from any terminal.

**Xcode settings.**
- Swift 6 language mode, strict concurrency complete, warnings as errors. The glue module is Swift 5.
- iOS 27.0 target, `TARGETED_DEVICE_FAMILY 1,2`, `EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64`.
- A pre-build script phase runs `make core-if-stale`, which runs `make core` when Rust sources changed.
- The xcframework is 544 MiB per slice with thin LTO and line-table debug info, but the app grows by only 5 MB. Caching a prebuilt xcframework keeps an Xcode update from blocking the weekly re-sign.

**Dev loop.** The simulator reaches a throwaway `sshd` on `127.0.0.1` and throwaway mux sockets under `/tmp`.

**Throwaway-server safety** (F7):
- Start every throwaway server as `env -u WEZTERM_UNIX_SOCKET HOME=$D/home XDG_RUNTIME_DIR=$D/runtime wezterm-mux-server --config-file $D/wezterm.lua`, where `$D` is a 0700 `/tmp/iwez-*` directory and `socket_path` points inside it.
  - `scripts/throwaway.sh up` starts one exactly this way (with `fixtures/wezterm.lua`); use it rather than a hand-written command.
- **Never start a `wezterm-mux-server` by hand with the real config.** The only servers that use it are the GUI-spawned server or the LaunchAgent on the Mac, and the systemd unit on the Linux host. Any other server binds the live socket path and orphans the running mux.
- Never run `wezterm cli` without `--no-auto-start`.

### 9.1 Shared machine: build limits, simulator and devices
Agents build on the development Mac, which people also use interactively.
- **Build limits:** `CARGO_BUILD_JOBS=2 NUM_JOBS=2 MAKEFLAGS=-j2` and `xcodebuild -jobs 2`, and one heavy build at a time. Run builds in the foreground; never end a turn waiting on a background job.
- **One simulator at a time, behind a lock.** The Mac can run one simulator. Every simulator session is one command run under macOS's built-in `lockf`, which waits until the lock is free and releases it when the command exits, even after a crash:
  ```sh
  lockf -k -t 3600 /tmp/ios-simulator.lock ./scripts/sim-session.sh
  ```
  `scripts/sim-session.sh` creates the agents' own simulator (addressed by UDID), installs and runs the app, captures screenshots and logs, and deletes the simulator at the end; started without the lock, it re-runs itself under it. A lock beats a dedicated "simulator agent": it works for every agent in every session, cannot get stuck when an agent dies, and needs no handoff of build products.
- **Simulators an agent did not create are off limits**, as are test runs people start themselves: the scripts address only the simulator they created, by UDID.
- **Devices:**
  - **A test iPad, over USB, for agents.** Same pattern with `/tmp/ios-device-ipad.lock`. One-time setup: Developer Mode on, this Mac trusted, the iPad on power, and Auto-Lock set to Never, because apps can only be launched on an unlocked device [INFERENCE].
  - **iPhone: only on request**, for example for cellular checks, under `/tmp/ios-device-iphone.lock`. It is a phone in daily use.

---

## 10. Milestones (Path A / C)

Effort figures are estimates for one developer; treat them as ±50 %.

### 10.1 M-1: host prep (about half a day)
§8.2: the Linux host. The Mac's move to a unix-domain mux server (§8.1) is not part of M-1. Do it when the Mac is migrated, then run gates 1 and 2 against the Mac too.

Build the harness first: `CARGO_BUILD_JOBS=2 make host`.

**Exit gates.** All are read-only against the real muxes. Run them from the repo root on the development Mac, which reaches the Linux host as `ssh devhost` over the LAN.
1. **Streamlocal allowed.** Forward the Linux host's mux socket, then list its tree:
   ```sh
   F=/tmp/fwd-devhost.sock
   S=/run/user/1000/wezterm/sock
   ssh -fN -o ExitOnForwardFailure=yes -o StreamLocalBindUnlink=yes -L ${F}:${S} devhost
   P=target/release/iwez-mux-host
   $P --no-client-id --socket $F --secs 5
   ```
   Its `model` line must count the Linux host's workspaces, tabs and panes. Never forward to a `/tmp/iwez-*` path: the harness treats those as throwaway servers, where input is allowed.
2. **T3 check.** With the forward still up, connect 20 times (`$P --no-client-id --socket $F --secs 1`); it passes when every connection prints its `handshake` line within 1 s. Then stop the forward and remove its socket:
   ```sh
   pkill -f fwd-devhost.sock
   rm -f /tmp/fwd-devhost.sock
   ```

### 10.2 Week 1: checks on a real device
Agents use a test **iPad Pro**, which stays connected to the development Mac over USB (§9.1). An iPhone 17 Pro (iOS 27.0, Developer Mode on) is also paired with the Mac, but agents use it only on request. Builds install with `xcrun devicectl`.

**Step 0 (~1 day): extend the Path A prototype for the device.**
- (a) Generate the §6.3 Secure Enclave key and show its `authorized_keys` line. **Add the device key to the Linux host now**, and to the Mac when it becomes a host. Tests against throwaway muxes on the Mac use a throwaway sshd on a spare port, with its own host key and `AuthorizedKeysFile` under `/tmp/iwez-*`, so `~/.ssh` is not touched. The phone reaches it over the LAN only, until the Mac joins the tailnet.
- (b) Enter the host, SSH port, user, fingerprint and socket path in an in-app form, not in simulator environment variables.
- (c) Hard-code `allowInput=false` and ignore `IWEZ_DEMO_TYPE` for any target outside `/tmp/iwez-`. Only the Board and watch paths touch the real muxes; typing tests use a throwaway mux.
- (d) Log every outgoing PDU.

| # | Check | Pass criterion | If it fails |
|---|---|---|---|
| R1 | A real SE key (`.privateKeyUsage`, no per-use prompt) signing through `SshSigner`/russh, to the Linux host (OpenSSH 9.6) over Tailscale and to a throwaway sshd on the Mac (10.3) over the LAN; streamlocal, plus the exec fallback | Auth OK; no deadlock | Fix the signer glue; worst case, the SwiftNIO SSH fallback (D2) |
| R2a | Rekey and keepalive soak: 1 h streaming on cellular (the iPhone on request, or the iPad if it has cellular) against a **throwaway** sshd on the Linux host, on a spare port that no spike uses (`/usr/sbin/sshd -D -e -p 2224 -o RekeyLimit='64K 5s' -o ClientAliveInterval=2 -o ClientAliveCountMax=2 …`), forwarding to the Linux host's mux socket, read-only | 0 reconnects; rekeys logged; no timeout | Adjust the russh config |
| R2b | Background → foreground cycles against the normal sshd | Resume or reconnect in under 1 s. 60 s after closing, the host's count of sshd session processes for the login user and of connections on the mux socket (Mac: `lsof -U -a -c wezterm-mux-server`; Linux host: `ss -xp \| grep wezterm/sock`) is back to its pre-test baseline. | Shorter grace; check ClientAlive |
| R3 | Throwaway mux: `SIGSTOP` the phone client and watch `wezterm-mux-server`'s memory with ClientAlive 0 vs 30 | Bounded with ClientAlive 30 | The app closes sessions sooner |

### 10.3 M0: read-only glance (internal gate, about 2–3 weeks)
- **The spike core, productionized:**
  - the §4.1 crate layout, typed allowlist, and non-blocking reader with bounded outputs;
  - the codec gate UX, HeadOnly early drop, and the ingest meter;
  - pinned patches;
  - `PaneFrame` v2, with palette ordering.
- **Host setup:** key generation and export, host-key trust on first use, socket path, workspace prefix, "test connection".
- **Board:** live titles, activity marks (§7.8), host chips.
- **Terminal:**
  - CoreText rows drawn off the main thread;
  - fit-width and 1:1; local scrollback;
  - the bottom-bar pager (with neighbour prefetch) and the header workspace swipe;
  - the palette (a list).
- **Lifecycle:** snapshot cache, reconnect, and the Debug screen.

**Exit:** after a week of use:
- the PDU trace shows **0 PDUs outside the allowlist**;
- bells, notifications and progress sent from a throwaway fixture mark the right pane.

### 10.4 M1: answer (first build for daily use, about 3–4 weeks)
- **Input** armed per §6.6: keys, paste, the composer with dictation and per-pane drafts, the accessory bar and key row, paste confirmation.
- **Hardware keyboard** per §7.6.
- **Actions** (§7.10): new tab, new workspace, split, close, rename, show on desktop.
- **iPad:** sidebar, focused pane, tab strip.
- **Copy:** "Copy visible / last N lines".
- **Tooling:** the upgrade script's rebuild and reinstall half, tested once end to end.

**Exit:** for a week, the phone is enough to check on and answer what runs in the panes, and to create and close tabs and panes, without opening the Mac.

### 10.5 M2: polish
- **iPad:** real splits and multi-window.
- **Overview:** block-mode mini-renders, opened with a long-press on the bottom bar.
- **Text:** native selection (`UITextInput` + `UITextSelectionDisplayInteraction`) and dictation at the cursor.
- **Paste:** image paste: upload to a directory you set per host (`~/.cache/iwez/images` when unset), then type the path into the pane.
- **Saved commands** (§7.11); accessory bar customization.
- **Reading:** a read-only Reader view that reflows long lines to the device width.

### 10.6 M3: later
- **Resize to phone**, after the §12.3 spike: `SetPaneZoomed` on the already-active pane, then `Resize` of that pane; restore by unzooming. Always asks first, unless you turn on automatic resizing in Settings (U11): the desktop sees the new size, and some programs duplicate their scrollback on a resize (E6).
- **Hosts:** the devbox (§8.4).
- **Renderer:** Metal, if its triggers fire.
- **Relays:** for any host whose trigger fired (§11).
- **Palette:** most recently viewed first, last viewed tab, and places (§7.12).

**As built (M3, by product decisions):**
- **Resize to phone** is built after the §12.3 spike. The app offers it only for a tab's active pane in an unzoomed tab, asks first naming the size and the E6 risk, restores when you tap the header chip or "Restore desktop size", leave the pane or background the app, and re-checks the size after a restore (§4.3 allowlist form).
  - **What the spike showed:** with a desktop GUI showing the tab, the zoom makes the GUI send its own `Resize` of the zoomed pane to the full tab size, once. Nothing else re-asserted: not a wait, a new tab, the tab hidden and shown again, or a tab resized while hidden and then shown. Restoring by unzoom was exact. A `SpawnV2` into an existing window cannot make a tab larger than the window: the mux gives the new tab the size of the window's active tab, whatever size the request carries (`mux/src/lib.rs:1334-1348`; a spike run asked for 169×61 in a 149×61 window and got 149×61, so it never reached the GUI's grow-the-window branch). The app's New tab therefore cannot disturb a phone-sized pane that way. A desktop-side resize of the window can, and does so silently [INFERENCE from the source, not run]: while the tab is zoomed it reaches the mux only as pane `Resize`s, which push no `TabResized`, so the phone sees it only through `PHONE_RESIZE_RECHECK` or the periodic resync.
  - **The phone cannot see the GUI's re-assert:** a `Resize` of a zoomed pane emits no `TabResized`, and neither does an overwrite of the phone size. So the core holds the `Resize` for a fixed margin, 500 ms after the zoom's reply, measured only against a GUI on the mux's own host (`PHONE_RESIZE_QUIET`). A `TabResized` of the tab restarts the margin, and the `Resize` then also waits for the `ListPanes` that push triggers; it goes out at the latest 3 s after the reply. If that tab and pane are restored, or a list shows the pane is no longer its tab's zoomed pane, during the hold, the held `Resize` is cancelled: nothing is sent, and the action fails ("restored before the resize went out; pane N was not resized", or "pane N is no longer the zoomed pane of tab T; it was not resized").
  - **Risk:** a slower desktop client, for example the desktop attached over its SSH domain, can answer the zoom after the margin and overwrite the phone size unseen. Mitigation: the core lists the panes once more 1 s after the phone `Resize`'s result (`PHONE_RESIZE_RECHECK`), so an overwrite shows in the app ("The desktop changed the size to …") within about a second, and at the periodic resync otherwise (§4.4).
  - **Automatic (Settings, "Resize to phone automatically", off by default; a product decision, U11).** While it is on, the terminal screen resizes the pane it shows without asking, once per showing (`AutoPhoneResize`), after the pane has stayed on screen for 1 s (`AutoPhoneResize.dwell`) with these conditions unchanged: the scene is active (not under the app lock's cover), neither the jump palette nor the workspace overview covers the screen, the soft keyboard is down (so the pane is fitted to the screen without it), the host is live with the pane in its model, the content area is laid out, and the pane has no phone-size record (a restore still settling waits). The dwell keeps panes you only page past at their size. The pane is resized only when it shows alone (on iPad, not while the window can show its tab as real splits, §7.7), is offered the resize (its tab's active pane, tab unzoomed), and has more columns than the content area holds at 1:1; the size is that 1:1 fit, as a confirmed resize asks before any pinch. Anything else leaves the pane as it is, with no alert. It is the confirmed resize's action, record, chip and restores: leaving the pane or backgrounding the app restores it. After the one decision nothing more is sent while the pane stays on screen, so a desktop unzoom or the user's own restore stays; showing another pane, or the app coming back from the background (`PhoneSizeStore.restoreAllCount`), starts a new showing. The size is not re-fitted while the pane stays on screen (a rotation keeps it). The E6 risk applies to every pane it resizes, whatever program runs there (§1.4), and the Settings footer names it. Agent-run exercises ignore the setting: their steps ask for every resize themselves.
- **Devbox:** not contacted (out of scope for M3).
- **Renderer:** the Metal glyph-atlas renderer replaced the CoreText rows in M2 (a product decision); no second renderer.
- **Relays:** out of scope (a product decision).

---

## 11. Path B reference: the relay (build only on a trigger)

This section describes what to build when a §3.5 trigger fires for a host. It was prototyped as a relay daemon and a pure-Swift phone client (§2.3).

### 11.1 Processes
- **`iwezd serve --socket S [--state-dir D --spawn-watch] [--allow-input]`**
  - One per phone session, running on stdio inside an SSH exec channel. It runs `iwez-mux` against the local mux.
  - It writes a magic line `IWEZ1\n` first, so the phone can skip anything shell startup files print.
  - Exit codes:
    - 127/126 come from the remote shell (missing, or not executable / wrong architecture);
    - `iwezd` itself exits 2 for usage, 3 when the mux is unavailable, and 4 on a codec mismatch, each preceded by a framed `error{code}`. This is new; the spike exits 1 for all of them.
- **`iwezd watch --socket S --state-dir D`**
  - One per mux socket (`flock`), supervised by launchd, or a `systemd --user` unit with linger.
  - Journals alerts to `alerts.jsonl`, mode **0600** (the spike wrote 0664): a ring of 1 000 entries, with events from the same pane coalesced within 1 s, and a journal epoch.
  - `iwezd notify` (new, not in the spike) lets hooks feed it.
- **Merge serve and watch** into one daemon with a persistent mux connection only if T3 fires.

### 11.2 Protocol
The phone's Rust core speaks this through a "relay transport".

- **Framing:** `len:u32le | kind:u8 | payload`.

  | kind | Payload |
  |---|---|
  | 1 | JSON control message |
  | 2 | `PaneFrame` v3 (§5) |
  | 3 | per-message raw DEFLATE |
  | 4 | **streaming raw DEFLATE chunk** (the default; 3–7× smaller than kind 3) |

- **Phone → iwezd:** `hello{proto, client, compression, input}`, `subscribe{pane, lod, max_hz}`, `unsubscribe`, `alerts_since{cursor, epoch}`, `keys`, `paste`, `text`, `scrollback{pane, before_row, count}`, `ping`.
- **iwezd → phone:**
  - `hello{proto, min_proto, iwezd, host, wezterm, codec, features, alerts_head, epoch, watcher{alive, last_event_ts}}`;
  - `model`, `pane_status`, `palette`, `alert`, `alerts`, `pane_gone`, `pong`;
  - `error{codec|proto|usage|mux_unavailable|read_only|mux|mux_closed|unknown_message|bad_key|no_pane}`.
- **Fixes the spikes found.**
  - Wait for the phone's `hello` before choosing a compression kind.
  - Send `palette` before the first frame.
  - Use one width for pane ids.
  - Use a bounded latest-frame writer, so `iwezd`'s loop never blocks on the phone.
  - **The phone pings every 10 s** (25 s on cellular). `iwezd` closes the session after 60 s without client traffic, which is more than two cellular ping intervals.
- **Versioning:**
  - `proto` bumps only on an incompatible change.
  - `features[]` lists optional capabilities.
  - Unknown JSON fields are ignored.
  - Golden vectors gate every change.

### 11.3 Deploy
- **`make deploy-iwezd HOST=…`** extends the relay prototype's Linux deploy script, which already rsyncs, builds on the host with a load watchdog, and installs atomically (pass `BIN_DIR="$HOME/.local/bin"`). New work: restart the watcher, and run `iwezd version --json`. The `--json` flag is new; the spike prints a plain `version`.
- **Linux.** The Linux host builds it in 356 s cold, using its `libssl-dev`. A binary built there needs glibc ≥ 2.39, so build per host or use musl.
- **Cost.** About 10–16 person-days for the daemon hardening and host deployment, plus 3–4 for the protocol spec and golden vectors, partly offset by the shared `PaneFrame` v2 work.

---

## 12. Verification

### 12.1 Automated
- **`iwez-proto`:** tests plus golden vectors, decoded by Swift XCTest.
- **`iwez-mux` contract tests** via `iwez-mux-host` against a throwaway `wezterm-mux-server` at the pinned revision:
  - handshake and codec gate;
  - resync;
  - subscriptions, caps and deduplication;
  - early-drop modes;
  - palette ordering;
  - the non-blocking reader under a stalled consumer;
  - activity fixtures: bells, OSC 9 and OSC 777 notifications, OSC 9;4 progress, and the "new output" rule, including that a spinner-only title write leaves the mark clear;
  - reconnect;
  - serial ≥ 100 on exec;
  - **allowlist enforcement, checked by the PDU trace**.
  - each §7.10 action sends exactly its `wezterm cli` message, and only with an `ActionGrant`.
  - resize to phone (M3, §10.6): exactly `SetPaneZoomed{zoomed: true}` (the same message as `wezterm cli zoom-pane --zoom`) then `Resize`, only with its grant and only for the tab's active pane; restore is exactly the unzoom (`zoom-pane --unzoom`) and returns every pane of the tab to its size and position.
  - the `open_url` user var (§4.9): a value naming the client exactly, with an https URL, arrives base64-decoded as one request with its callback ports: the listed ones (empty entries and `0`, `70000` dropped), or with no field or an empty one the loopback redirect's port; values for another client or none, a bare URL, a plain-http URL and a ports field that is not digits and commas raise nothing, not even a warning.
- **`iwez-mux` unit tests** (`open_url.rs`): exact hostname match; empty or other hostnames, bare URLs (no tab) and malformed values (a ports field such as `80a`, a fourth field, no URL, other shapes) ignored; only `https://` with no whitespace or control character; one or several listed ports, empty entries, out-of-range and repeated ports dropped; an absent or empty ports field falls back to the plain or percent-encoded `redirect_uri` port, the first usable one, 1–65535 only.
- **`iwez-core` loopback forward** (`tests/loopback_forward.rs`, an in-process sshd): a connection to the device port reaches `localhost` on the same port on the host through `direct-tcpip` on the existing connection, `Served` follows, nothing listens after `stop`; two ports at once, each on both loopback addresses and each to its own port on the host; a port taken on the device is skipped while the other listens; no port or port 0 fails; dropping the host ends the forward at once; a refused channel serves nothing; a new forward gets a port the old one is still letting go of.
- **Swift tests:**
  - key mapping (Shift+Enter, Option+Enter, Ctrl-letter, arrows, `insertText` rules);
  - name mapping (§7.1);
  - `PaneRowStore` epoch and invalidation;
  - browser logins (§4.9): the forward runs exactly while its sheet is up; served or a forward that ends on its own closes the sheet; a forward that never listens leaves it; a newer request ends the shown login before starting its own forward; stale and non-https requests are not shown and leave the shown login alone.

### 12.2 Manual, on device
- Week-1 checks R1–R3.
- Gesture thresholds with real 149- and 299-column panes.
- VoiceOver reading of the visible rows.
- Browser logins (§4.9), automated on the test iPad by `scripts/ui-tests.sh device --only BrowserLoginTests` against the Linux host's throwaway: open_url for another client or none shows nothing; the host's browser-helper script names `iWez (iPad)`; the consent alert, the sheet, its redirect to the loopback served on the Linux host through the forward, and the sheet closing by itself. A real CLI OAuth login on the iPhone against the devbox is checked by hand.

### 12.3 Spikes still owed (in the milestone that needs them)

| Spike | Needed for | How |
|---|---|---|
| A desktop GUI attached to a throwaway mux while another client sends `SetPaneZoomed` + `Resize`, then unzooms | Resize to phone (milestone M3) | Watch the GUI redraw, whether it re-asserts its size after a new tab (`TabAddedToWindow`), and whether restore is exact. **Done in M3**: the GUI re-asserts once in reaction to the zoom; not after a wait, a new tab, hiding and showing the tab again, or showing a tab resized while hidden. A new tab asked larger than the window is created at the window's size (the mux sizes a `SpawnV2` into an existing window from its active tab), so that run never reached the GUI's grow-the-window branch and a `SpawnV2` cannot. The GUI keeps its old picture of the pane until its next resync, because a `Resize` of a zoomed pane pushes nothing; the phone cannot see the re-assert either, so the core's hold is a fixed margin (§10.6). Restore is exact |
| A desktop GUI attached to a throwaway mux while another client sends each §7.10 action | Actions (milestone M1) | Does the GUI switch to a tab or window created by `SpawnV2`? How do split, close and rename look? After "Show on desktop", `wezterm cli list-clients` must show no iWez client with a focused pane. **Done in M1**: the GUI switches to neither a new tab nor a new workspace; splits, closes and renames reach its model within about 0.5 s; no capture showed an iWez client with a focused pane. "Show on desktop" of a pane in a workspace the GUI is not showing changes nothing on screen until you switch to that workspace. |
| An alt-screen app (htop) | Before adding an inferred `ALT_SCREEN` bit | Watch `physical_top`/`scrollback_*` on switch. **Done in M3**: no reliable inference, so no bit; leaving the alternate screen repaints (htop, vim, less) |
| On-device frame times of the CoreText row renderer | The Metal triggers | Instruments + os_signpost |
| A throttled link while panes are busy | Before relying on iWez over weak cellular | Network Link Conditioner on the phone (3G and Edge profiles) against the Linux host: echo latency, Board freshness, and the mux's memory |

---

## 13. Decisions (with recommended defaults)

| # | Decision | Recommended |
|---|---|---|
| **U0** | **Architecture** | **C: Path A now, relay-ready; a relay per host only when a §3.5 trigger fires** (the final panel was unanimous, and it matches the preference for no host daemon) |
| U1 | Apple Developer Program | **Done:** a paid account |
| U2 | Mac move to a unix-domain mux server: when? It kills the current local panes. | **Any time.** Until then the Mac is not a host (§1.1). |
| U3 | The Mac on the tailnet, not sleeping, with the sshd ClientAlive drop-in? | **Yes, when it becomes a host (U2)** |
| U4 | Devbox: gateway, Tailscale on the devbox, or skip? | **Defer.** Check its codec first. |
| U5 | Keys: per-device Secure Enclave keys (4 `authorized_keys` lines) or importing an existing ed25519 key | **Secure Enclave per device** |
| U6 | Bundle ID and team | A paid Apple Developer team; bundle ID e.g. `dev.nickv.iwez` |
| U7 | ntfy | **Not needed:** no push notifications (§1.1) |
| U8 | Claude `preferredNotifChannel` | **Outside the app:** the app shows whatever notifications programs send (§4.7) |
| U9 | omp desktop changes (no shimmer; a static title) | **Not needed:** phone data is not a constraint (§1.1) |
| U10 | Cellular data budget | **None** (§1.1) |
| U11 | Allow resize to phone later? | **Only after the §12.3 spike; asks first, unless you turn on "Resize to phone automatically" in Settings (off by default)** |
| U12 | SE key access control: `.privateKeyUsage` only + a Face ID app lock, or per-use `.userPresence` | **`.privateKeyUsage` only + app lock** |
| U13 | Actions from the phone | **Decided:** new tab, new workspace, split, close, rename, show on desktop; each does what `wezterm cli` does (§7.10) |
| U14 | Who the app is for | **Decided:** a single user for now, with a general design (§1.1) |

## 14. Risks

| Risk | Path | Mitigation |
|---|---|---|
| All busy panes stream to the phone, including builds and logs (40–50 KB/s with 3 busy agents) | A | Accepted (§1.1); agent configuration (E1) or a relay (T1) if use changes |
| On a weak link (below ~0.4 Mbit/s) the phone falls behind the stream, and the backlog queues in the mux (F9) | A | §12.3 throttled-link spike; a relay (T1) if it happens in practice |
| A suspended or half-open phone grows the mux's memory (F9) | A (and B `serve`) | Close sessions within the grace period; host ClientAlive 30/2; R3; a non-blocking reader |
| The exec fallback inherits `SSH_AUTH_SOCK` and repoints the desktop's SSH agent (F11) | A | `env -u SSH_AUTH_SOCK` in the fallback command; streamlocal by default |
| A throwaway `wezterm-mux-server` steals the live socket (F7) | dev | The throwaway rules in §9; `make test-throwaway` refuses non-`/tmp/iwez-` sockets |
| The Rust-for-iOS toolchain rots (aws-lc, openssl-src, Lua, 3 patches) | A | Pinned toolchain and crates; upstream the patches; a cached xcframework |
| UniFFI async callback traits vs Swift 6 | A | The Swift-5 glue module; re-check on every UniFFI bump |
| russh is pinned to a prerelease `ssh-key` | A | Treat russh upgrades as planned tasks; SwiftNIO SSH fallback |
| A codec bump blocks all hosts until the app is rebuilt | A | Upgrade script; codec gate UX; multi-revision linking (E4) if hosts diverge |
| The Mac asleep, rebooted (no mux until login) or off the tailnet looks like an app bug | both | `pmset`; explicit host states |
| An action changes the desktop in a way you did not expect (for example, a split shrinks a busy pane) | A | Accepted (§1.1); destructive actions ask first; the §12.3 GUI check |
| Scope creep | both | Gates per milestone; no relay without a trigger; staged renderer; resize-to-phone and devbox deferred |
