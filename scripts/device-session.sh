#!/bin/bash
# One whole M0/M1/M2/M3 session on an attached test device (DESIGN §9.1, §10.3, §10.4, §10.5,
# §10.6), chosen with --device (default ipad):
#   ipad:  the test iPad, UDID $IWEZ_IPAD_UDID, over USB; lock /tmp/ios-device-ipad.lock
#   phone: the test iPhone, UDID $IWEZ_IPHONE_UDID, paired over Wi-Fi only; lock
#          /tmp/ios-device-iphone.lock; the throwaway and m3 legs only, --where mac by default
# The caller holds the chosen device's lock; the script refuses to run otherwise:
#   lockf -k -t 3600 /tmp/ios-device-ipad.lock scripts/device-session.sh throwaway [--device ipad] [--where remote|mac] [--no-build]
#   lockf -k -t 3600 /tmp/ios-device-ipad.lock scripts/device-session.sh m1 [--device ipad] [--where remote|mac] [--no-build]
#   lockf -k -t 3600 /tmp/ios-device-ipad.lock scripts/device-session.sh m2 [--device ipad] [--where remote|mac] [--no-build]
#   lockf -k -t 3600 /tmp/ios-device-ipad.lock scripts/device-session.sh m3 [--device ipad] [--where remote|mac] [--no-build]
#   lockf -k -t 3600 /tmp/ios-device-ipad.lock scripts/device-session.sh benchmark [--device ipad] [--no-build]
#   lockf -k -t 3600 /tmp/ios-device-ipad.lock scripts/device-session.sh remote-readonly [--device ipad] \
#     --host-key SHA256:<base64> [--open-pane <pane id>] [--seconds <n>]
#   lockf -k -t 3600 /tmp/ios-device-iphone.lock scripts/device-session.sh throwaway --device phone [--where mac|remote] [--no-build]
#   lockf -k -t 3600 /tmp/ios-device-iphone.lock scripts/device-session.sh m3 --device phone [--where mac|remote] [--no-build]
#   env: IWEZ_IPAD_UDID or IWEZ_IPHONE_UDID (the chosen device's UDID, required), CONFIGURATION
#        (Debug or Profile, default Debug; the benchmark leg always uses Profile); for --where
#        remote and the remote-readonly leg also IWEZ_REMOTE_HOST (<host>.<tailnet>.ts.net: the remote
#        Linux host the device connects to), IWEZ_REMOTE_USER (the login there) and IWEZ_REMOTE_SSH (default
#        $IWEZ_REMOTE_USER@$IWEZ_REMOTE_HOST: how this Mac reaches that host for the throwaway and for reading its
#        authorized_keys); IWEZ_RUN_DIR, IWEZ_ARTIFACTS and IWEZ_PRIVATE_RESULTS (Output, below).
#        Variables the environment leaves unset are filled from local.env (scripts/local-env.sh,
#        local.env.example).
#
# The phone (--device phone) connects only to throwaway muxes: the benchmark and remote-readonly
# legs are refused on it, and so is any launch that does not seed exactly one host, with
# -iwez.seedOnly YES, whose socketPath is under /tmp/iwez- or empty with an empty sshHost (the
# device-key launch, which connects to nothing). The m1 and m2 legs are refused on it too: their
# exercises write the system pasteboard (paste, copy and image-paste steps), which is the user's
# data on the user's phone and which Universal Clipboard spreads to the user's other devices. Its devicectl
# installs get 900 s and its Documents/ copies 180 s (Wi-Fi; the iPad's: 600 s and 90 s). Its
# signed build must list its UDID in embedded.mobileprovision (`make ios-device` passes
# -allowProvisioningUpdates -allowProvisioningDeviceRegistration); the leg refuses otherwise. It
# launches only iWez, so it never backgrounds the app (that launches Settings): the
# background/foreground cycles and graceful closes are skipped with one `PARKED lifecycle-cycles
# reason=phone-launches-only-iwez …` line (not a failure), and the app launched with devicectl
# --console (the exercise launch, and the throwaway leg's terminal launch) is ended through it
# before its trace is pulled. With no background, nothing saves a snapshot (§6.4: the snapshot is
# saved on sceneDidEnterBackground), so the throwaway leg's snapshot/cold-start check is not judged
# there: an `INFO snapshot/cold-start not judged: lifecycle parked on the phone …` line instead.
# Where the iPad waits for the user to accept iOS's Local Network alert (--where mac, below), the
# phone parks the leg only when the host's last state is offline with the LAN connect failure that
# alert causes (`reason=TCP connect <host>:<port> …: No route to host (os error 65)`), at once after
# 45 s or after the 120 s wait: a `PARKED local-network …` line with the exact rerun command (the
# session's environment overrides included), then the cleanup of a refusal (exit 2, RESULT: PARKED
# local-network). Any other not-live state fails the leg's live check. --where remote needs the
# phone on the tailnet ($IWEZ_REMOTE_HOST). Its throwaways
# are its own, so an iPad session and an iPhone session (each under its own lock) can overlap:
# names m0dev-phone and m3dev-phone, sshd port 2254 on this Mac and 2255 on the remote host. Its m3 check
# is scripts/m3-exercise-check.sh --device phone. Its directories are named
# device-<leg>-<where>-phone-<stamp>.
#
# Every leg uses the signed build ios/build/DerivedData/Build/Products/<CONFIGURATION>-iphoneos/
# iWez.app (-iwez.seedOnly, -iwez.skipAppLock, -iwez.exercise and -iwez.benchmark work in Debug and
# Profile builds only) and identifies it by its code directory hash (CDHash). Host records: every
# launch seeds this leg's record with -iwez.seedOnly YES, which removes every other record before
# anything connects, so the leg's host is the only one the app connects to and a pane id can only
# resolve on that host. The first launch (device key) seeds the leg's record with empty SSH fields,
# so it connects to nothing.
# Before installing, the leg reads the installed app's hosts.json only to decide on the fallback:
# when the app is installed and that file cannot be read or parsed, the app is uninstalled first.
# Every launch passes -iwez.skipAppLock YES, and every launch that connects -iwez.pduTrace YES;
# run-scoped options are never persisted. A launch passing
# -iwez.exercise is refused unless the leg is m1, m2 or m3, the seeded socketPath is under
# /tmp/iwez- and it passes -iwez.seedOnly YES (the remote-readonly leg never passes it). Every
# wait is bounded: the leg never blocks on input. Every log line carries t_ms (monotonic ms since
# launch); the background close must start at least the 10 s grace after the background; each
# background adds INFO lines with
# the heartbeat gaps over 2 s of the app log (the app not running), including one still open.
#
# throwaway: builds (`make ios-device CONFIGURATION=$CONFIGURATION`, which takes
#   /tmp/iwez-build.lock) unless --no-build; installs; a first launch creates the device key. Then a
#   throwaway mux and sshd with the fixture panes and a signals pane:
#     --where remote (default on the iPad): ON THE REMOTE HOST, reached over Tailscale at $IWEZ_REMOTE_HOST:2253, socket
#       /tmp/iwez-m0dev/sock (scripts/remote-throwaway.sh up|add-key|signal|down); on the iPhone
#       port 2255 and name m0dev-phone;
#     --where mac (default on the iPhone): on this Mac's LAN address, port 2252 (scripts/throwaway.sh
#       up --name m0dev --sshd 2252 --lan; on the iPhone port 2254 and name m0dev-phone). The first
#       LAN connection of a fresh install shows iOS's Local Network alert, which only the user can
#       accept: tap Allow on the iPad once; the leg waits up to 2 minutes for it (the iPhone parks
#       the leg instead, above).
#   The key is authorized ONLY in that throwaway's authorized_keys. Every launch passes an explicit
#   -iwez.openPane (999999, a pane no host has, for the Board launches). Checks: Board (config,
#   live, model, Secure Enclave signature), the four activity marks on exactly the signals pane
#   (bell, OSC 9, OSC 777, OSC 9;4 progress), five background/foreground cycles in the same
#   process (each: graceful close after the 10 s grace, closed=yes with closed_at_ms within the
#   30 s budget, heartbeat-gap INFO; then live again), a terminal launch on the busy pane,
#   screenshots, and scripts/pdu-trace-check.sh over every trace of the leg. When every trace
#   check passes, it records results/m1/trace-proofs/<CDHash> (§4.3: the trace proof a build
#   needs before it points at a real mux).
# m1: builds and installs as the throwaway leg does, with its own throwaway (name m1dev, same
#   --where choices and ports) plus a keys pane (`up --keys`: fixtures/keys.pl with bracketed paste
#   on). One launch runs the scripted M1 exercise (§6.6, §7.2-§7.7, §7.10, §10.4):
#   -iwez.seedOnly YES -iwez.openPane <PANE_KEYS> -iwez.exercise m1 -iwez.exercisePauseMs 150000 -iwez.hardwareKeyboard NO
#   -iwez.pduTrace YES. devicectl stays attached (--console) so the app's log lines arrive at once.
#   At each `exercise pause` (from the console, else from the pulled app log every 3 s) a
#   screenshot (m1-pause-<state>.png), then the handshake that ends the pause: `devicectl device
#   copy to` writes Documents/exercise-ack-<state> into the app's data container (the app waits
#   for it at most -iwez.exercisePauseMs). The throwaway's own `query sample` (throwaway.sh or
#   remote-throwaway.sh, never the real socket) records the mux every 0.5 s from before the launch
#   and is stopped with every process below it; `query final` once more after `exercise done`
#   (m1/mux-final fails with its exit status and stderr when it prints no final list and clients
#   line), and `get-text` the keys pane's bytes; scripts/m1-exercise-check.sh (--ipad on the iPad)
#   checks the steps, pauses (each acknowledged), mux side and bytes (as scripts/sim-session.sh's m1 leg).
#   Then five background/foreground cycles as in the throwaway leg, the last one ending in the
#   background (closed=yes, grace, closed in budget, heartbeat-gap INFO each), and every
#   trace of the leg: the exercise launch's with `pdu-trace-check.sh --expect` and the exercise's
#   own Documents/traces/exercise-expected-*.txt, any other browse-only. When every trace check
#   passes, it records results/m1/trace-proofs/<CDHash>.
# m2: builds and installs as the throwaway leg does, with its own throwaway (name m2dev, same
#   --where choices and ports), filled by `scripts/m2-fixtures.sh spawn --where <where>` with
#   workspace "m2": a keys pane (fixtures/keys.pl, bracketed paste on), in its window a three-pane
#   split tab and a fixtures/mouse.pl tab (under 120 lines of scrollback), and an 80x40 window with
#   the text pane (a 327-column logical line, wide characters, the word the long-press selects).
#   One launch runs the scripted M2 exercise (§6.5, §7.3, §7.5, §7.7, §7.11, §10.5):
#   -iwez.seedOnly YES -iwez.seedUploadDir $D/upload -iwez.openPane <keys> -iwez.exercise m2
#   -iwez.exercisePanes text=<text>,mouse=<mouse>,split=<split> -iwez.exercisePauseMs 150000
#   -iwez.hardwareKeyboard NO -iwez.pduTrace YES, with devicectl --console. Pauses, screenshots
#   (m2-pause-<state>.png) and acknowledgements, the mux samples, `query final` and the keys and
#   mouse panes' bytes as in the m1 leg; the image-paste step's uploaded file on the throwaway's
#   host (this Mac, or the remote host over ssh $IWEZ_REMOTE_SSH) must have the logged sha256, and that one file
#   is then deleted. Then one background past the grace (the connection closes gracefully, so the
#   trace is complete) and every trace of the leg: the exercise launch's with `pdu-trace-check.sh
#   --expect` and its own expected list; scripts/m2-exercise-check.sh --device pad checks the steps
#   (the splits and second window must run, and the tab swipe must stay, §7.3, §7.7),
#   pauses, mux side, both panes' bytes and the exercise launch's trace. When every trace check passes, it
#   records results/m1/trace-proofs/<CDHash>.
# m3: builds and installs as the throwaway leg does, with its own throwaway (name m3dev, m3dev-phone
#   on the iPhone, same --where choices and ports), plus `scripts/m2-fixtures.sh m3-split --where <where>`: a new window
#   in workspace "m3" whose pane Q splits itself right (`split-pane --right --pane-id Q`), so the
#   new right pane P is that tab's active pane. One launch runs the scripted M3 exercise (resize to
#   phone, §7.10, §10.6):
#   -iwez.seedOnly YES -iwez.openPane <P> -iwez.exercise m3 -iwez.exercisePanes other=<Q>
#   -iwez.exercisePauseMs 150000 -iwez.hardwareKeyboard NO -iwez.pduTrace YES, with devicectl
#   --console. Pauses, screenshots (m3-pause-<state>.png: resize-ask, phone-sized, restored) and
#   acknowledgements, the mux samples (from before the launch) and `query final` as in the m1 leg.
#   Then one background past the grace (on the iPhone: the app ends through devicectl --console) and
#   every trace of the leg: the exercise launch's with `pdu-trace-check.sh --expect` and its own
#   expected list; scripts/m3-exercise-check.sh --device pad (phone on the iPhone) checks the steps,
#   pauses, the exercise's expected list, the mux side (P's tab restored exactly, P seen zoomed at
#   the logged phone size, P active throughout) and the exercise launch's trace. When every trace
#   check passes, it records results/m1/trace-proofs/<CDHash>.
# benchmark: builds with CONFIGURATION=Profile (Release optimizations with the test-run options)
#   unless --no-build, installs, creates the device key as every leg does, then runs the benchmark
#   $BENCHMARK_RUNS times (default 3, at least 3: RUN-35): each run launches with -iwez.benchmark
#   render and the leg's empty host record (nothing connects) and waits for `benchmark done`; every
#   `benchmark …` line of its app log becomes an `INFO benchmark/run-<n>` line. The first
#   $INSTRUMENTS_RUNS runs (default 1) are also recorded with `xcrun xctrace record --template
#   'Animation Hitches' --all-processes`, started before the launch (once xctrace says it records),
#   so the recording covers the app's scroll probe; when that cannot start, xctrace attaches to the
#   process named iWez right after the launch. At `benchmark done` xctrace gets SIGINT and up to
#   $XCTRACE_FINISH_TIMEOUT s (default 2400) to save the trace and export it, one deadline for
#   the whole run, so one bad recording cannot hold the iPad lock for hours. Once its record log
#   says "Output file saved", its hitch tables are exported (xctrace-export.log gives each export's
#   exit and seconds): `xctrace export --toc`, then each table whose schema names a hitch; after
#   every export succeeded the multi-gigabyte hitches.trace is deleted (a trace without a hitch
#   table, or one an export failed on, stays). The tables are summarized as INFO
#   lines, and `INFO benchmark/instruments run=<n>` gives Instruments' hitch ratio for iWez (its
#   hitch time over the probe's seconds) when the recording covered the whole scroll (started
#   before it, still running at `benchmark done`, frames recorded); otherwise it says "no
#   Instruments data" and why. Checks: benchmark/completed (every run), benchmark/renderer
#   (every `benchmark render` line says renderer=metal and each full_redraw line carries cpu_p95_ms=
#   and cold_p95_ms=, §6.5), and the §6.5 switch-to-Metal triggers the Metal renderer must stay
#   clear of: benchmark/full-redraw (both full_redraw lines of every run, p95_ms <= 4; cold_p95_ms,
#   the first draw after a font change, is reported, not judged) and benchmark/scroll (RUN-35: every
#   run's hitch_ratio_ms_per_s < 5 ms/s, over at least 3 runs, and frames >= fps_max × seconds ×
#   0.9), the measurement of record. The Instruments recording is best-effort: `INFO
#   benchmark/instruments` sums up the recorded runs and says why it is no verdict (see
#   benchmark_instruments_summary). `INFO benchmark/baseline` records the first Metal scroll measurement
#   ($M2_SCROLL_BASELINE, a summary.txt of an earlier benchmark leg; none when unset) beside
#   that threshold. Then `INFO benchmark/table` lines put the first run beside the M1 CoreText
#   baseline ($M1_BENCHMARK_BASELINE, an M1 benchmark leg's summary.txt; none when unset):
#   full_redraw at 12 pt and at fit width (p50/p95/p99/max, and the Metal run's cpu
#   and cold p95), and the scroll probe.
# remote-readonly: REFUSES to run unless results/m1/trace-proofs/<CDHash> of the built app exists
#   with result=PASS. Does not build.
#   Installs that app; a first launch reads the device key, and the leg refuses unless the remote host's
#   ~/.ssh/authorized_keys already lists exactly that key (read over `ssh $IWEZ_REMOTE_SSH`; this
#   script never edits it, and a changed key after a reinstall is a refusal, never a second line).
#   Board launch against $IWEZ_REMOTE_HOST:22, socket /run/user/1000/wezterm/sock, the pinned host key
#   from --host-key, exec fallback off, and NO -iwez.openPane unless --open-pane is given. Checks
#   config, live, model, signing with the Secure Enclave key, no pane subscription on the Board
#   (read-only glance), and the trace; holds the connection --seconds (default 30), then
#   backgrounds the app so it closes the connection gracefully.
# Output: summary.txt (`INFO artifacts=<the leg's artifacts directory>` first, then one PASS/FAIL
# line per check, INFO lines, then RESULT) in results/m1/device-<leg>[-<where>]-<stamp>/ for the
# throwaway, m1 and remote-readonly legs, results/m2/device-<leg>[-<where>]-<stamp>/ for the m2
# and benchmark legs and results/m3/device-m3-<where>-<stamp>/ for the m3 leg; socket paths outside
# /tmp/iwez- appear there as `socket=<real-mux>`. Every other artifact goes outside the repository.
# The throwaway, m1, m2, m3 and benchmark legs write theirs
# (run.log, per-launch and console logs, devicectl output, build, install and throwaway logs,
# screenshots, mux samples, traces, benchmark recordings, and only this session's own Documents/
# logs and traces) to <artifacts root>/device-<leg>[-<where>]-<stamp>/ (scripts/run-artifacts.sh
# root: $IWEZ_ARTIFACTS, default $IWEZ_RUN_DIR/m1-artifacts, $IWEZ_RUN_DIR/m2-artifacts for the m2
# and benchmark legs and $IWEZ_RUN_DIR/m3-artifacts for the m3 leg, with IWEZ_RUN_DIR defaulting
# to ~/.local/state/iwez-run); at exit the
# small evidence is copied from there into the results directory (scripts/run-artifacts.sh keep):
# traces/pdu-*.log and traces/*.check, for the m1, m2 and m3 legs <leg>/check.txt and
# <leg>/exercise-expected-*.txt, and for the m1 and m2 legs <leg>/keys-text.txt. The remote-readonly leg, which can show the user's real panes,
# keeps summary.txt only in results/; its artifacts and every raw pull of the app's Documents/ go
# to $IWEZ_PRIVATE_RESULTS (default $IWEZ_RUN_DIR/m0-device). The benchmark
# leg's all-processes Instruments tables (they name every process on the iPad; the raw traces are
# deleted once exported) stay in the artifacts directory, outside the repository; its summary gets
# only iWez's numbers. At the end,
# scripts/real-mux-guard.sh moves any repository file that records a non-throwaway socket there
# too. At exit no `query … sample` process of the leg's throwaway may be left below this session's
# own process (cleanup/samplers fails and stops any; another session's samplers are left alone).
# Exit 0 iff every check passed; 1 when a check failed; 2 on a refusal or a
# failed precondition.
# The whole body is one function, so bash reads the entire file before running any of it.
main() {
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
BUNDLE=dev.nickv.iwez
# Trace proofs: the throwaway, m1, m2 and m3 legs write one per build; remote-readonly requires it.
PROOFS=$ROOT/results/m1/trace-proofs
# The environment overrides this session was started with (before the defaults below fill them
# in), for the rerun command a parked leg prints
SESSION_ENV=()
for override in CONFIGURATION IWEZ_IPAD_UDID IWEZ_IPHONE_UDID IWEZ_REMOTE_HOST IWEZ_REMOTE_USER IWEZ_REMOTE_SSH \
  IWEZ_RUN_DIR IWEZ_ARTIFACTS IWEZ_PRIVATE_RESULTS \
  BENCHMARK_RUNS INSTRUMENTS_RUNS XCTRACE_FINISH_TIMEOUT M1_BENCHMARK_BASELINE M2_SCROLL_BASELINE; do
  [ -z "${!override+set}" ] || SESSION_ENV+=("$override=${!override}")
done
# shellcheck source=/dev/null
. "$ROOT/scripts/local-env.sh"
IWEZ_REMOTE_HOST=${IWEZ_REMOTE_HOST:-}
IWEZ_REMOTE_USER=${IWEZ_REMOTE_USER:-}
IWEZ_REMOTE_SSH=${IWEZ_REMOTE_SSH:-${IWEZ_REMOTE_USER:+$IWEZ_REMOTE_USER@}$IWEZ_REMOTE_HOST}
RUN_DIR=${IWEZ_RUN_DIR:-$HOME/.local/state/iwez-run}
REAL_SOCK=/run/user/1000/wezterm/sock
THROWAWAY_SEED_ID=2C8E4B6A-1F3D-4A5C-8E7B-9D1F3A5C7E90
REMOTE_SEED_ID=8F2A6C4E-3B5D-4F7A-9C1E-5B7D9F1A3C60
NO_PANE=999999

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
refuse() { echo "device-session: REFUSED: $*" >&2; exit 2; }
# This session's command line, for the rerun command a parked leg prints
SESSION_ARGS=("$@")

# holds_lock FILE: true when an ancestor of this shell is `lockf … FILE …` (its argv[0] is lockf).
holds_lock() {
  local pid=$$ args
  while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
    args=$(/bin/ps -o args= -p "$pid" 2>/dev/null) || return 1
    case ${args%% *} in lockf | */lockf) case "$args " in *" $1 "*) return 0 ;; esac ;; esac
    pid=$(/bin/ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
  done
  return 1
}

LEG=${1:-}
case $LEG in throwaway | remote-readonly | m1 | m2 | m3 | benchmark) shift ;; *) usage ;; esac
BUILD=yes
DEVICE=ipad
WHERE=""
HOST_KEY=""
OPEN_PANE=""
HOLD_SECONDS=30
while [ $# -gt 0 ]; do
  case $1 in
    --no-build) [ "$LEG" != remote-readonly ] || usage; BUILD=no; shift ;;
    --device) [ $# -ge 2 ] || usage; DEVICE=$2; shift 2 ;;
    --where) case $LEG in throwaway | m1 | m2 | m3) ;; *) usage ;; esac; [ $# -ge 2 ] || usage; WHERE=$2; shift 2 ;;
    --host-key) [ $# -ge 2 ] || usage; HOST_KEY=$2; shift 2 ;;
    --open-pane) [ $# -ge 2 ] || usage; OPEN_PANE=$2; shift 2 ;;
    --seconds) [ $# -ge 2 ] || usage; HOLD_SECONDS=$2; shift 2 ;;
    *) usage ;;
  esac
done
# DEVICE_LOCK: the lock the caller must hold; DEVICE_NAME: the device in messages; DEVICE_SUFFIX:
# appended to the leg's directory names; DEVICECTL_INSTALL_SECS and DEVICECTL_COPY_SECS bound
# devicectl's installs and Documents/ copies (the phone is on Wi-Fi only); MAC_THROWAWAY_PORT and
# REMOTE_THROWAWAY_PORT: the throwaway sshd's port on this Mac and on the remote host, one pair per device,
# so an iPad session and an iPhone session (each under its own lock) never share one.
case $DEVICE in
  ipad)
    DEVICE_LOCK=/tmp/ios-device-ipad.lock
    UDID=${IWEZ_IPAD_UDID:-}
    UDID_VAR=IWEZ_IPAD_UDID
    DEVICE_NAME=iPad
    DEVICE_SUFFIX=""
    DEVICECTL_INSTALL_SECS=600
    DEVICECTL_COPY_SECS=90
    MAC_THROWAWAY_PORT=2252
    REMOTE_THROWAWAY_PORT=2253
    [ -n "$WHERE" ] || WHERE=remote
    ;;
  phone)
    DEVICE_LOCK=/tmp/ios-device-iphone.lock
    UDID=${IWEZ_IPHONE_UDID:-}
    UDID_VAR=IWEZ_IPHONE_UDID
    DEVICE_NAME=iPhone
    DEVICE_SUFFIX=-phone
    DEVICECTL_INSTALL_SECS=900
    DEVICECTL_COPY_SECS=180
    MAC_THROWAWAY_PORT=2254
    REMOTE_THROWAWAY_PORT=2255
    [ -n "$WHERE" ] || WHERE=mac
    case $LEG in
      remote-readonly) refuse "remote-readonly on --device phone: the iPhone connects only to throwaway muxes" ;;
      benchmark) refuse "benchmark on --device phone: the benchmark leg is iPad-only (its all-processes Instruments recording pulls gigabytes per run over USB)" ;;
      m1 | m2) refuse "$LEG on --device phone: the $LEG exercise writes the system pasteboard (its paste and copy steps), which is the user's data on the user's phone and which Universal Clipboard spreads to the user's other devices" ;;
    esac
    ;;
  *) refuse "--device wants ipad or phone, got '$DEVICE'" ;;
esac
[ -n "$UDID" ] || refuse "set $UDID_VAR to the $DEVICE_NAME's UDID (see 'xcrun devicectl list devices')"
if [ "$LEG" = remote-readonly ]; then
  [[ $HOST_KEY =~ ^SHA256:[A-Za-z0-9+/]{43}=?$ ]] || refuse "remote-readonly needs --host-key SHA256:<base64> (ssh-keygen -lf form), got '${HOST_KEY}'"
  [ -z "$OPEN_PANE" ] || [[ $OPEN_PANE =~ ^[0-9]+$ ]] || refuse "--open-pane wants a pane id, got '$OPEN_PANE'"
  [[ $HOLD_SECONDS =~ ^[0-9]+$ ]] && [ "$HOLD_SECONDS" -le 600 ] || refuse "--seconds wants 0-600, got '$HOLD_SECONDS'"
else
  [ -z "$HOST_KEY$OPEN_PANE" ] || usage
  case $WHERE in remote | mac) ;; *) usage ;; esac
fi
# The benchmark leg connects to nothing, so only the legs that use the remote host need it.
if [ "$LEG" = remote-readonly ] || { [ "$WHERE" = remote ] && [ "$LEG" != benchmark ]; }; then
  [ -n "$IWEZ_REMOTE_HOST" ] && [ -n "$IWEZ_REMOTE_USER" ] ||
    refuse "--where remote (the iPad's default; or pass --where mac) and the remote-readonly leg need IWEZ_REMOTE_HOST (the remote Linux host's <host>.<tailnet>.ts.net name) and IWEZ_REMOTE_USER (the login there)"
fi
# The benchmark measures optimized code: Profile is Release with the test-run options.
if [ "$LEG" = benchmark ]; then CONFIGURATION=Profile; else CONFIGURATION=${CONFIGURATION:-Debug}; fi
# Only these builds honour -iwez.seedOnly, on which every leg relies to leave no other host record.
case $CONFIGURATION in Debug | Profile) ;; *) refuse "CONFIGURATION=$CONFIGURATION is not Debug or Profile" ;; esac
APP=$ROOT/ios/build/DerivedData/Build/Products/$CONFIGURATION-iphoneos/iWez.app
holds_lock "$DEVICE_LOCK" || refuse "run it under the $DEVICE_NAME's lock: lockf -k -t 3600 $DEVICE_LOCK $0 $LEG …"

STAMP=$(date +%Y%m%d-%H%M%S)
# Anything that can hold a real-mux artifact (the remote-readonly leg's files, raw Documents pulls, files
# the guard quarantines) lives here, outside the repository.
PRIVATE_ROOT=${IWEZ_PRIVATE_RESULTS:-$RUN_DIR/m0-device}
mkdir -p "$PRIVATE_ROOT" || refuse "cannot create $PRIVATE_ROOT"
PRIVATE_ROOT=$(cd -P "$PRIVATE_ROOT" && pwd)
case $PRIVATE_ROOT/ in "$ROOT"/*) refuse "IWEZ_PRIVATE_RESULTS=$PRIVATE_ROOT is inside the repository $ROOT" ;; esac
# Every artifact of the throwaway, m1, m2, m3 and benchmark legs goes to RUN under the artifacts
# root, outside the repository (scripts/run-artifacts.sh); SUMMARY_DIR, the leg's directory under
# results/, gets summary.txt and, at exit, the small evidence copied from RUN. The m2 and benchmark
# legs (the Metal renderer) use the m2 roots, the m3 leg (resize to phone) the m3 roots.
case $LEG in
  m2 | benchmark) export IWEZ_ARTIFACTS=${IWEZ_ARTIFACTS:-$RUN_DIR/m2-artifacts} ;;
  m3) export IWEZ_ARTIFACTS=${IWEZ_ARTIFACTS:-$RUN_DIR/m3-artifacts} ;;
  *) export IWEZ_ARTIFACTS=${IWEZ_ARTIFACTS:-$RUN_DIR/m1-artifacts} ;;
esac
case $LEG in
  throwaway | m1)
    ARTIFACTS_ROOT=$("$ROOT/scripts/run-artifacts.sh" root) || refuse "no artifacts root outside the repository"
    RUN=$ARTIFACTS_ROOT/device-$LEG-$WHERE$DEVICE_SUFFIX-$STAMP
    SUMMARY_DIR=$ROOT/results/m1/device-$LEG-$WHERE$DEVICE_SUFFIX-$STAMP
    ;;
  m2 | m3)
    ARTIFACTS_ROOT=$("$ROOT/scripts/run-artifacts.sh" root) || refuse "no artifacts root outside the repository"
    RUN=$ARTIFACTS_ROOT/device-$LEG-$WHERE$DEVICE_SUFFIX-$STAMP
    SUMMARY_DIR=$ROOT/results/$LEG/device-$LEG-$WHERE$DEVICE_SUFFIX-$STAMP
    ;;
  benchmark)
    ARTIFACTS_ROOT=$("$ROOT/scripts/run-artifacts.sh" root) || refuse "no artifacts root outside the repository"
    RUN=$ARTIFACTS_ROOT/device-$LEG-$STAMP
    SUMMARY_DIR=$ROOT/results/m2/device-$LEG-$STAMP
    ;;
  *)
    # Real-mux artifacts (screenshots, app logs, Documents/) stay in the private root; results/ gets
    # only summary.txt.
    RUN=$PRIVATE_ROOT/device-$LEG-$STAMP
    SUMMARY_DIR=$ROOT/results/m1/device-$LEG-$STAMP
    ;;
esac
SUMMARY=$SUMMARY_DIR/summary.txt
# The raw copy of the app's whole Documents/ (earlier runs' files included) is never in the repo.
PULL=$PRIVATE_ROOT/.pull-$LEG-$STAMP
DOCS=$PULL
# The session hashes and installs this private copy of $APP: another build in the worktree can
# replace $APP while the session runs.
APP_COPY=$PRIVATE_ROOT/.app-$LEG-$STAMP
INSTALLED=0
# App logs and trace files already in the app's Documents/ before this session's first launch;
# neither checked nor copied.
TRACES_BEFORE=" "
LOGS_BEFORE=" "
mkdir -p "$RUN" "$SUMMARY_DIR"
exec > >(tee -a "$RUN/run.log") 2>&1
echo "== device-session $LEG on the $DEVICE_NAME $UDID $STAMP -> $RUN (summary $SUMMARY)"
echo "INFO artifacts=$RUN" >>"$SUMMARY"

FAILS=0
# verdict PASS|FAIL NAME DETAIL. The summary sits in the repository, so a socket path outside the
# throwaway namespace is written as `socket=<real-mux>` (run.log, outside the repo for that leg,
# keeps the full line); scripts/real-mux-guard.sh then finds no real-mux session in results/.
verdict() {
  printf '%s %s %s\n' "$1" "$2" "$3"
  printf '%s %s %s\n' "$1" "$2" "$3" |
    perl -pe 's{socket=(?!(?:/private)?/tmp/iwez-)\S+}{socket=<real-mux>}g' >>"$SUMMARY"
  [ "$1" = PASS ] || FAILS=$((FAILS + 1))
}
# info NAME DETAIL: an INFO line in summary.txt (evidence, never a verdict), sanitized as verdict's
info() {
  printf 'INFO %s %s\n' "$1" "$2"
  printf 'INFO %s %s\n' "$1" "$2" | perl -pe 's{socket=(?!(?:/private)?/tmp/iwez-)\S+}{socket=<real-mux>}g' >>"$SUMMARY"
}
# parked NAME DETAIL: a `PARKED NAME DETAIL` line in summary.txt, sanitized as verdict's: a part of
# the leg that could not run on this device and waits for the user; never a verdict
parked() {
  printf 'PARKED %s %s\n' "$1" "$2"
  printf 'PARKED %s %s\n' "$1" "$2" | perl -pe 's{socket=(?!(?:/private)?/tmp/iwez-)\S+}{socket=<real-mux>}g' >>"$SUMMARY"
}
# rerun_command: this session's exact command under its device's lock, led by `env` with the
# environment overrides it was started with (SESSION_ENV), if any
rerun_command() {
  local env_prefix=""
  [ ${#SESSION_ENV[@]} = 0 ] || env_prefix="env$(printf ' %q' "${SESSION_ENV[@]}") "
  printf '%slockf -k -t 3600 %s %q%s\n' "$env_prefix" "$DEVICE_LOCK" "$ROOT/scripts/device-session.sh" \
    "$(printf ' %q' "${SESSION_ARGS[@]}")"
}
# park_leg NAME DETAIL: a parked line naming the exact rerun command, then the leg ends with the
# cleanup of a refusal (exit 2, RESULT: PARKED NAME)
LEG_PARKED=""
park_leg() {
  LEG_PARKED=$1
  parked "$1" "$2; rerun: $(rerun_command)"
  exit 2
}

# bounded SECS CMD…: runs CMD (stdin /dev/null) in its own process group; after SECS, TERM (then,
# 5 s later, KILL) goes to that whole group, so the processes a shell function CMD starts (ssh,
# wezterm cli) stop too and $(bounded …) returns. An INT or TERM of this shell meanwhile is passed
# to the group before the shell exits. The watchdog's output is detached so $(bounded …) returns
# as soon as CMD does.
bounded() {
  local secs=$1 pid watchdog status fired saved_int saved_term
  shift
  # One signal per `trap -p`: bash 3.2 prints only the last of several.
  saved_int=$(trap -p INT)
  saved_term=$(trap -p TERM)
  set -m
  "$@" </dev/null &
  pid=$!
  set +m
  trap 'kill -TERM -- "-$pid" 2>/dev/null; pkill -P "$watchdog" 2>/dev/null; exit 130' INT
  trap 'kill -TERM -- "-$pid" 2>/dev/null; pkill -P "$watchdog" 2>/dev/null; exit 143' TERM
  fired=$RUN/.bounded-$pid
  (
    sleep "$secs"
    : >"$fired"
    kill -TERM -- "-$pid" 2>/dev/null && echo "$(date +%T) timed out after ${secs}s: $*" >>"$RUN/timeouts.log"
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 -- "-$pid" 2>/dev/null || break; sleep 0.5; done
    kill -KILL -- "-$pid" 2>/dev/null
    rm -f "$fired"
  ) >/dev/null 2>&1 &
  watchdog=$!
  wait "$pid"
  status=$?
  # The watchdog is frozen first, so it cannot fire between the check and its end. When it has
  # not fired, CMD ended by itself: the watchdog and its sleep go, and whatever CMD left running
  # (a throwaway's daemons) keeps running. When it has fired, it finishes stopping the group.
  kill -STOP "$watchdog" 2>/dev/null
  if [ -e "$fired" ]; then
    kill -CONT "$watchdog" 2>/dev/null
  else
    pkill -P "$watchdog" 2>/dev/null
    kill -KILL "$watchdog" 2>/dev/null
  fi
  wait "$watchdog" 2>/dev/null
  rm -f "$fired"
  trap - INT TERM
  eval "$saved_int"
  eval "$saved_term"
  if [ "$status" = 143 ] || [ "$status" = 137 ]; then echo "device-session: stopped after ${secs}s: $*"; fi
  return $status
}

# process_tree PID: PID and every process below it
process_tree() {
  /bin/ps -axo pid=,ppid= | awk -v root="$1" '{ pid[NR] = $1; parent[NR] = $2 }
    END {
      tree[root] = 1; print root
      do {
        added = 0
        for (i = 1; i <= NR; i++) if (!(pid[i] in tree) && (parent[i] in tree)) { tree[pid[i]] = 1; print pid[i]; added = 1 }
      } while (added)
    }'
}
# stop_tree PID: TERM to PID and every process below it (a background function such as
# `ta query sample … &` leaves the script and its ssh running when only it is killed), KILL to any
# left after 5 s; then reaps PID
stop_tree() {
  local pids i
  [ -n "${1:-}" ] || return 0
  pids=$(process_tree "$1")
  # shellcheck disable=SC2086
  kill $pids 2>/dev/null
  # shellcheck disable=SC2086
  for ((i = 0; i < 10; i++)); do kill -0 $pids 2>/dev/null || break; sleep 0.5; done
  # shellcheck disable=SC2086
  kill -KILL $pids 2>/dev/null
  wait "$1" 2>/dev/null
  return 0
}
# leftover_samplers [ROOT]: `pid args` of every `throwaway.sh query … sample` or
# `remote-throwaway.sh query … sample` process of this leg's throwaway (NAME) still running in the
# process tree of ROOT (default: this session's shell), so another session's samplers never count
leftover_samplers() {
  local session_tree
  session_tree=" $(process_tree "${1:-$$}" | tr '\n' ' ') "
  /bin/ps -axo pid=,args= | awk -v name="${NAME:-}" -v tree="$session_tree" 'name != "" && index(tree, " " $1 " ") &&
    $3 ~ /(^|\/)(remote-)?throwaway\.sh$/ && $4 == "query" && index($0 " ", " sample ") && index($0 " ", " --name " name " ")'
}

# line_count FILE
line_count() { if [ -f "$1" ]; then wc -l <"$1" | tr -d ' '; else echo 0; fi; }
# first_match FILE ERE [FROM_LINE]: the first matching line after FROM_LINE
first_match() { awk -v from="${3:-0}" -v re="$2" 'NR > from && $0 ~ re { print; exit }' "$1" 2>/dev/null; }
# last_match FILE ERE [FROM_LINE]
last_match() { awk -v from="${3:-0}" -v re="$2" 'NR > from && $0 ~ re { l = $0 } END { if (l != "") print l }' "$1" 2>/dev/null; }
# kv LINE KEY: the value of the first KEY=value token
kv() { printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1; }
# ev [WIDTH]: log lines from stdin without their `t_ms=… IWEZ ` prefix, cut to WIDTH (400) chars
ev() { sed 's/^t_ms=[^ ]* IWEZ //' | cut -c1-"${1:-400}"; }
# grace_ms LOG FROM: ms from the first `lifecycle background` line after line FROM to the next
# `lifecycle close-start` line, from their t_ms prefixes (empty when either is missing)
grace_ms() {
  awk -v from="$2" 'NR > from && /IWEZ lifecycle background / && b == "" { b = $1 }
    NR > from && /IWEZ lifecycle close-start / && b != "" { c = $1; exit }
    END { sub(/^t_ms=/, "", b); sub(/^t_ms=/, "", c); if (b != "" && c != "") printf "%.1f", c - b }' "$1"
}
# EPOCH_AWK: awk functions from UTC times to seconds since the epoch: epoch("YYYY-MM-DD",
# "HH:MM:SS.mmm") and wall_epoch("YYYY-MM-DDTHH:MM:SS.mmmZ") (a heartbeat's wall=)
EPOCH_AWK='
function epoch(d, t,   a, h, y, m, era, yoe, doy, doe) {
  split(d, a, "-"); m = a[2] + 0; y = a[1] - (m <= 2)
  era = int(y / 400); yoe = y - era * 400
  doy = int((153 * (m > 2 ? m - 3 : m + 9) + 2) / 5) + a[3] - 1
  doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
  split(t, h, ":")
  return (era * 146097 + doe - 719468) * 86400 + h[1] * 3600 + h[2] * 60 + h[3]
}
function wall_epoch(w,   a) { sub(/Z$/, "", w); split(w, a, "T"); return epoch(a[1], a[2]) }
'
# heartbeat_gaps LOG FROM [NOW]: one line per gap over 2 s between consecutive `lifecycle heartbeat`
# lines of a background period after line FROM (the app logs one a second; a gap is time its
# process did not run): the heartbeat before the gap (since_bg_ms, phase, task, wall), the gap, and
# held_ms, the part of the gap before the period's `lifecycle task-end` while its background task
# was held (the process was stopped although it held the task). With NOW (host epoch seconds), a
# period still in the background also gets its open gap, from its last heartbeat to NOW (open=yes).
heartbeat_gaps() {
  awk -v from="$2" -v now="${3:-}" "$EPOCH_AWK"'
    function field(key,   i) {
      for (i = 1; i <= NF; i++) if (index($i, key "=") == 1) return substr($i, length(key) + 2)
      return ""
    }
    function report(p, to, wall_to, open,   held, end) {
      if (to - last_ms[p] <= 2000) return
      held = 0
      if (last_task[p] == "held") {
        end = (p in task_end) ? task_end[p] : to
        if (end > to) end = to
        held = end - last_ms[p]
        if (held < 0) held = 0
      }
      printf "period=%s since_bg_ms=%.1f gap_ms=%.1f phase=%s task=%s held_ms=%.1f wall_from=%s wall_to=%s%s\n", \
        p, last_ms[p], to - last_ms[p], last_phase[p], last_task[p], held, last_wall[p], wall_to, open ? " open=yes" : ""
    }
    FNR == NR {
      if (FNR > from && /IWEZ lifecycle task-end /) task_end[field("period")] = field("since_bg_ms") + 0
      next
    }
    FNR <= from { next }
    /IWEZ lifecycle foreground / { foreground[field("period")] = 1 }
    /IWEZ lifecycle heartbeat / {
      p = field("period"); ms = field("since_bg_ms") + 0
      if (p in last_ms) report(p, ms, field("wall"), 0)
      last_ms[p] = ms; last_phase[p] = field("phase"); last_task[p] = field("task"); last_wall[p] = field("wall")
    }
    END {
      if (now == "") exit
      for (p in last_ms) if (!(p in foreground)) report(p, last_ms[p] + (now - wall_epoch(last_wall[p])) * 1000, "now", 1)
    }' "$1" "$1" 2>/dev/null
}
# listed ID CSV: true when ID is one of the comma-separated values
listed() { case ",$2," in *",$1,"*) return 0 ;; esac; return 1; }
# newest DIR GLOB: the last file name in sort order (names carry a yyyyMMdd-HHmmss stamp)
newest() { (cd "$1" 2>/dev/null && ls -1 $2 2>/dev/null | sort | tail -n 1) || true; }

# pull_docs: copies the app's Documents/ into $PULL; DOCS = the copied Documents root
pull_docs() {
  rm -rf "$PULL"
  mkdir -p "$PULL"
  bounded "$DEVICECTL_COPY_SECS" xcrun devicectl device copy from --device "$UDID" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --source Documents --destination "$PULL" >"$RUN/.pull.log" 2>&1 || return 1
  if [ -d "$PULL/Documents" ]; then DOCS=$PULL/Documents; else DOCS=$PULL; fi
}

# app_installed: 0 when $BUNDLE is installed on the iPad, 1 when it is not, 2 when that is unknown
app_installed() {
  local json=$RUN/.apps.json count
  bounded 60 xcrun devicectl device info apps --device "$UDID" --bundle-id "$BUNDLE" --json-output "$json" \
    >"$RUN/.apps.log" 2>&1 || return 2
  # Unknown (2) when any listed app has no bundleIdentifier: the JSON is not what this parses.
  count=$(BUNDLE="$BUNDLE" /usr/bin/perl -MJSON::PP -e \
    'local $/; my $j = decode_json(<>); my @a = @{$j->{result}{apps}};
     die "unknown app entry\n" if grep { !defined $_->{bundleIdentifier} } @a;
     print scalar grep { $_->{bundleIdentifier} eq $ENV{BUNDLE} } @a' \
    "$json" 2>/dev/null) || return 2
  [ "$count" -gt 0 ] 2>/dev/null
}

# installed_host_ids: prints the ids of the installed app's host records; fails when the app is
# installed and its hosts.json cannot be copied or parsed (a missing file fails too: the leg then
# takes the uninstall fallback, never assumes the container is empty). devicectl copies a single
# file to the destination path it is given, so the destination names the file, not a directory.
installed_host_ids() {
  local dir=$RUN/.hosts
  rm -rf "$dir"
  mkdir -p "$dir"
  bounded "$DEVICECTL_COPY_SECS" xcrun devicectl device copy from --device "$UDID" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --source "Library/Application Support/iWez/hosts.json" \
    --destination "$dir/hosts.json" >"$RUN/.hosts.log" 2>&1 || return 1
  [ -f "$dir/hosts.json" ] || return 1
  /usr/bin/perl -MJSON::PP -e \
    'local $/; my $l = decode_json(<>); die "not a list\n" unless ref $l eq "ARRAY"; print "$_->{id}\n" for @$l' \
    "$dir/hosts.json" 2>>"$RUN/.hosts.log"
}

# file_name LABEL: LABEL usable as one file name under $RUN (check names such as
# lifecycle/background-close contain "/")
file_name() { printf '%s' "$1" | tr '/ ' '--'; }
# dev_launch LABEL DEVICECTL-OPTIONS… BUNDLE [APP ARGS…]: `--` goes before the bundle id, so
# `-iwez.*` app arguments are not parsed as devicectl options
dev_launch() {
  local label=$1 out=$RUN/$(file_name "$1").devicectl.txt a seen=no args=()
  shift
  for a in "$@"; do
    if [ $seen = no ] && [ "${a#-}" = "$a" ]; then args+=(--); seen=yes; fi
    args+=("$a")
  done
  if bounded 120 xcrun devicectl device process launch --device "$UDID" "${args[@]}" >>"$out" 2>&1; then return 0; fi
  if grep -qi 'trust' "$out"; then
    echo "The $DEVICE_NAME refused to launch $BUNDLE because its developer is not trusted: on the $DEVICE_NAME open"
    echo "Settings > General > VPN & Device Management and trust the developer profile."
  elif grep -qi 'lock' "$out"; then
    echo "The $DEVICE_NAME seems locked: unlock it (Auto-Lock should be Never, DESIGN §9.1)."
  fi
  echo "devicectl launch failed ($label):"
  cat "$out"
  return 1
}
# background_app LABEL: backgrounds iWez by bringing Settings to the front; never on the iPhone,
# where only iWez is launched (phone_skip_background stands in for it)
background_app() {
  [ "$DEVICE" != phone ] || refuse "backgrounding iWez on the iPhone would launch Settings: only iWez is launched there"
  dev_launch "$1" com.apple.Preferences || true
}
shot() {
  bounded 60 xcrun devicectl device capture screenshot --device "$UDID" --destination "$RUN/$(file_name "$1").png" \
    >"$RUN/.shot.log" 2>&1 || echo "screenshot $1 failed: $(tail -n 1 "$RUN/.shot.log")"
}

# console_start LABEL DEVICECTL-OPTIONS… BUNDLE [APP ARGS…]: launches with `devicectl … --console`
# in the background, which stays attached and copies the app's stdout and stderr (its log lines) to
# CONSOLE as they come; CONSOLE_PID = that devicectl. devicectl forwards the signals it gets to the
# app, so console_stop ends the app too.
CONSOLE=""
CONSOLE_PID=""
console_start() {
  local label=$1 a seen=no args=()
  shift
  for a in "$@"; do
    if [ $seen = no ] && [ "${a#-}" = "$a" ]; then args+=(--); seen=yes; fi
    args+=("$a")
  done
  CONSOLE=$RUN/$(file_name "$label").console.log
  : >"$CONSOLE"
  xcrun devicectl device process launch --console --device "$UDID" "${args[@]}" >>"$CONSOLE" 2>&1 </dev/null &
  CONSOLE_PID=$!
}
console_stop() {
  local i
  [ -n "$CONSOLE_PID" ] || return 0
  kill -INT "$CONSOLE_PID" 2>/dev/null
  for ((i = 0; i < 20; i++)); do kill -0 "$CONSOLE_PID" 2>/dev/null || break; sleep 0.5; done
  kill -KILL "$CONSOLE_PID" 2>/dev/null
  wait "$CONSOLE_PID" 2>/dev/null
  CONSOLE_PID=""
}
# live_log: the file with this launch's log lines soonest: CONSOLE once it shows an IWEZ line,
# else LOG after a pull
live_log() {
  if [ -n "$CONSOLE" ] && grep -q 'IWEZ ' "$CONSOLE" 2>/dev/null; then
    echo "$CONSOLE"
  else
    refresh_log >/dev/null 2>&1
    echo "$LOG"
  fi
}

# exercise_guard APP ARGS…: -iwez.exercise types into panes and takes §7.10 actions, so a launch
# passing it is refused (the leg ends, exit 2) unless the leg is m1, m2 or m3, the launch seeds a host whose
# socketPath is under /tmp/iwez- (a throwaway), and it passes -iwez.seedOnly YES (no other host
# record remains).
exercise_guard() {
  local a prev="" seed="" exercise=no seed_only=no socket
  for a in "$@"; do
    case $prev in
      -iwez.seedHost) seed=$a ;;
      -iwez.exercise) exercise=yes ;;
      -iwez.seedOnly) [ "$a" = YES ] && seed_only=yes ;;
    esac
    prev=$a
  done
  [ "$exercise" = yes ] || return 0
  case $LEG in m1 | m2 | m3) ;; *) refuse "-iwez.exercise in the $LEG leg" ;; esac
  socket=$(printf '%s' "$seed" | sed -n 's/.*"socketPath":"\([^"]*\)".*/\1/p')
  case $socket in
    */../* | */..) refuse "-iwez.exercise with socketPath '$socket'" ;;
    /tmp/iwez-?*/*) ;;
    *) refuse "-iwez.exercise only goes to a throwaway: the seeded socketPath '$socket' is not under /tmp/iwez-" ;;
  esac
  [ "$seed_only" = yes ] || refuse "-iwez.exercise needs -iwez.seedOnly YES, so no other host record remains"
}
# phone_seed_guard APP ARGS…: the iPhone connects only to throwaway muxes, so on it a launch is
# refused (the leg ends, exit 2) unless it seeds exactly one host whose one socketPath is under
# /tmp/iwez- (a throwaway), or is empty with an empty sshHost (the device-key launch's record, which
# connects to nothing), and passes -iwez.seedOnly YES (no other host record remains).
phone_seed_guard() {
  local a prev="" seeds=0 seed="" seed_only=no socket ssh_host
  [ "$DEVICE" = phone ] || return 0
  for a in "$@"; do
    case $prev in
      -iwez.seedHost) seeds=$((seeds + 1)); seed=$a ;;
      -iwez.seedOnly) [ "$a" = YES ] && seed_only=yes ;;
    esac
    prev=$a
  done
  [ "$seeds" = 1 ] || refuse "an iPhone launch seeds exactly one host (a throwaway), got $seeds"
  [ "$seed_only" = yes ] || refuse "an iPhone launch needs -iwez.seedOnly YES, so no other host record remains"
  [ "$(printf '%s' "$seed" | grep -o '"socketPath":' | wc -l | tr -d ' ')" = 1 ] ||
    refuse "an iPhone launch's seeded host needs exactly one socketPath: $seed"
  socket=$(printf '%s' "$seed" | sed -n 's/.*"socketPath":"\([^"]*\)".*/\1/p')
  ssh_host=$(printf '%s' "$seed" | sed -n 's/.*"sshHost":"\([^"]*\)".*/\1/p')
  case $socket in
    */../* | */..) refuse "the iPhone connects only to throwaway muxes: socketPath '$socket'" ;;
    /tmp/iwez-?*/*) ;;
    "") [ -z "$ssh_host" ] || refuse "the iPhone connects only to throwaway muxes: an empty socketPath with sshHost '$ssh_host'" ;;
    *) refuse "the iPhone connects only to throwaway muxes: the seeded socketPath '$socket' is not under /tmp/iwez-" ;;
  esac
}

# launch LABEL [APP ARGS…]: a fresh launch; LOG = its log file, copied from the device by wait_for.
# With LAUNCH_CONSOLE=yes devicectl stays attached (console_start). Every launch passes
# -iwez.skipAppLock YES, so the app lock never asks for Face ID (its system permission alert would
# stay over every later launch); LABEL/app-lock-skipped checks the launch line says so.
launch() {
  local label=$1 line
  shift
  exercise_guard "$@"
  phone_seed_guard "$@"
  LOG=$RUN/$(file_name "$label").log
  LOG_NAME=""
  : >"$LOG"
  LOG_BEFORE=""
  if pull_docs; then LOG_BEFORE=$(newest "$DOCS/logs" 'app-*.log'); fi
  echo "== $label $(date +%T)${*:+: $*}"
  console_stop
  CONSOLE=""
  if [ "${LAUNCH_CONSOLE:-no}" = yes ]; then
    console_start "$label" --terminate-existing "$BUNDLE" -iwez.skipAppLock YES "$@"
  elif ! dev_launch "$label" --terminate-existing "$BUNDLE" -iwez.skipAppLock YES "$@"; then
    verdict FAIL "$label/launch" "devicectl could not launch the app"
    return
  fi
  wait_for 'IWEZ launch ' 60
  line=$(first_match "$LOG" 'IWEZ launch ')
  if [ "$(kv "$line" skip_app_lock)" = yes ]; then
    verdict PASS "$label/app-lock-skipped" "skip_app_lock=yes"
  else
    [ -z "$CONSOLE" ] || echo "devicectl --console ($label): $(tail -n 5 "$CONSOLE" | tr '\n' ' ')"
    verdict FAIL "$label/app-lock-skipped" "${line:-no IWEZ launch line within 60 s}"
  fi
}
# refresh_log: pulls Documents/ and copies this launch's log (the first log newer than LOG_BEFORE)
refresh_log() {
  local f
  pull_docs || return 1
  if [ -z "$LOG_NAME" ]; then
    f=$(newest "$DOCS/logs" 'app-*.log')
    if [ -n "$f" ] && [ "$f" != "$LOG_BEFORE" ]; then LOG_NAME=$f; fi
  fi
  [ -n "$LOG_NAME" ] && [ -f "$DOCS/logs/$LOG_NAME" ] && cp "$DOCS/logs/$LOG_NAME" "$LOG"
}
# wait_for ERE SECS [FROM_LINE]: pulls every 3 s until a line of LOG after FROM_LINE matches
wait_for() {
  local deadline=$((SECONDS + $2))
  while :; do
    refresh_log
    [ -n "$(first_match "$LOG" "$1" "${3:-0}")" ] && return 0
    [ $SECONDS -lt $deadline ] || return 1
    sleep 3
  done
}

# check_config LABEL ALIAS SSH_HOST PORT SOCKET PINNED OPEN_PANE
check_config() {
  local label=$1 alias=$2 cfg why=""
  wait_for "IWEZ config host=$alias " 60
  cfg=$(first_match "$LOG" "IWEZ config host=$alias ")
  [ "$(kv "$cfg" ssh_host)" = "$3" ] || why+=" ssh_host=$(kv "$cfg" ssh_host)(want $3)"
  [ "$(kv "$cfg" port)" = "$4" ] || why+=" port=$(kv "$cfg" port)(want $4)"
  [ "$(kv "$cfg" socket)" = "$5" ] || why+=" socket=$(kv "$cfg" socket)(want $5)"
  [ "$(kv "$cfg" pinned)" = "$6" ] || why+=" pinned=$(kv "$cfg" pinned)(want $6)"
  [ "$(kv "$cfg" exec_fallback)" = off ] || why+=" exec_fallback=$(kv "$cfg" exec_fallback)"
  [ "$(kv "$cfg" open_pane)" = "$7" ] || why+=" open_pane=$(kv "$cfg" open_pane)(want $7)"
  case $(kv "$cfg" pdu_trace) in */Documents/traces/pdu-*.log) ;; *) why+=" pdu_trace=$(kv "$cfg" pdu_trace)" ;; esac
  grep -q 'IWEZ launch-problem' "$LOG" && why+=" $(grep -m1 'IWEZ launch-problem' "$LOG")"
  [ "$(grep -c 'IWEZ config host=' "$LOG")" = "$(grep -c "IWEZ config host=$alias " "$LOG")" ] ||
    why+=" other hosts configured: $(grep 'IWEZ config host=' "$LOG" | grep -v "host=$alias " | head -n 2 | ev 80 | tr '\n' ';')"
  if [ -z "$why" ]; then verdict PASS "$label/config" "${cfg#*IWEZ }"; else verdict FAIL "$label/config" "${why# } (${cfg:-no config line})"; fi
}

# check_traces LABEL: runs pdu-trace-check.sh on every trace in the last pull that this session
# wrote: EXERCISE_TRACE (the m1 exercise launch's trace file name) with --expect EXERCISE_EXPECT,
# every other one browse-only; TRACE_OK = yes|no
EXERCISE_TRACE=""
EXERCISE_EXPECT=""
check_traces() {
  local t base count=0 expect=()
  TRACE_OK=yes
  mkdir -p "$RUN/traces"
  for t in "$DOCS"/traces/pdu-*.log; do
    [ -f "$t" ] || continue
    base=$(basename "$t" .log)
    case $TRACES_BEFORE in *" $base.log "*) continue ;; esac
    count=$((count + 1))
    cp "$t" "$RUN/traces/"
    expect=()
    if [ -n "$EXERCISE_TRACE" ] && [ "$base.log" = "$EXERCISE_TRACE" ]; then
      if [ ! -f "$EXERCISE_EXPECT" ]; then
        TRACE_OK=no
        verdict FAIL "$1/trace/$base" "the exercise's expected PDU list is missing (${EXERCISE_EXPECT:-none})"
        continue
      fi
      expect=(--expect "$EXERCISE_EXPECT")
    fi
    if "$ROOT/scripts/pdu-trace-check.sh" ${expect[@]+"${expect[@]}"} "$t" >"$RUN/traces/$base.check" 2>&1; then
      verdict PASS "$1/trace/$base" "${expect[*]:+--expect $(basename "$EXERCISE_EXPECT"): }$(grep -h '^summary' "$RUN/traces/$base.check")"
    else
      TRACE_OK=no
      verdict FAIL "$1/trace/$base" "${expect[*]:+--expect $(basename "$EXERCISE_EXPECT"): }$(grep -h -e '^summary' -e '^FAIL' "$RUN/traces/$base.check" | tr '\n' ' ')"
    fi
  done
  if [ $count = 0 ]; then
    TRACE_OK=no
    verdict FAIL "$1/trace" "no Documents/traces/pdu-*.log on the $DEVICE_NAME"
  fi
}

# close_gracefully LABEL: backgrounds the app, waits for the background close (§4.5, §6.4), and
# checks by the log's monotonic t_ms that it started after the 10 s grace (reason=grace, by 20 s)
# or earlier because iOS's budget was short (reason=budget), never at expiry, and that the core
# reported the connection closed within the 30 s background budget (closed_at_ms)
close_gracefully() {
  local from ms line reason at gaps beats
  ! phone_skip_background "$1" || return 0
  refresh_log
  from=$(line_count "$LOG")
  background_app "$1-background"
  line=""
  if wait_for 'IWEZ lifecycle disconnect ' 60 "$from"; then line=$(first_match "$LOG" 'IWEZ lifecycle disconnect ' "$from"); fi
  if [ -n "$line" ] && [ "$(kv "$line" closed)" = yes ]; then
    verdict PASS "$1" "$(printf '%s' "$line" | ev)"
  else
    verdict FAIL "$1" "no graceful close within 60 s: $(last_match "$LOG" 'IWEZ (lifecycle|state) ' "$from" | ev)"
  fi
  at=$(kv "$line" closed_at_ms)
  if [[ $at =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v at="$at" 'BEGIN { exit !(at <= 30000) }'; then
    verdict PASS "$1/closed-in-budget" "the core reported the connection closed ${at} ms after the background"
  else
    verdict FAIL "$1/closed-in-budget" "closed_at_ms=${at:-missing} (must be <= 30000)"
  fi
  ms=$(grace_ms "$LOG" "$from")
  reason=$(kv "$(first_match "$LOG" 'IWEZ lifecycle close-start ' "$from")" reason)
  if [ -z "$ms" ]; then
    verdict FAIL "$1/grace" "no 'lifecycle background' and 'lifecycle close-start' pair after line $from"
  elif { [ "$reason" = grace ] && awk -v ms="$ms" 'BEGIN { exit !(ms >= 10000 && ms <= 20000) }'; } ||
    { [ "$reason" = budget ] && awk -v ms="$ms" 'BEGIN { exit !(ms <= 20000) }'; }; then
    verdict PASS "$1/grace" "close started ${ms} ms after the background: $(first_match "$LOG" 'IWEZ lifecycle close-start ' "$from" | ev)"
  else
    verdict FAIL "$1/grace" "close started ${ms} ms after the background with reason=${reason:-missing} (want grace 10-20 s, or budget by 20 s)"
  fi
  gaps=$(heartbeat_gaps "$LOG" "$from" "$(date -u +%s)")
  beats=$(awk -v from="$from" 'NR > from && /IWEZ lifecycle heartbeat / { n++ } END { print n + 0 }' "$LOG" 2>/dev/null)
  info "$1/heartbeat-gaps" "heartbeats=${beats:-0} gaps_over_2s=$(printf '%s' "$gaps" | grep -c .): $(printf '%s' "${gaps:-none}" | tr '\n' ';')"
}
# foreground_live LABEL ALIAS: brings the backgrounded app back; LABEL/foreground-live checks that
# it resumed (no new launch log) and that ALIAS went live again (§4.6)
foreground_live() {
  local from
  refresh_log
  from=$(line_count "$LOG")
  # With -iwez.skipAppLock YES, so that a cold start (iOS ended the process) cannot ask for Face ID;
  # a running app ignores the arguments. A cold start writes a new launch log and fails the check.
  dev_launch "$1-foreground" "$BUNDLE" -iwez.skipAppLock YES || true
  sleep 3
  if pull_docs && [ -n "$(newest "$DOCS/logs" 'app-*.log')" ] && [ "$(newest "$DOCS/logs" 'app-*.log')" != "$LOG_NAME" ]; then
    verdict FAIL "$1/foreground-live" "the app started afresh instead of resuming (new launch log $(newest "$DOCS/logs" 'app-*.log'))"
  elif wait_for 'IWEZ lifecycle foreground' 30 "$from" && wait_for "IWEZ state host=$2 live" 60 "$from"; then
    verdict PASS "$1/foreground-live" "$(first_match "$LOG" "IWEZ state host=$2 live" "$from" | ev)"
  else
    verdict FAIL "$1/foreground-live" "$(last_match "$LOG" "IWEZ (lifecycle|state host=$2) " "$from" | ev)"
  fi
}
# LIFECYCLE_CYCLES: the background/foreground cycles of the throwaway and m1 legs
LIFECYCLE_CYCLES=5
# lifecycle_cycles PREFIX ALIAS END: LIFECYCLE_CYCLES cycles in the same app process, each a
# background past the grace (close_gracefully: closed=yes, closed_at_ms within the 30 s budget,
# the grace, heartbeat-gap INFO) and a foreground (foreground_live). The first cycle's checks are
# named PREFIX/…, cycle N's (N = 1, 2, …) PREFIX-cycleN/…. END=foreground ends with the app live;
# END=background leaves out the last foreground, so the app ends in the background, disconnected.
lifecycle_cycles() {
  local cycle label
  ! phone_skip_background "$1" || return 0
  for ((cycle = 0; cycle < LIFECYCLE_CYCLES; cycle++)); do
    label=$1
    [ "$cycle" = 0 ] || label=$1-cycle$cycle
    close_gracefully "$label/background-close"
    [ "$3" = background ] && [ $((cycle + 1)) = "$LIFECYCLE_CYCLES" ] && break
    foreground_live "$label" "$2"
  done
}
# phone_skip_background LABEL: on the iPhone, where only iWez is launched, the backgrounds (which
# launch Settings) are skipped: the leg's first skip writes one `PARKED lifecycle-cycles
# reason=phone-launches-only-iwez` line, and console_stop ends an app launched with devicectl
# --console, so its log and trace are complete when they are pulled. True on the iPhone.
PHONE_LIFECYCLE_PARKED=no
phone_skip_background() {
  [ "$DEVICE" = phone ] || return 1
  if [ "$PHONE_LIFECYCLE_PARKED" = no ]; then
    PHONE_LIFECYCLE_PARKED=yes
    parked lifecycle-cycles "reason=phone-launches-only-iwez: backgrounding would launch Settings; skipped from $1 on (background/foreground cycles, graceful closes); the app ends through devicectl --console (SIGINT) before its trace is pulled"
  fi
  console_stop
  return 0
}
# local_network_blocked STATE_LINE: true when STATE_LINE (an `IWEZ state host=…` line) is offline
# with the LAN connect failure iOS gives an app its Local Network alert has not been accepted for:
# `reason=TCP connect $TA_HOST:$TA_PORT …: No route to host (os error 65)` (EHOSTUNREACH)
local_network_blocked() {
  case $1 in *" offline "*"reason=TCP connect $TA_HOST:$TA_PORT "*) ;; *) return 1 ;; esac
  case $1 in *"No route to host"* | *"(os error 65)"*) return 0 ;; *) return 1 ;; esac
}
# park_if_local_network ALIAS WAITED: on the iPhone at this Mac's throwaway, parks the leg
# (park_leg local-network) when ALIAS's last state is local_network_blocked; returns otherwise
park_if_local_network() {
  local state
  [ "$DEVICE/$WHERE" = phone/mac ] || return 0
  state=$(last_match "$LOG" "IWEZ state host=$1 ")
  local_network_blocked "$state" || return 0
  park_leg local-network "the iPhone could not reach the Mac throwaway $TA_HOST:$TA_PORT over the LAN within $2, with the connect failure of iOS's Local Network alert (only the user can accept it: tap Allow in iWez's alert, or turn on iWez in Settings > Privacy & Security > Local Network); last state: $(printf '%s\n' "$state" | ev 200)"
}
# wait_live ALIAS: waits up to 45 s for ALIAS to go live. When it has not, on this Mac's throwaway
# (--where mac: the LAN, where a fresh install's first connection shows iOS's Local Network alert,
# which only the user can accept) the iPad waits up to 120 s more for the user to tap Allow; the
# iPhone parks the leg at once when the last state is that alert's connect failure
# (local_network_blocked), and otherwise waits the 120 s too, then parks on that failure or
# returns false (the leg's live check fails). On the remote host the leg waits the 120 s.
wait_live() {
  wait_for "IWEZ state host=$1 live" 45 && return 0
  park_if_local_network "$1" "45 s"
  if [ "$WHERE" = mac ] && [ "$DEVICE" = ipad ]; then
    echo "The host is not live yet. If the $DEVICE_NAME shows \"iWez would like to find and connect to devices on"
    echo "your local network\", tap Allow; the app retries on its own. Waiting up to 120 s more."
  fi
  wait_for "IWEZ state host=$1 live" 120 && return 0
  park_if_local_network "$1" "165 s"
  return 1
}

# The leg's throwaway: /tmp/iwez-m0dev (throwaway leg), /tmp/iwez-m1dev (m1 leg), /tmp/iwez-m2dev
# (m2 leg) or /tmp/iwez-m3dev (m3 leg), on the remote host (--where remote) or on this Mac (--where mac). The
# iPhone's names end in -phone (with its own ports, MAC_THROWAWAY_PORT and REMOTE_THROWAWAY_PORT),
# so its session and an iPad session never share a throwaway.
THROWAWAY_UP=0
case $LEG in m1) NAME=m1dev ;; m2) NAME=m2dev ;; m3) NAME=m3dev ;; *) NAME=m0dev ;; esac
[ "$DEVICE" != phone ] || NAME=$NAME-phone
D=/tmp/iwez-$NAME
OSC9_TEXT=iwez-osc9-$STAMP
OSC777_BODY=iwez-osc777-$STAMP
# The m1 leg's throwaway also gets a keys pane (PANE_KEYS).
KEYS_FLAG=()
[ "$LEG" = m1 ] && KEYS_FLAG=(--keys)
# remote_ta CMD [ARGS…]: scripts/remote-throwaway.sh for this leg's throwaway
remote_ta() {
  local cmd=$1
  shift
  REMOTE=$IWEZ_REMOTE_SSH "$ROOT/scripts/remote-throwaway.sh" "$cmd" --name "$NAME" "$@"
}
# ta CMD [ARGS…]: the leg's throwaway script (throwaway.sh on this Mac, remote-throwaway.sh for
# the remote host) for its read-only `query` and `get-text` commands
ta() {
  local cmd=$1
  shift
  if [ "$WHERE" = mac ]; then "$ROOT/scripts/throwaway.sh" "$cmd" --name "$NAME" "$@"; else remote_ta "$cmd" "$@"; fi
}
# throwaway_absent: true when the leg's throwaway directory does not exist yet
throwaway_absent() {
  local out
  if [ "$WHERE" = mac ]; then
    ! { [ -e "$D" ] || [ -L "$D" ]; }
  else
    out=$(bounded 60 remote_ta status 2>&1) && return 1
    case $out in *"$D does not exist"*) return 0 ;; esac
    refuse "cannot tell whether $D exists on $IWEZ_REMOTE_SSH: $out"
  fi
}
# throwaway_up: starts the throwaway with its fixture panes and signals pane; sets TA_HOST,
# TA_PORT, TA_USER, TA_SOCK, TA_HOST_KEY and the PANE_* ids (PANE_SIGNALS included)
throwaway_up() {
  THROWAWAY_UP=1
  TA_SOCK=$D/sock
  if [ "$WHERE" = mac ]; then
    TA_HOST=$(ipconfig getifaddr en0 || true)
    [ -n "$TA_HOST" ] || refuse "en0 has no address: the $DEVICE_NAME reaches the Mac throwaway over the LAN"
    TA_PORT=$MAC_THROWAWAY_PORT
    TA_USER=$(id -un)
    bounded 180 "$ROOT/scripts/throwaway.sh" up --name "$NAME" --sshd "$TA_PORT" --lan ${KEYS_FLAG[@]+"${KEYS_FLAG[@]}"} >"$RUN/throwaway.log" 2>&1 || return 1
    # shellcheck source=/dev/null
    . "$D/panes.env"
    # The steps run in the order the leg asks for them; each waits for the go-file.
    PANE_SIGNALS=$(bounded 30 env -u WEZTERM_UNIX_SOCKET -u WEZTERM_CONFIG_FILE WEZTERM_UNIX_SOCKET="$D/sock" HOME="$D/home" \
      /opt/homebrew/bin/wezterm --config-file "$D/wezterm.lua" cli --no-auto-start spawn --new-window --workspace signals -- \
      /usr/bin/perl "$D/fixtures/signals.pl" --go "$D/signals.go" wait bell wait "osc9:$OSC9_TEXT" \
      wait "osc777:iWez:$OSC777_BODY" wait progress:set:42 wait progress:clear)
  else
    TA_HOST=$IWEZ_REMOTE_HOST
    TA_PORT=$REMOTE_THROWAWAY_PORT
    TA_USER=$IWEZ_REMOTE_USER
    bounded 300 remote_ta up --port "$TA_PORT" ${KEYS_FLAG[@]+"${KEYS_FLAG[@]}"} >"$RUN/throwaway.log" 2>&1 || return 1
    eval "$(grep -E '^PANE_[A-Z_]+=[0-9]+$' "$RUN/throwaway.log")"
  fi
  TA_HOST_KEY=$(sed -n 's/^host-key //p' "$RUN/throwaway.log" | tail -n 1)
  [[ $TA_HOST_KEY == SHA256:* ]] && [[ ${PANE_SIGNALS:-} =~ ^[0-9]+$ ]] && [[ ${PANE_RELAY_BUSY:-} =~ ^[0-9]+$ ]] &&
    { [ "$LEG" != m1 ] || [[ ${PANE_KEYS:-} =~ ^[0-9]+$ ]]; }
}
# throwaway_add_key LINE: authorizes LINE in the throwaway's authorized_keys only
throwaway_add_key() {
  if [ "$WHERE" = mac ]; then
    bounded 30 "$ROOT/scripts/throwaway.sh" add-key --name "$NAME" "$1" >>"$RUN/throwaway.log" 2>&1 &&
      grep -qF "$(awk '{ print $2 }' <<<"$1")" "$D/authorized_keys"
  else
    bounded 60 remote_ta add-key "$1" >>"$RUN/throwaway.log" 2>&1 &&
      grep -Eq 'remote-throwaway: (already )?authorized: ' "$RUN/throwaway.log"
  fi
}
# throwaway_signal STEP: the signals pane writes STEP (signals.pl syntax); true once it has
throwaway_signal() {
  local i
  if [ "$WHERE" = mac ]; then
    for ((i = 0; i < 40; i++)); do [ -e "$D/signals.go" ] || break; sleep 0.5; done
    [ -e "$D/signals.go" ] && return 1
    touch "$D/signals.go"
  else
    bounded 90 remote_ta signal "$1" >>"$RUN/throwaway.log" 2>&1 &&
      grep -q "^signal pane $PANE_SIGNALS step $(printf '%s' "$1" | sed 's/[.+*?(){}|$]/[&]/g')\$" "$RUN/throwaway.log"
  fi
}
throwaway_down() {
  if [ "$WHERE" = mac ]; then
    [ -f "$D/mux.log" ] && cp "$D/mux.log" "$RUN/throwaway-mux.log"
    [ -f "$D/sshd.log" ] && cp "$D/sshd.log" "$RUN/throwaway-sshd.log"
    "$ROOT/scripts/throwaway.sh" down --name "$NAME" >>"$RUN/throwaway.log" 2>&1
  else
    bounded 120 remote_ta down >>"$RUN/throwaway.log" 2>&1
  fi
}

cleanup() {
  local status=$?
  set +e
  echo "== cleanup $(date +%T)"
  stop_tree "${SAMPLER_PID:-}"
  local left pid
  left=$(leftover_samplers)
  if [ -n "$left" ]; then
    verdict FAIL cleanup/samplers "query sample processes of ${NAME:-} still running: $(printf '%s' "$left" | tr '\n' ';')"
    for pid in $(printf '%s\n' "$left" | awk '{ print $1 }'); do stop_tree "$pid"; done
  fi
  [ -z "${XCTRACE_PID:-}" ] || kill -INT "$XCTRACE_PID" 2>/dev/null
  # Only this session's own app logs and PDU traces: the kept install (M0-3) still holds earlier
  # runs' files, including logs of read-only sessions with the user's real mux.
  if [ "$INSTALLED" = 1 ] && pull_docs; then
    rm -rf "$RUN/Documents"
    mkdir -p "$RUN/Documents/logs" "$RUN/Documents/traces"
    local f base
    for f in "$DOCS"/logs/app-*.log "$DOCS"/traces/pdu-*.log; do
      [ -f "$f" ] || continue
      base=$(basename "$f")
      case " $LOGS_BEFORE $TRACES_BEFORE " in *" $base "*) continue ;; esac
      cp "$f" "$RUN/Documents/$(basename "$(dirname "$f")")/"
    done
    [ -f "$DOCS/iwez-pubkey.txt" ] && cp "$DOCS/iwez-pubkey.txt" "$RUN/Documents/"
  fi
  rm -rf "$PULL" "$RUN/.hosts" "$RUN/.acks" "$APP_COPY"
  console_stop
  if [ "$LEG" != remote-readonly ]; then
    "$ROOT/scripts/run-artifacts.sh" keep "$RUN" "$SUMMARY_DIR" ||
      echo "WARNING: copying the evidence from $RUN to $SUMMARY_DIR failed"
  fi
  # Structural guard: no file recording a session with a non-throwaway socket stays in the
  # repository; such a file is moved to the private results directory instead.
  local bad dest
  for bad in $("$ROOT/scripts/real-mux-guard.sh" "$RUN" "$SUMMARY_DIR" 2>/dev/null); do
    case $bad in "$ROOT"/*) ;; *) continue ;; esac
    dest=$PRIVATE_ROOT/quarantine-$STAMP/${bad#"$ROOT"/}
    mkdir -p "$(dirname "$dest")" && mv "$bad" "$dest" &&
      echo "note: moved $bad out of the repository to $dest (it records a real-mux session)" | tee -a "$SUMMARY"
  done
  if [ "$THROWAWAY_UP" = 1 ]; then
    throwaway_down || echo "WARNING: taking the $WHERE throwaway $D down failed; see $RUN/throwaway.log"
  fi
  if [ "$status" = 2 ] && [ -n "$LEG_PARKED" ]; then
    echo "RESULT: PARKED $LEG_PARKED ($FAILS failed checks before it)" | tee -a "$SUMMARY"
  elif [ "$status" = 2 ] && [ "$FAILS" = 0 ]; then
    echo "RESULT: REFUSED" | tee -a "$SUMMARY"
  elif [ "$FAILS" = 0 ] && [ "$status" = 0 ]; then
    echo "RESULT: PASS" | tee -a "$SUMMARY"
  else
    echo "RESULT: FAIL ($FAILS failed checks, exit $status)" | tee -a "$SUMMARY"
    [ "$status" = 0 ] && status=1
  fi
  echo "== summary: $SUMMARY"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------- preflight, build, install
bounded 60 xcrun devicectl list devices >"$RUN/devices.txt" 2>&1
grep "$UDID" "$RUN/devices.txt" | grep -Eq '[[:space:]]connected([[:space:]]|$)' ||
  refuse "the $DEVICE_NAME $UDID is not connected in 'xcrun devicectl list devices' (see $RUN/devices.txt)"

if [ "$LEG" != remote-readonly ] && [ "$BUILD" = yes ]; then
  echo "== signed $CONFIGURATION build $(date +%T) (waits for /tmp/iwez-build.lock)"
  if ! bounded 10800 make -C "$ROOT" ios-device CONFIGURATION="$CONFIGURATION" >"$RUN/build.log" 2>&1; then
    grep -E 'error:|BUILD FAILED' "$RUN/build.log" | tail -n 20
    refuse "the signed build failed; see $RUN/build.log"
  fi
fi
[ -d "$APP" ] || refuse "missing $APP (scripts/device-session.sh throwaway, m1 or benchmark builds it)"
mkdir -p "$APP_COPY" && ditto "$APP" "$APP_COPY/iWez.app" || refuse "cannot copy $APP to $APP_COPY"
# A copy taken while another build was writing $APP fails the signature check.
codesign --verify --deep --strict "$APP_COPY/iWez.app" >"$RUN/.codesign.log" 2>&1 ||
  refuse "the copy of $APP does not pass codesign --verify (another build may have been writing it; see $RUN/.codesign.log)"
echo "app $APP copied to $APP_COPY/iWez.app"
BUILT_APP=$APP
APP=$APP_COPY/iWez.app
CDHASH=$(codesign -dvvv "$APP" 2>&1 | sed -n 's/^CDHash=//p' | head -n 1)
[ -n "$CDHASH" ] || refuse "cannot read the CDHash of $APP (codesign -dvvv)"
echo "app $APP cdhash=$CDHASH"
# The phone installs only a build whose provisioning profile lists it (make ios-device registers
# connected devices with -allowProvisioningDeviceRegistration).
if [ "$DEVICE" = phone ]; then
  PROFILE_TEXT=$(security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null)
  [[ $PROFILE_TEXT == *"<string>$UDID</string>"* ]] ||
    refuse "the provisioning profile of $APP does not list the iPhone $UDID: rebuild with \`make ios-device\` while the phone is connected"
fi

case $LEG in
  remote-readonly)
    PROOF=$PROOFS/$CDHASH
    grep -qx 'result=PASS' "$PROOF" 2>/dev/null ||
      refuse "no passing throwaway PDU-trace check for build $CDHASH ($PROOF): run the throwaway or m1 leg with this build first (DESIGN §4.3)"
    echo "trace proof: $(tr '\n' ' ' <"$PROOF")"
    SEED_ID=$REMOTE_SEED_ID
    ;;
  benchmark)
    SEED_ID=$THROWAWAY_SEED_ID
    ;;
  *)
    SEED_ID=$THROWAWAY_SEED_ID
    throwaway_absent ||
      refuse "$D already exists on $WHERE (another session, or a stale throwaway: scripts/$([ "$WHERE" = mac ] && echo "throwaway.sh" || echo "remote-throwaway.sh") down --name $NAME)"
    ;;
esac
[ -x "$ROOT/scripts/m1-exercise-check.sh" ] || refuse "missing scripts/m1-exercise-check.sh"
[ "$LEG" != m2 ] || { [ -x "$ROOT/scripts/m2-exercise-check.sh" ] && [ -x "$ROOT/scripts/m2-fixtures.sh" ]; } ||
  refuse "missing scripts/m2-exercise-check.sh or scripts/m2-fixtures.sh"
[ "$LEG" != m3 ] || { [ -x "$ROOT/scripts/m3-exercise-check.sh" ] && [ -x "$ROOT/scripts/m2-fixtures.sh" ]; } ||
  refuse "missing scripts/m3-exercise-check.sh or scripts/m2-fixtures.sh"

# Fallback only: when the installed app's host records cannot be read, the app is removed before
# the new build goes on. Readable records need no uninstall: the first launch's -iwez.seedOnly
# removes every record but this leg's before anything connects (checked below).
UNINSTALL_WHY=""
OTHER_HOSTS=""
app_installed
case $? in
  0)
    if IDS=$(installed_host_ids); then
      OTHER_HOSTS=$(printf '%s\n' "$IDS" | grep -v -x -e "$SEED_ID" -e '' | tr '\n' ' ')
      echo "installed app's host records: $(printf '%s' "$IDS" | tr '\n' ' ')(removed at the first launch: ${OTHER_HOSTS:-none})"
    else
      UNINSTALL_WHY="its host records cannot be read (see $RUN/.hosts.log)"
    fi
    ;;
  1) ;;
  *) refuse "cannot tell whether $BUNDLE is installed (devicectl device info apps; see $RUN/.apps.log)" ;;
esac
if [ -n "$UNINSTALL_WHY" ]; then
  echo "== uninstalling the installed app first: $UNINSTALL_WHY"
  bounded 180 xcrun devicectl device uninstall app --device "$UDID" "$BUNDLE" >"$RUN/uninstall.log" 2>&1 ||
    refuse "uninstalling $BUNDLE failed; see $RUN/uninstall.log"
fi
if ! bounded "$DEVICECTL_INSTALL_SECS" xcrun devicectl device install app --device "$UDID" "$APP" >"$RUN/install.log" 2>&1; then
  refuse "installing $APP failed; see $RUN/install.log"
fi
verdict PASS install "cdhash=$CDHASH${UNINSTALL_WHY:+ (uninstalled first: $UNINSTALL_WHY)}${OTHER_HOSTS:+ (kept installed; other host records to remove: $OTHER_HOSTS)}"
INSTALLED=1
if pull_docs; then
  TRACES_BEFORE=" $(cd "$DOCS/traces" 2>/dev/null && ls -1 pdu-*.log 2>/dev/null | tr '\n' ' ')"
  LOGS_BEFORE=" $(cd "$DOCS/logs" 2>/dev/null && ls -1 app-*.log 2>/dev/null | tr '\n' ' ')"
fi

# ---------------------------------------------------------------- device key
# The first launch seeds this leg's record with empty SSH fields (not set up, so nothing
# connects) and -iwez.seedOnly YES (every other record removed). Throwaway, m1 and benchmark legs:
# an explicit pane that no host has (a run-scoped option);
# remote-readonly: no openPane at all.
case $LEG in
  throwaway) LEG_ALIAS=m0dev ;;
  m1) LEG_ALIAS=m1dev ;;
  m2) LEG_ALIAS=m2dev ;;
  m3) LEG_ALIAS=m3dev ;;
  benchmark) LEG_ALIAS=benchmark ;;
  *) LEG_ALIAS=remote ;;
esac
PLACEHOLDER_SEED=$(printf '{"id":"%s","alias":"%s","sshHost":"","user":"","socketPath":""}' "$SEED_ID" "$LEG_ALIAS")
FIRST_ARGS=(-iwez.seedHost "$PLACEHOLDER_SEED" -iwez.seedOnly YES)
[ "$LEG" = remote-readonly ] || FIRST_ARGS+=(-iwez.openPane "$NO_PANE")
launch 01-first-launch "${FIRST_ARGS[@]}"
for ((i = 0; i < 20; i++)); do
  refresh_log
  [ -s "$DOCS/iwez-pubkey.txt" ] && [ -n "$(first_match "$LOG" 'IWEZ key ')" ] && break
  sleep 3
done
KEY_LINE=$(head -n 1 "$DOCS/iwez-pubkey.txt" 2>/dev/null)
KEY_EVENT=$(first_match "$LOG" 'IWEZ key ')
KEY_KIND=$(kv "$KEY_EVENT" kind)
if [[ $KEY_LINE == "ecdsa-sha2-nistp256 AAAA"* ]] && [ "$KEY_KIND" = secure-enclave ]; then
  printf '%s\n' "$KEY_LINE" >"$RUN/device.pub"
  verdict PASS key "kind=$KEY_KIND created=$(kv "$KEY_EVENT" created) line=$KEY_LINE"
else
  verdict FAIL key "want a secure-enclave authorized_keys line; got kind=${KEY_KIND:-none} (${KEY_EVENT:-no IWEZ key line})"
  exit 1
fi
KEY_BLOB=$(awk '{ print $2 }' <<<"$KEY_LINE")
wait_for 'IWEZ (seed|seed-error|seed-ignored|startup-failed) ' 30
SEED_LINE=$(first_match "$LOG" 'IWEZ seed host=')
sleep 5
refresh_log
if [ "$(kv "$SEED_LINE" seed_only)" = yes ] && [ "$(kv "$SEED_LINE" hosts)" = 1 ] && [ "$(kv "$SEED_LINE" ids)" = "$SEED_ID" ] &&
  [ -z "$(first_match "$LOG" 'IWEZ config host=')" ]; then
  verdict PASS host-records "only this leg's record is left, not set up, nothing connected: ${SEED_LINE#*IWEZ }"
else
  verdict FAIL host-records "want seed_only=yes hosts=1 ids=$SEED_ID and no connection: ${SEED_LINE:-$(first_match "$LOG" 'IWEZ (seed|startup)' | ev)}; $(first_match "$LOG" 'IWEZ config host=' | ev 120)"
  exit 1
fi

# check_snapshot_cold_start: the launch in LOG restored the snapshot the lifecycle cycles' last
# background saved (§6.4: saved on sceneDidEnterBackground). When the iPhone parked the lifecycle
# (PHONE_LIFECYCLE_PARKED), no background ran to save one, so the check is not judged: an INFO line.
check_snapshot_cold_start() {
  if [ "$PHONE_LIFECYCLE_PARKED" = yes ]; then
    info snapshot/cold-start "not judged: lifecycle parked on the phone (no background ran to save a snapshot, §6.4); $(first_match "$LOG" 'IWEZ snapshot ' | ev)"
  elif [ -n "$(first_match "$LOG" 'IWEZ snapshot restored ')" ]; then
    verdict PASS snapshot/cold-start "$(first_match "$LOG" 'IWEZ snapshot restored ' | ev)"
  else
    verdict FAIL snapshot/cold-start "no snapshot restored at this launch: $(first_match "$LOG" 'IWEZ snapshot ' | ev)"
  fi
}

# ---------------------------------------------------------------- throwaway leg
throwaway_leg() {
  local model missing others from p alias=m0dev common seed terminal_console

  echo "== throwaway on $WHERE $(date +%T)"
  if ! throwaway_up; then
    verdict FAIL throwaway "the $WHERE throwaway did not come up with a host key and fixture panes; see throwaway.log"
    exit 1
  fi
  if throwaway_add_key "$KEY_LINE"; then
    verdict PASS throwaway "$WHERE: $D sshd $TA_HOST:$TA_PORT host-key $TA_HOST_KEY; key authorized only in $D/authorized_keys; signals pane $PANE_SIGNALS"
  else
    verdict FAIL throwaway "the device key could not be authorized in $D/authorized_keys on $WHERE; see throwaway.log"
    exit 1
  fi

  seed=$(printf '{"id":"%s","alias":"%s","sshHost":"%s","port":%d,"user":"%s","pinnedHostKey":"%s","socketPath":"%s"}' \
    "$THROWAWAY_SEED_ID" "$alias" "$TA_HOST" "$TA_PORT" "$TA_USER" "$TA_HOST_KEY" "$TA_SOCK")
  common=(-iwez.seedHost "$seed" -iwez.seedOnly YES -iwez.pduTrace YES)

  # Board
  launch 02-board "${common[@]}" -iwez.openPane "$NO_PANE"
  check_config board "$alias" "$TA_HOST" "$TA_PORT" "$TA_SOCK" "$TA_HOST_KEY" "$NO_PANE"
  wait_live "$alias"
  if [ -n "$(first_match "$LOG" "IWEZ state host=$alias live")" ]; then
    verdict PASS board/live "$(first_match "$LOG" "IWEZ state host=$alias live" | ev)"
  else
    verdict FAIL board/live "not live: $(last_match "$LOG" "IWEZ state host=$alias " | ev 200)"
    exit 1
  fi
  wait_for "IWEZ model host=$alias .*panes=" 30
  model=$(last_match "$LOG" "IWEZ model host=$alias ")
  missing=""
  for p in "$PANE_DEFAULT" "$PANE_IWEZ_MASTER" "$PANE_RELAY_AGENT" "$PANE_RELAY_BUSY" "$PANE_STATUS_SPINNER" "$PANE_NOTES_MASTER" "$PANE_SIGNALS"; do
    listed "$p" "$(kv "$model" panes)" || missing+=" $p"
  done
  if [ -n "$model" ] && [ -z "$missing" ]; then verdict PASS board/model "${model#*IWEZ }"; else verdict FAIL board/model "missing panes:${missing:- (no model line)}"; fi
  if wait_for "IWEZ signer sign .*kind=secure-enclave" 10; then
    verdict PASS board/signer "$(first_match "$LOG" 'IWEZ signer sign ' | ev)"
  else
    verdict FAIL board/signer "no Secure Enclave signature in the log"
  fi
  shot 02-board

  # Activity marks: each signal written in the signals pane only, while the Board shows.
  signal() {
    local name=$1 step=$2 want=$3 from line
    refresh_log
    from=$(line_count "$LOG")
    if ! throwaway_signal "$step"; then
      verdict FAIL "activity/$name" "the signals pane did not take step $step; see throwaway.log"
      return
    fi
    if wait_for "IWEZ activity host=$alias pane=$PANE_SIGNALS .*$want" 45 "$from"; then
      line=$(first_match "$LOG" "IWEZ activity host=$alias pane=$PANE_SIGNALS .*$want" "$from")
      verdict PASS "activity/$name" "${line#*IWEZ }"
    else
      verdict FAIL "activity/$name" "no '$want' mark on pane $PANE_SIGNALS within 45 s"
    fi
  }
  signal bell bell 'bell=1 '
  signal osc9 "osc9:$OSC9_TEXT" "notification=$OSC9_TEXT "
  signal osc777 "osc777:iWez:$OSC777_BODY" "notification=$OSC777_BODY "
  signal progress progress:set:42 'progress=percent:42 '
  shot 03-board-marks
  signal progress-clear progress:clear 'progress=none '
  others=$(awk -v host="$alias" -v pane="$PANE_SIGNALS" '
    /IWEZ activity / {
      delete f
      for (i = 1; i <= NF; i++) if (split($i, kv, "=") >= 2) f[kv[1]] = substr($i, length(kv[1]) + 2)
      if (f["host"] == host && f["pane"] != pane && (f["bell"] == "1" || f["notification"] != "-" || f["progress"] != "none")) print
    }' "$LOG")
  if [ -z "$others" ]; then
    verdict PASS activity/only-that-pane "no other pane got a bell, notification or progress"
  else
    verdict FAIL activity/only-that-pane "$(printf '%s' "$others" | head -n 3 | tr '\n' ';')"
  fi

  # Lifecycle: background past the grace, then foreground, LIFECYCLE_CYCLES times.
  lifecycle_cycles lifecycle "$alias" foreground

  # Terminal on the busy pane.
  # On the iPhone devicectl stays attached, so phone_skip_background's console_stop ends the app.
  if [ "$DEVICE" = phone ]; then terminal_console=yes; else terminal_console=no; fi
  LAUNCH_CONSOLE=$terminal_console launch 04-terminal-busy "${common[@]}" -iwez.openPane "$PANE_RELAY_BUSY"
  check_config terminal "$alias" "$TA_HOST" "$TA_PORT" "$TA_SOCK" "$TA_HOST_KEY" "$PANE_RELAY_BUSY"
  if wait_for "IWEZ frame pane=$PANE_RELAY_BUSY n=" 90; then
    sleep 4
    refresh_log
    verdict PASS terminal/frames "$(last_match "$LOG" "IWEZ frame pane=$PANE_RELAY_BUSY n=" | ev)"
  else
    verdict FAIL terminal/frames "no frame for pane $PANE_RELAY_BUSY: $(last_match "$LOG" "IWEZ (state|subscribe) host=$alias " | ev)"
  fi
  check_snapshot_cold_start
  shot 04-terminal-busy
  close_gracefully terminal/close

  pull_docs
  check_traces throwaway
  record_proof
}

# ---------------------------------------------------------------- remote-readonly leg
remote_leg() {
  local seed args pane_expect=none status left model started
  # Read-only: counts the lines of the remote host's authorized_keys whose key blob is this app's key, and
  # those carrying this device's key comment. The file is never edited here.
  local comment counts exact same_device
  comment=${KEY_LINE##* }
  echo "== is this exact key authorized on the remote host? (read-only: ssh $IWEZ_REMOTE_SSH awk ~/.ssh/authorized_keys)"
  counts=$(bounded 40 ssh -o BatchMode=yes -o ConnectTimeout=15 "$IWEZ_REMOTE_SSH" \
    "awk -v b=$(printf %q "$KEY_BLOB") -v c=$(printf %q "$comment") '\$2 == b { m++ } index(\$0, \" \" c) { d++ } END { print m + 0, d + 0 }' .ssh/authorized_keys")
  [[ $counts =~ ^[0-9]+\ [0-9]+$ ]] ||
    refuse "could not read the remote host's authorized_keys over ssh $IWEZ_REMOTE_SSH (got '${counts}'); not connecting"
  exact=${counts% *}
  same_device=${counts#* }
  if [ "$exact" -ge 1 ]; then
    verdict PASS remote/key-authorized "the remote host's authorized_keys lists this exact key ($exact line(s)); $same_device line(s) carry $comment"
  elif [ "$same_device" -ge 1 ]; then
    refuse "the remote host's authorized_keys has $same_device line(s) for $comment but not this key: the key changed (reinstall?). This script never adds a second line; replace that line with: $KEY_LINE"
  else
    refuse "the remote host's authorized_keys does not list this device key; authorize this line there first: $KEY_LINE"
  fi

  seed=$(printf '{"id":"%s","alias":"remote","sshHost":"%s","port":22,"user":"%s","pinnedHostKey":"%s","socketPath":"%s"}' \
    "$REMOTE_SEED_ID" "$IWEZ_REMOTE_HOST" "$IWEZ_REMOTE_USER" "$HOST_KEY" "$REAL_SOCK")
  args=(-iwez.seedHost "$seed" -iwez.seedOnly YES -iwez.pduTrace YES)
  if [ -n "$OPEN_PANE" ]; then
    args+=(-iwez.openPane "$OPEN_PANE")
    pane_expect=$OPEN_PANE
  fi
  started=$SECONDS
  launch 02-remote "${args[@]}"
  check_config remote remote "$IWEZ_REMOTE_HOST" 22 "$REAL_SOCK" "$HOST_KEY" "$pane_expect"
  if wait_for "IWEZ state host=remote live" 60; then
    verdict PASS remote/live "$(first_match "$LOG" 'IWEZ state host=remote live' | ev)"
  else
    verdict FAIL remote/live "not live within 60 s: $(last_match "$LOG" 'IWEZ state host=remote ' | ev 200)"
  fi
  wait_for "IWEZ model host=remote " 30
  model=$(last_match "$LOG" 'IWEZ model host=remote ')
  if [ -n "$model" ]; then verdict PASS remote/model "${model#*IWEZ }"; else verdict FAIL remote/model "no model line"; fi
  if [ -n "$(first_match "$LOG" 'IWEZ signer sign .*kind=secure-enclave')" ]; then
    verdict PASS remote/signer "$(first_match "$LOG" 'IWEZ signer sign ' | ev)"
  else
    verdict FAIL remote/signer "no Secure Enclave signature in the log"
  fi
  left=$((started + HOLD_SECONDS - SECONDS))
  [ "$left" -le 0 ] || sleep "$left"
  refresh_log
  if [ -z "$OPEN_PANE" ]; then
    if [ -z "$(first_match "$LOG" 'IWEZ subscribe host=remote ')" ]; then
      verdict PASS remote/board-only "no pane subscribed: read-only glance of the Board"
    else
      verdict FAIL remote/board-only "a pane was subscribed without --open-pane: $(first_match "$LOG" 'IWEZ subscribe host=remote ' | ev)"
    fi
  elif [ -n "$(first_match "$LOG" "IWEZ frame pane=$OPEN_PANE n=")" ]; then
    verdict PASS remote/open-pane "$(last_match "$LOG" "IWEZ frame pane=$OPEN_PANE n=" | ev)"
  else
    verdict FAIL remote/open-pane "no frame for pane $OPEN_PANE"
  fi
  shot 02-remote
  close_gracefully remote/close
  pull_docs
  check_traces remote
}

# record_proof: when every trace check of the leg passed (TRACE_OK), records PROOFS/<CDHash>, the
# §4.3 trace proof remote-readonly needs
record_proof() {
  if [ "$TRACE_OK" = yes ]; then
    mkdir -p "$PROOFS"
    {
      echo "cdhash=$CDHASH"
      echo "app=$BUILT_APP"
      echo "leg=$LEG"
      echo "run=$RUN"
      echo "traces=$(ls "$RUN/traces"/*.log 2>/dev/null | wc -l | tr -d ' ')"
      echo "result=PASS"
    } >"$PROOFS/$CDHASH"
    verdict PASS trace-proof "recorded $PROOFS/$CDHASH: remote-readonly may run this build"
  else
    verdict FAIL trace-proof "not recorded: a trace check failed"
  fi
}

# ---------------------------------------------------------------- m1 leg
# The pauses the exercise dwells in on every device; the iPad (regular width) adds split-view
M1_PAUSES="keyboard-up paste-confirm accessory-docked key-row composer copy-sheet actions-menu"
[ "$DEVICE" = ipad ] && M1_PAUSES+=" split-view"
# The m1 checker's device flag: --ipad on the iPad, none on the iPhone
M1_CHECK_FLAGS=()
[ "$DEVICE" = ipad ] && M1_CHECK_FLAGS=(--ipad)
SAMPLER_PID=""
# The longest wait of each exercise pause for its acknowledgement (-iwez.exercisePauseMs): more
# than a bounded screenshot (60 s) and a bounded acknowledgement copy (60 s) take together
EXERCISE_PAUSE_MS=150000
# ack_pause STATE: acknowledges STATE's screenshot by copying a file to
# Documents/exercise-ack-STATE in the app's data container, which ends the app's pause. Each copy
# has new content: devicectl skips files it considers unmodified.
ack_pause() {
  local src
  [[ $1 =~ ^[a-z][a-z-]*$ ]] || { echo "cannot acknowledge pause '$1'"; return 1; }
  mkdir -p "$RUN/.acks"
  src=$RUN/.acks/exercise-ack-$1
  printf '%s %s\n' "$1" "$(date +%s)" >"$src"
  bounded 60 xcrun devicectl device copy to --device "$UDID" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --source "$src" --destination "Documents/exercise-ack-$1" >>"$RUN/.acks.log" 2>&1 ||
    echo "acknowledging pause $1 failed: $(tail -n 1 "$RUN/.acks.log")"
}
# mux_final LABEL DIR CMD…: appends CMD's output (the throwaway's `query final`) to
# DIR/mux-samples.txt; LABEL/mux-final fails with CMD's exit status, output and stderr when it
# printed no `final <ms> list <json>` and `final <ms> clients <json>` line
mux_final() {
  local label=$1 dir=$2 status
  shift 2
  bounded 90 "$@" >"$dir/mux-final.txt" 2>"$dir/mux-final.err"
  status=$?
  cat "$dir/mux-final.txt" >>"$dir/mux-samples.txt"
  cat "$dir/mux-final.err" >>"$dir/mux-samples.err"
  awk '$1 == "final" && $3 == "list" && $4 != "null" { l = 1 } $1 == "final" && $3 == "clients" && $4 != "null" { c = 1 }
    END { exit !(l && c) }' "$dir/mux-final.txt" ||
    verdict FAIL "$label/mux-final" "query final (exit $status) printed no final list and clients line; stdout: $(head -c 300 "$dir/mux-final.txt" | tr '\n' ' ') stderr: $(tail -n 5 "$dir/mux-final.err" | tr '\n' ' ')"
}
m1_leg() {
  local alias=m1dev seed common dir=$RUN/m1 src line key state seen=" " deadline v name detail cfg rel finished

  echo "== m1 throwaway on $WHERE $(date +%T)"
  if ! throwaway_up; then
    verdict FAIL throwaway "the $WHERE throwaway did not come up with a host key, fixture panes and a keys pane; see throwaway.log"
    exit 1
  fi
  if throwaway_add_key "$KEY_LINE"; then
    verdict PASS throwaway "$WHERE: $D sshd $TA_HOST:$TA_PORT host-key $TA_HOST_KEY; key authorized only in $D/authorized_keys; keys pane $PANE_KEYS"
  else
    verdict FAIL throwaway "the device key could not be authorized in $D/authorized_keys on $WHERE; see throwaway.log"
    exit 1
  fi
  seed=$(printf '{"id":"%s","alias":"%s","sshHost":"%s","port":%d,"user":"%s","pinnedHostKey":"%s","socketPath":"%s"}' \
    "$THROWAWAY_SEED_ID" "$alias" "$TA_HOST" "$TA_PORT" "$TA_USER" "$TA_HOST_KEY" "$TA_SOCK")
  common=(-iwez.seedHost "$seed" -iwez.seedOnly YES -iwez.pduTrace YES)

  # The mux, every 0.5 s from before the launch, through the throwaway's own read-only query.
  mkdir -p "$dir"
  ta query sample 2400 >"$dir/mux-samples.txt" 2>"$dir/mux-samples.err" &
  SAMPLER_PID=$!
  sleep 3
  # -iwez.hardwareKeyboard NO: a keyboard paired with the device would hide the accessory bar (§7.5);
  # the exercise verifies the docked bar and the soft-keyboard path.
  LAUNCH_CONSOLE=yes launch 02-m1 "${common[@]}" -iwez.openPane "$PANE_KEYS" -iwez.exercise m1 \
    -iwez.exercisePauseMs "$EXERCISE_PAUSE_MS" -iwez.hardwareKeyboard NO
  check_config m1 "$alias" "$TA_HOST" "$TA_PORT" "$TA_SOCK" "$TA_HOST_KEY" "$PANE_KEYS"
  wait_live "$alias"
  if [ -n "$(first_match "$LOG" "IWEZ state host=$alias live")" ]; then
    verdict PASS m1/live "$(first_match "$LOG" "IWEZ state host=$alias live" | ev)"
  else
    verdict FAIL m1/live "not live: $(last_match "$LOG" "IWEZ state host=$alias " | ev 200)"
  fi

  # Each pause, as soon as the console (else a pull) shows it: a screenshot, then its
  # acknowledgement, which lets the app go on. Pauses logged before `exercise done` was seen are
  # all handled before the loop ends.
  deadline=$((SECONDS + 1800))
  while :; do
    src=$(live_log)
    finished=$(first_match "$src" 'IWEZ exercise done ')
    while IFS= read -r line; do
      state=$(kv "$line" state)
      key="$(kv "$line" t_ms):$state"
      case $seen in *" $key "*) continue ;; esac
      seen+="$key "
      [ "$src" = "$LOG" ] || sleep 0.8
      shot "m1-pause-$state"
      ack_pause "$state"
    done < <(grep 'IWEZ exercise pause ' "$src" 2>/dev/null)
    [ -z "$finished" ] || break
    [ $SECONDS -lt $deadline ] || break
    sleep 0.3
  done
  info m1/log-source "pause lines read from $(basename "$src") ($([ "$src" = "$LOG" ] && echo "pulled app log, every 3 s" || echo "devicectl --console"))"
  # The final state, while the app is still connected (its client shows in list-clients).
  sleep 2
  stop_tree "$SAMPLER_PID"
  SAMPLER_PID=""
  mux_final m1 "$dir" ta query final
  bounded 90 ta get-text --pane "$PANE_KEYS" --start-line -3500 >"$dir/keys-text.txt" 2>&1
  shot m1-done
  refresh_log
  [ -n "$(first_match "$LOG" 'IWEZ exercise done ')" ] ||
    verdict FAIL m1/exercise "no 'exercise done' within 1800 s: $(last_match "$LOG" 'IWEZ exercise ' | ev)"
  "$ROOT/scripts/m1-exercise-check.sh" --log "$LOG" --mux "$dir/mux-samples.txt" --keys-text "$dir/keys-text.txt" \
    --keys-pane "$PANE_KEYS" ${M1_CHECK_FLAGS[@]+"${M1_CHECK_FLAGS[@]}"} >"$dir/check.txt" 2>&1
  while read -r v name detail; do
    case $v in PASS | FAIL) verdict "$v" "m1/$name" "$detail" ;; esac
  done <"$dir/check.txt"
  grep -Eq '^(PASS|FAIL) ' "$dir/check.txt" ||
    verdict FAIL m1/check "m1-exercise-check.sh printed no verdict: $(head -n 3 "$dir/check.txt" | tr '\n' ' ')"
  for state in $M1_PAUSES; do
    if [ -s "$RUN/m1-pause-$state.png" ]; then
      verdict PASS "m1/shot/$state" "m1-pause-$state.png"
    else
      verdict FAIL "m1/shot/$state" "no screenshot: the pause was not logged, or the screenshot failed"
    fi
  done

  # The exercise's trace goes to check_traces with its own expected PDU list.
  cfg=$(first_match "$LOG" "IWEZ config host=$alias ")
  EXERCISE_TRACE=$(basename "$(kv "$cfg" pdu_trace)")
  rel=$(kv "$(first_match "$LOG" 'IWEZ exercise expected ')" path)
  rel=${rel#Documents/}
  if [ -n "$rel" ] && [[ $rel != *..* ]] && [ -f "$DOCS/$rel" ]; then
    cp "$DOCS/$rel" "$dir/"
    EXERCISE_EXPECT=$dir/$(basename "$rel")
  else
    EXERCISE_EXPECT=$dir/missing-expected-list
  fi

  # LIFECYCLE_CYCLES background/foreground cycles; the last leaves the app in the background with
  # its connection closed, so the trace is complete when it is pulled.
  lifecycle_cycles m1 "$alias" background
  pull_docs
  check_traces m1
  record_proof
  console_stop
}

# ---------------------------------------------------------------- m2 leg
# The pauses of the M2 exercise (M2ExerciseStep): a screenshot each. The splits and second-window
# pauses (M2_OPTIONAL_PAUSES) are required on the iPad (their steps must run on a regular-width,
# multi-scene iPad), and on the iPhone only where their steps ran (not skipped).
M2_PAUSES="render selection-menu copy-sheet reader saved-commands accessory-docked split-tab overview"
M2_OPTIONAL_PAUSES="splits second-window"
# The m2 and m3 checkers' --device: pad or phone
if [ "$DEVICE" = ipad ]; then CHECK_DEVICE=pad; else CHECK_DEVICE=phone; fi
# m2_upload_check: the image-paste step's uploaded file on the throwaway's host has the sha256 the
# step logged; then that one file is removed.
m2_upload_check() {
  local line path sha have
  line=$(first_match "$LOG" 'IWEZ exercise step=image-paste ')
  path=$(kv "$line" path)
  sha=$(kv "$line" sha256)
  if ! [[ $path =~ ^(/private)?/tmp/iwez-$NAME/upload/iwez-paste-[A-Za-z0-9._-]+\.png$ ]]; then
    verdict FAIL m2/upload-file "image-paste logged no path under $D/upload: '${path:-none}'"
    return
  fi
  if [ "$WHERE" = mac ]; then
    have=$(shasum -a 256 "$path" 2>/dev/null | awk '{ print $1 }')
    rm -f -- "$path"
  else
    have=$(bounded 60 ssh "$IWEZ_REMOTE_SSH" "sha256sum -- '$path'" 2>/dev/null | awk '{ print $1 }')
    bounded 60 ssh "$IWEZ_REMOTE_SSH" "rm -f -- '$path'" >/dev/null 2>&1
  fi
  if [ -n "$have" ] && [ "$have" = "$sha" ]; then
    verdict PASS m2/upload-file "$WHERE:$path sha256 $have (as logged), removed"
  else
    verdict FAIL m2/upload-file "$WHERE:$path sha256 '${have:-missing}', logged '$sha'"
  fi
}
m2_leg() {
  local alias=m2dev seed common dir=$RUN/m2 src line key state seen=" " deadline v name detail cfg rel finished
  local M2_KEYS="" M2_SPLIT="" M2_MOUSE="" M2_TEXT="" trace pauses

  echo "== m2 throwaway on $WHERE $(date +%T)"
  if ! throwaway_up; then
    verdict FAIL throwaway "the $WHERE throwaway did not come up with a host key and fixture panes; see throwaway.log"
    exit 1
  fi
  if ! throwaway_add_key "$KEY_LINE"; then
    verdict FAIL throwaway "the device key could not be authorized in $D/authorized_keys on $WHERE; see throwaway.log"
    exit 1
  fi
  if ! eval "$(bounded 300 env REMOTE="$IWEZ_REMOTE_SSH" "$ROOT/scripts/m2-fixtures.sh" spawn --name "$NAME" --where "$WHERE" \
    2>>"$RUN/throwaway.log" | grep -E '^M2_[A-Z]+=[0-9]+$')" ||
    ! [[ $M2_KEYS =~ ^[0-9]+$ && $M2_TEXT =~ ^[0-9]+$ && $M2_MOUSE =~ ^[0-9]+$ ]]; then
    verdict FAIL throwaway "scripts/m2-fixtures.sh spawn did not report the m2 panes; see throwaway.log"
    exit 1
  fi
  verdict PASS throwaway "$WHERE: $D sshd $TA_HOST:$TA_PORT host-key $TA_HOST_KEY; key authorized only in $D/authorized_keys; workspace m2: keys $M2_KEYS, split tab $M2_SPLIT, mouse $M2_MOUSE, text $M2_TEXT (80 columns)"
  seed=$(printf '{"id":"%s","alias":"%s","sshHost":"%s","port":%d,"user":"%s","pinnedHostKey":"%s","socketPath":"%s"}' \
    "$THROWAWAY_SEED_ID" "$alias" "$TA_HOST" "$TA_PORT" "$TA_USER" "$TA_HOST_KEY" "$TA_SOCK")
  common=(-iwez.seedHost "$seed" -iwez.seedOnly YES -iwez.pduTrace YES)

  mkdir -p "$dir"
  ta query sample 2400 >"$dir/mux-samples.txt" 2>"$dir/mux-samples.err" &
  SAMPLER_PID=$!
  sleep 3
  # -iwez.hardwareKeyboard NO: a keyboard paired with the device would hide the accessory bar (§7.5).
  LAUNCH_CONSOLE=yes launch 02-m2 "${common[@]}" -iwez.seedUploadDir "$D/upload" -iwez.openPane "$M2_KEYS" -iwez.exercise m2 \
    -iwez.exercisePanes "text=$M2_TEXT,mouse=$M2_MOUSE,split=$M2_SPLIT" \
    -iwez.exercisePauseMs "$EXERCISE_PAUSE_MS" -iwez.hardwareKeyboard NO
  check_config m2 "$alias" "$TA_HOST" "$TA_PORT" "$TA_SOCK" "$TA_HOST_KEY" "$M2_KEYS"
  wait_live "$alias"
  if [ -n "$(first_match "$LOG" "IWEZ state host=$alias live")" ]; then
    verdict PASS m2/live "$(first_match "$LOG" "IWEZ state host=$alias live" | ev)"
  else
    verdict FAIL m2/live "not live: $(last_match "$LOG" "IWEZ state host=$alias " | ev 200)"
  fi

  deadline=$((SECONDS + 1800))
  while :; do
    src=$(live_log)
    finished=$(first_match "$src" 'IWEZ exercise done ')
    while IFS= read -r line; do
      state=$(kv "$line" state)
      key="$(kv "$line" t_ms):$state"
      case $seen in *" $key "*) continue ;; esac
      seen+="$key "
      [ "$src" = "$LOG" ] || sleep 0.8
      shot "m2-pause-$state"
      ack_pause "$state"
    done < <(grep 'IWEZ exercise pause ' "$src" 2>/dev/null)
    [ -z "$finished" ] || break
    [ $SECONDS -lt $deadline ] || break
    sleep 0.3
  done
  info m2/log-source "pause lines read from $(basename "$src") ($([ "$src" = "$LOG" ] && echo "pulled app log, every 3 s" || echo "devicectl --console"))"
  sleep 2
  stop_tree "$SAMPLER_PID"
  SAMPLER_PID=""
  mux_final m2 "$dir" ta query final
  bounded 90 ta get-text --pane "$M2_KEYS" --start-line -3500 >"$dir/keys-text.txt" 2>&1
  bounded 90 ta get-text --pane "$M2_MOUSE" --start-line -3500 >"$dir/mouse-text.txt" 2>&1
  shot m2-done
  refresh_log
  [ -n "$(first_match "$LOG" 'IWEZ exercise done ')" ] ||
    verdict FAIL m2/exercise "no 'exercise done' within 1800 s: $(last_match "$LOG" 'IWEZ exercise ' | ev)"
  m2_upload_check
  pauses=$M2_PAUSES
  for state in $M2_OPTIONAL_PAUSES; do
    if [ "$DEVICE" = ipad ] || grep -q "IWEZ exercise pause state=$state " "$LOG"; then pauses+=" $state"; fi
  done
  for state in $pauses; do
    if [ -s "$RUN/m2-pause-$state.png" ]; then
      verdict PASS "m2/shot/$state" "m2-pause-$state.png"
    else
      verdict FAIL "m2/shot/$state" "no screenshot: the pause was not logged, or the screenshot failed"
    fi
  done

  cfg=$(first_match "$LOG" "IWEZ config host=$alias ")
  EXERCISE_TRACE=$(basename "$(kv "$cfg" pdu_trace)")
  rel=$(kv "$(first_match "$LOG" 'IWEZ exercise expected ')" path)
  rel=${rel#Documents/}
  if [ -n "$rel" ] && [[ $rel != *..* ]] && [ -f "$DOCS/$rel" ]; then
    cp "$DOCS/$rel" "$dir/"
    EXERCISE_EXPECT=$dir/$(basename "$rel")
  else
    EXERCISE_EXPECT=$dir/missing-expected-list
  fi
  # One background past the grace: the connection closes gracefully, so the trace is complete.
  close_gracefully m2/background-close
  pull_docs
  check_traces m2
  trace=$DOCS/traces/$EXERCISE_TRACE
  if [ -z "$EXERCISE_TRACE" ] || [ ! -f "$trace" ]; then
    trace=$dir/missing-trace.log
    : >"$trace"
  fi
  "$ROOT/scripts/m2-exercise-check.sh" --device "$CHECK_DEVICE" --log "$LOG" --mux "$dir/mux-samples.txt" \
    --keys-text "$dir/keys-text.txt" --mouse-text "$dir/mouse-text.txt" --trace "$trace" \
    --keys-pane "$M2_KEYS" --text-pane "$M2_TEXT" \
    >"$dir/check.txt" 2>&1
  while read -r v name detail; do
    case $v in PASS | FAIL) verdict "$v" "m2/$name" "$detail" ;; esac
  done <"$dir/check.txt"
  grep -Eq '^(PASS|FAIL) ' "$dir/check.txt" ||
    verdict FAIL m2/check "m2-exercise-check.sh printed no verdict: $(head -n 3 "$dir/check.txt" | tr '\n' ' ')"
  record_proof
  console_stop
}

# ---------------------------------------------------------------- m3 leg
# The pauses of the M3 exercise (resize to phone, §10.6): a screenshot each
M3_PAUSES="resize-ask phone-sized restored"
m3_leg() {
  local alias=m3dev seed common dir=$RUN/m3 src line key state seen=" " deadline v name detail cfg rel finished
  local M3_PANE="" M3_OTHER="" trace

  echo "== m3 throwaway on $WHERE $(date +%T)"
  if ! throwaway_up; then
    verdict FAIL throwaway "the $WHERE throwaway did not come up with a host key and fixture panes; see throwaway.log"
    exit 1
  fi
  if ! throwaway_add_key "$KEY_LINE"; then
    verdict FAIL throwaway "the device key could not be authorized in $D/authorized_keys on $WHERE; see throwaway.log"
    exit 1
  fi
  if ! eval "$(bounded 120 env REMOTE="$IWEZ_REMOTE_SSH" "$ROOT/scripts/m2-fixtures.sh" m3-split --name "$NAME" --where "$WHERE" \
    2>>"$RUN/throwaway.log" | grep -E '^M3_[A-Z]+=[0-9]+$')" ||
    ! [[ $M3_PANE =~ ^[0-9]+$ && $M3_OTHER =~ ^[0-9]+$ ]]; then
    verdict FAIL throwaway "scripts/m2-fixtures.sh m3-split did not report the m3 panes; see throwaway.log"
    exit 1
  fi
  verdict PASS throwaway "$WHERE: $D sshd $TA_HOST:$TA_PORT host-key $TA_HOST_KEY; key authorized only in $D/authorized_keys; workspace m3: pane $M3_PANE (active) split right of $M3_OTHER"
  seed=$(printf '{"id":"%s","alias":"%s","sshHost":"%s","port":%d,"user":"%s","pinnedHostKey":"%s","socketPath":"%s"}' \
    "$THROWAWAY_SEED_ID" "$alias" "$TA_HOST" "$TA_PORT" "$TA_USER" "$TA_HOST_KEY" "$TA_SOCK")
  common=(-iwez.seedHost "$seed" -iwez.seedOnly YES -iwez.pduTrace YES)

  # The mux, every 0.5 s from before the launch (the first sample is the layout the restores must
  # return to), through the throwaway's own read-only query.
  mkdir -p "$dir"
  ta query sample 2400 >"$dir/mux-samples.txt" 2>"$dir/mux-samples.err" &
  SAMPLER_PID=$!
  sleep 3
  # -iwez.hardwareKeyboard NO: as in the m1 and m2 legs, the docked accessory bar stays on screen.
  LAUNCH_CONSOLE=yes launch 02-m3 "${common[@]}" -iwez.openPane "$M3_PANE" -iwez.exercise m3 \
    -iwez.exercisePanes "other=$M3_OTHER" -iwez.exercisePauseMs "$EXERCISE_PAUSE_MS" -iwez.hardwareKeyboard NO
  check_config m3 "$alias" "$TA_HOST" "$TA_PORT" "$TA_SOCK" "$TA_HOST_KEY" "$M3_PANE"
  wait_live "$alias"
  # The exercise waits for its launch pane to be live (up to 120 s in the app); a launch that
  # never got live gets 180 s more for its `exercise done` line, not the full run's 1800 s.
  wait_secs=1800
  if [ -n "$(first_match "$LOG" "IWEZ state host=$alias live")" ]; then
    verdict PASS m3/live "$(first_match "$LOG" "IWEZ state host=$alias live" | ev)"
  else
    verdict FAIL m3/live "not live: $(last_match "$LOG" "IWEZ state host=$alias " | ev 200)"
    wait_secs=180
  fi

  deadline=$((SECONDS + wait_secs))
  while :; do
    src=$(live_log)
    finished=$(first_match "$src" 'IWEZ exercise done ')
    while IFS= read -r line; do
      state=$(kv "$line" state)
      key="$(kv "$line" t_ms):$state"
      case $seen in *" $key "*) continue ;; esac
      seen+="$key "
      [ "$src" = "$LOG" ] || sleep 0.8
      shot "m3-pause-$state"
      ack_pause "$state"
    done < <(grep 'IWEZ exercise pause ' "$src" 2>/dev/null)
    [ -z "$finished" ] || break
    [ $SECONDS -lt $deadline ] || break
    sleep 0.3
  done
  info m3/log-source "pause lines read from $(basename "$src") ($([ "$src" = "$LOG" ] && echo "pulled app log, every 3 s" || echo "devicectl --console"))"
  sleep 2
  stop_tree "$SAMPLER_PID"
  SAMPLER_PID=""
  mux_final m3 "$dir" ta query final
  shot m3-done
  refresh_log
  [ -n "$(first_match "$LOG" 'IWEZ exercise done ')" ] ||
    verdict FAIL m3/exercise "no 'exercise done' within $wait_secs s: $(last_match "$LOG" 'IWEZ exercise ' | ev)"
  for state in $M3_PAUSES; do
    if [ -s "$RUN/m3-pause-$state.png" ]; then
      verdict PASS "m3/shot/$state" "m3-pause-$state.png"
    else
      verdict FAIL "m3/shot/$state" "no screenshot: the pause was not logged, or the screenshot failed"
    fi
  done

  cfg=$(first_match "$LOG" "IWEZ config host=$alias ")
  EXERCISE_TRACE=$(basename "$(kv "$cfg" pdu_trace)")
  rel=$(kv "$(first_match "$LOG" 'IWEZ exercise expected ')" path)
  rel=${rel#Documents/}
  if [ -n "$rel" ] && [[ $rel != *..* ]] && [ -f "$DOCS/$rel" ]; then
    cp "$DOCS/$rel" "$dir/"
    EXERCISE_EXPECT=$dir/$(basename "$rel")
  else
    EXERCISE_EXPECT=$dir/missing-expected-list
  fi
  # One background past the grace (on the iPhone the app ends through devicectl --console): the
  # connection closes, so the trace is complete.
  close_gracefully m3/background-close
  pull_docs
  check_traces m3
  trace=$DOCS/traces/$EXERCISE_TRACE
  if [ -z "$EXERCISE_TRACE" ] || [ ! -f "$trace" ]; then
    trace=$dir/missing-trace.log
    : >"$trace"
  fi
  "$ROOT/scripts/m3-exercise-check.sh" --device "$CHECK_DEVICE" --log "$LOG" --mux "$dir/mux-samples.txt" \
    --trace "$trace" --expect "$EXERCISE_EXPECT" --pane "$M3_PANE" --other "$M3_OTHER" >"$dir/check.txt" 2>&1
  while read -r v name detail; do
    case $v in PASS | FAIL) verdict "$v" "m3/$name" "$detail" ;; esac
  done <"$dir/check.txt"
  grep -Eq '^(PASS|FAIL) ' "$dir/check.txt" ||
    verdict FAIL m3/check "m3-exercise-check.sh printed no verdict: $(head -n 3 "$dir/check.txt" | tr '\n' ' ')"
  record_proof
  console_stop
}

# ---------------------------------------------------------------- benchmark leg
# BENCHMARK_RUNS: benchmark launches in the leg; RUN-35 judges the scroll over at least 3 runs
BENCHMARK_RUNS=${BENCHMARK_RUNS:-3}
# The §6.5 trigger-1 limit (RUN-35): a scroll hitch-time ratio below 5 ms/s, Apple's "good" band
SCROLL_HITCH_LIMIT_MS_PER_S=5
# M2_SCROLL_BASELINE: the summary.txt holding the first Metal scroll measurement, the §6.5
# trigger-1 baseline ("set the threshold at the first measurement")
M2_SCROLL_BASELINE=${M2_SCROLL_BASELINE:-}
# INSTRUMENTS_RUNS: how many of the leg's runs, from the first, are recorded with Instruments. The
# others run without xctrace, so their in-app numbers carry no recording overhead.
INSTRUMENTS_RUNS=${INSTRUMENTS_RUNS:-1}
# XCTRACE_FINISH_TIMEOUT: seconds one run's recording gets, from SIGINT on, to save its trace and
# export it (one deadline for the save and every export). An all-processes recording pulls
# gigabytes off the iPad (about 2.3 GB per benchmark run) and xctrace processes them before it
# writes the trace's template (a 21 s recording on this Mac took 298 s to save); a trace stopped
# before that cannot be opened ("Document Missing Template Error"), and opening it to export takes
# minutes too.
XCTRACE_FINISH_TIMEOUT=${XCTRACE_FINISH_TIMEOUT:-2400}
# XCTRACE_DEADLINE: the current run's deadline in $SECONDS, set by xctrace_finish
XCTRACE_DEADLINE=0
# One run's recording: XCTRACE_STATE none | starting | recording | failed; XCTRACE_MODE
# all-processes | attach; XCTRACE_BEFORE_SCROLL and XCTRACE_AT_DONE (yes|no): it recorded before
# the scroll began and was still recording at `benchmark done`; XCTRACE_EXIT: xctrace_stop's result.
XCTRACE_PID=""
XCTRACE_STATE=none
XCTRACE_MODE=""
XCTRACE_BEFORE_SCROLL=no
XCTRACE_AT_DONE=no
XCTRACE_EXIT=""
# Per run, "<n>:<ratio>" when Instruments' data covered its scroll, else "<n>:none"
INSTRUMENTS_RESULTS=()
# xctrace_start DIR MODE: starts Instruments' Animation Hitches recording in the background
# (XCTRACE_PID) into DIR/hitches.trace, its output in DIR/xctrace-record.log. MODE all-processes
# records the whole iPad (it can start before the app does); attach records the process named
# iWez. The 120 s limit outlasts a run; xctrace_stop ends it with SIGINT.
xctrace_start() {
  local target=(--attach iWez)
  XCTRACE_MODE=$2
  [ "$2" != all-processes ] || target=(--all-processes)
  rm -rf "$1/hitches.trace"
  xcrun xctrace record --device "$UDID" --template 'Animation Hitches' "${target[@]}" --time-limit 120s \
    --output "$1/hitches.trace" --no-prompt >"$1/xctrace-record.log" 2>&1 </dev/null &
  XCTRACE_PID=$!
  XCTRACE_STATE=starting
}
# xctrace_poll DIR: starting becomes recording once xctrace says so ("Ctrl-C to stop the
# recording"), or failed once it has exited without saying it
xctrace_poll() {
  [ "$XCTRACE_STATE" = starting ] || return 0
  if grep -q 'Ctrl-C to stop the recording' "$1/xctrace-record.log" 2>/dev/null; then
    XCTRACE_STATE=recording
  elif ! kill -0 "$XCTRACE_PID" 2>/dev/null; then
    XCTRACE_STATE=failed
  fi
}
# xctrace_stop: SIGINT, then until the run's $XCTRACE_DEADLINE (once that has passed,
# $XCTRACE_FINISH_TIMEOUT s) for xctrace to save the trace file, then stop_tree (TERM, then KILL,
# to xcrun and whatever it started); XCTRACE_EXIT = its exit status and how long the save took, or
# why there is none
xctrace_stop() {
  local stopped_at limit=$XCTRACE_FINISH_TIMEOUT
  [ "$XCTRACE_DEADLINE" -le "$SECONDS" ] || limit=$((XCTRACE_DEADLINE - SECONDS))
  XCTRACE_EXIT="none (not running)"
  [ -n "$XCTRACE_PID" ] || return 0
  stopped_at=$SECONDS
  kill -INT "$XCTRACE_PID" 2>/dev/null
  while kill -0 "$XCTRACE_PID" 2>/dev/null && [ $((SECONDS - stopped_at)) -lt "$limit" ]; do sleep 0.5; done
  if kill -0 "$XCTRACE_PID" 2>/dev/null; then
    stop_tree "$XCTRACE_PID"
    XCTRACE_EXIT="none (still saving $limit s after SIGINT; stopped)"
  else
    wait "$XCTRACE_PID"
    XCTRACE_EXIT="$? (exited $((SECONDS - stopped_at)) s after SIGINT)"
  fi
  XCTRACE_PID=""
}
# hitch_table_summary FILE: one exported table as `rows= with_duration= duration_total_ms=
# duration_worst_ms= app_rows= app_duration_total_ms=`, the app_ fields over the rows whose process
# is iWez (`-` for a table without a process column). Values xctrace repeats are written once with
# id= and later as ref= to that id.
hitch_table_summary() {
  /usr/bin/perl -e 'local $/; my $x = <>; my (%v, %fmt);
    my $rows = () = $x =~ /<row>/g; my ($n, $sum, $max, $app_n, $app_sum) = (0, 0, 0, 0, 0);
    my $has_process = $x =~ /<mnemonic>process<\/mnemonic>/ ? 1 : 0;
    while ($x =~ /<row>(.*?)<\/row>/gs) {
      my $r = $1; my ($d, $p);
      while ($r =~ /<([\w-]+) id="(\d+)"[^>]*>([^<]*)<\/\1>/g) { $v{$2} = $3 }
      while ($r =~ /<[\w-]+ id="(\d+)" fmt="([^"]*)"/g) { $fmt{$1} = $2 }
      if ($r =~ /<(?:hitch-)?duration\b[^>]*\bid="\d+"[^>]*>(\d+)</) { $d = $1 }
      elsif ($r =~ /<(?:hitch-)?duration\b[^>]*\bref="(\d+)"/) { $d = $v{$1} }
      if ($r =~ /<process\b[^>]*\b(?:id|ref)="(\d+)"/) { $p = $fmt{$1} // "" }
      next unless defined $d && $d =~ /^\d+$/;
      $n++; $sum += $d; $max = $d if $d > $max;
      if (defined $p && $p =~ /^iWez\b/) { $app_n++; $app_sum += $d }
    }
    printf "rows=%d with_duration=%d duration_total_ms=%.1f duration_worst_ms=%.1f app_rows=%s app_duration_total_ms=%s",
      $rows, $n, $sum / 1e6, $max / 1e6, ($has_process ? $app_n : "-"), ($has_process ? sprintf("%.1f", $app_sum / 1e6) : "-")' "$1" 2>&1
}
# xctrace_export DIR WHAT ARGS…: `xctrace export --input DIR/hitches.trace ARGS…` bounded by the
# run's $XCTRACE_DEADLINE, its output appended to DIR/xctrace-export.log, then a line saying what
# it exported, its exit and how long it took (a timeout shows as bounded's exit 143 or 137)
xctrace_export() {
  local dir=$1 what=$2 started=$SECONDS status left=$((XCTRACE_DEADLINE - SECONDS))
  shift 2
  if [ "$left" -le 0 ]; then
    echo "export $what: not run, the run's $XCTRACE_FINISH_TIMEOUT s deadline has passed" >>"$dir/xctrace-export.log"
    return 124
  fi
  bounded "$left" xcrun xctrace export --input "$dir/hitches.trace" "$@" >>"$dir/xctrace-export.log" 2>&1
  status=$?
  echo "export $what: exit $status after $((SECONDS - started)) s (limit $left s)" >>"$dir/xctrace-export.log"
  return $status
}
# xctrace_finish DIR RUN SECONDS: stops run RUN's recording, exports its table of contents and
# every table whose schema names a hitch (only once xctrace said it saved the trace), all within
# $XCTRACE_FINISH_TIMEOUT s of the stop, and writes one INFO line per table; the trace itself is
# deleted once it had hitch tables and every export succeeded. Then `INFO
# benchmark/instruments run=RUN`: Instruments' hitch ratio for iWez (its hitches' total duration
# over the probe's SECONDS) when the recording covered the scroll, else "no Instruments data" and
# why. Adds the run's entry to INSTRUMENTS_RESULTS.
xctrace_finish() {
  local dir=$1 n=$2 seconds=$3 schemas s summary said missed="" app_ms="" frames=0 ratio exported
  : >"$dir/xctrace-export.log"
  if [ -z "$XCTRACE_PID" ]; then
    said=$(grep -v '^[[:space:]]*$' "$dir/xctrace-record.log" 2>/dev/null | tail -n 1 | cut -c1-300)
    info benchmark/instruments "run=$n no Instruments data (no recording; xctrace record said: ${said:-nothing})"
    INSTRUMENTS_RESULTS+=("$n:none")
    return
  fi
  XCTRACE_DEADLINE=$((SECONDS + XCTRACE_FINISH_TIMEOUT))
  xctrace_stop
  info benchmark/xctrace-record "run=$n mode=$XCTRACE_MODE exit $XCTRACE_EXIT: $(tail -n 4 "$dir/xctrace-record.log" | tr '\n' ' ' | cut -c1-400)"
  [ "$XCTRACE_BEFORE_SCROLL" = yes ] || missed="it started after the scroll began"
  [ "$XCTRACE_AT_DONE" = yes ] || missed="${missed:+$missed; }it was not recording at 'benchmark done'"
  if [ ! -e "$dir/hitches.trace" ]; then
    said=$(grep -v '^[[:space:]]*$' "$dir/xctrace-record.log" | tail -n 1 | cut -c1-300)
    missed="${missed:+$missed; }no trace file (xctrace record said: ${said:-nothing})"
  elif ! grep -q 'Output file saved' "$dir/xctrace-record.log"; then
    # Stopped before it finished saving: such a trace cannot be opened (its template is missing).
    missed="${missed:+$missed; }xctrace never said 'Output file saved' (exit $XCTRACE_EXIT)"
  elif ! xctrace_export "$dir" toc --toc --output "$dir/toc.xml"; then
    missed="${missed:+$missed; }xctrace export --toc failed: $(tail -n 3 "$dir/xctrace-export.log" | tr '\n' ' ' | cut -c1-300)"
  else
    # The run's own account: how long it recorded and why it ended (a recording that ended early
    # says so here, for example "Device disconnected").
    info benchmark/xctrace-run "run=$n $(/usr/bin/perl -ne 'print "recorded_s=$1 " if /<duration>([^<]*)</; print "end_reason=\"$1\"" if /<end-reason>([^<]*)</' "$dir/toc.xml" | cut -c1-200)"
    schemas=$(/usr/bin/perl -ne 'print "$1\n" while /schema="([^"]*hitch[^"]*)"/gi' "$dir/toc.xml" | sort -u)
    exported=yes
    if [ -z "$schemas" ]; then
      missed="${missed:+$missed; }the trace has no table whose schema names a hitch"
      exported=no
    fi
    for s in $schemas; do
      if ! xctrace_export "$dir" "$s" --xpath "/trace-toc/run[@number=\"1\"]/data/table[@schema=\"$s\"]" --output "$dir/$s.xml"; then
        exported=no
        info "benchmark/xctrace/$s" "run=$n export failed: $(tail -n 2 "$dir/xctrace-export.log" | tr '\n' ' ' | cut -c1-300)"
        continue
      fi
      summary=$(hitch_table_summary "$dir/$s.xml")
      info "benchmark/xctrace/$s" "run=$n $summary"
      case $s in
        hitches) app_ms=$(kv "$summary" app_duration_total_ms) ;;
        hitches-frame-lifetimes) frames=$(kv "$summary" rows) ;;
      esac
    done
    [ "${frames:-0}" -gt 0 ] 2>/dev/null || missed="${missed:+$missed; }it holds no frames"
    [[ $app_ms =~ ^[0-9.]+$ ]] || missed="${missed:+$missed; }no hitches table with a process column"
    # The tables are exported; the gigabytes of raw trace go (a trace an export failed on stays).
    if [ "$exported" = yes ]; then
      rm -rf "$dir/hitches.trace"
      info benchmark/xctrace-trace "run=$n hitches.trace deleted after its toc and $(printf '%s\n' "$schemas" | grep -c .) table exports"
    fi
  fi
  [[ $seconds =~ ^[0-9.]+$ ]] || missed="${missed:+$missed; }no scroll line with seconds="
  if [ -n "$missed" ]; then
    info benchmark/instruments "run=$n no Instruments data (the recording missed the scroll: $missed)"
    INSTRUMENTS_RESULTS+=("$n:none")
    return
  fi
  ratio=$(/usr/bin/perl -e 'printf "%.3f", $ARGV[0] / $ARGV[1]' "$app_ms" "$seconds")
  info benchmark/instruments "run=$n mode=$XCTRACE_MODE covered=yes iwez_hitch_ms=$app_ms seconds=$seconds hitch_ratio_ms_per_s=$ratio"
  INSTRUMENTS_RESULTS+=("$n:$ratio")
}
# M1_BENCHMARK_BASELINE: the M1 CoreText benchmark's summary.txt (its `INFO benchmark benchmark
# render …` lines) the benchmark leg compares against
M1_BENCHMARK_BASELINE=${M1_BENCHMARK_BASELINE:-}
# benchmark_table BASELINE LOG: a side-by-side table, one row per line: the `benchmark render`
# lines of BASELINE (M1, CoreText) and of LOG (this run): full_redraw at 12 pt (the first
# full_redraw line) and at fit width (the second), then the scroll probe; `-` where a run has no
# such value
benchmark_table() {
  /usr/bin/perl -e '
    my ($base, $log) = @ARGV;
    sub runs {
      my ($file) = @_;
      my (@redraw, $scroll);
      open my $h, "<", $file or return ([], {});
      while (<$h>) {
        next unless /benchmark render (full_redraw|scroll) (.*)$/;
        my ($kind, $rest) = ($1, $2);
        my %f = map { /^([a-z0-9_]+)=(.*)$/ ? ($1, $2) : () } split " ", $rest;
        if ($kind eq "full_redraw") { push @redraw, \%f } else { $scroll = \%f }
      }
      return (\@redraw, $scroll // {});
    }
    my ($m1r, $m1s) = runs($base);
    my ($m2r, $m2s) = runs($log);
    my @rows;
    for my $i (0, 1) {
      my $name = $i == 0 ? "full_redraw 12pt" : "full_redraw fit";
      my ($a, $b) = ($m1r->[$i] // {}, $m2r->[$i] // {});
      push @rows, ["$name font_pt", $a->{font_pt}, $b->{font_pt}];
      push @rows, ["$name $_", $a->{$_}, $b->{$_}] for qw(p50_ms p95_ms p99_ms max_ms trigger_4ms cpu_p50_ms cpu_p95_ms cold_p50_ms cold_p95_ms cold_max_ms renderer);
    }
    push @rows, ["scroll $_", $m1s->{$_}, $m2s->{$_}] for qw(fps_max frames hitches hitch_ratio_ms_per_s worst_ms p95_frame_ms font_pt renderer);
    printf "%-30s %-14s %-14s\n", "metric", "m1-coretext", "m2-metal";
    printf "%-30s %-14s %-14s\n", $_->[0], $_->[1] // "-", $_->[2] // "-" for @rows;
  ' "$1" "$2"
}
# benchmark_renderer_check LOG: benchmark/renderer: every `benchmark render` line says
# renderer=metal, and each full_redraw line carries cpu_p95_ms= and cold_p95_ms= (§6.5)
benchmark_renderer_check() {
  local lines bad
  lines=$(grep 'IWEZ benchmark render ' "$1")
  bad=$(printf '%s\n' "$lines" | awk '/benchmark render / && !/ renderer=metal( |$)/ { print; next }
    / full_redraw / && (!/ cpu_p95_ms=[0-9.]+/ || !/ cold_p95_ms=[0-9.]+/) { print }')
  if [ -n "$lines" ] && [ -z "$bad" ]; then
    verdict PASS benchmark/renderer "$(printf '%s\n' "$lines" | grep -c .) benchmark render lines, each renderer=metal; full_redraw lines carry cpu_p95_ms and cold_p95_ms"
  else
    verdict FAIL benchmark/renderer "want renderer=metal on every benchmark render line and cpu_p95_ms/cold_p95_ms on full_redraw: $(printf '%s' "${bad:-no benchmark render line}" | ev | head -n 2 | tr '\n' ' ')"
  fi
}
# benchmark_threshold_check LOG RUNS: the §6.5 switch-to-Metal triggers over the `benchmark` lines of
# all RUNS runs in LOG, which the Metal renderer must stay clear of. benchmark/full-redraw FAILs
# unless there are two full_redraw lines per run, each with p95_ms <= 4 (the warm full redraw the
# threshold is about). benchmark/scroll (RUN-35) FAILs unless there are RUNS scroll lines, at least
# 3, each with hitch_ratio_ms_per_s < $SCROLL_HITCH_LIMIT_MS_PER_S and frames >= fps_max × seconds
# × 0.9 (the probe ran at the display rate).
benchmark_threshold_check() {
  local redraw scroll
  redraw=$(grep 'IWEZ benchmark render full_redraw ' "$1" | /usr/bin/perl -ne '
    BEGIN { $want = 2 * shift @ARGV }
    my %f = map { /^([a-z0-9_]+)=(.*)$/ ? ($1, $2) : () } split " ";
    $n++;
    if (!defined $f{p95_ms} || $f{p95_ms} !~ /^[0-9.]+$/ || $f{p95_ms} > 4) { $bad .= " font_pt=" . ($f{font_pt} // "?") . " p95_ms=" . ($f{p95_ms} // "missing") }
    else { $ok .= " font_pt=$f{font_pt} p95_ms=$f{p95_ms}" }
    END { $n //= 0; print $n == $want && !defined $bad ? "PASS$ok" : "FAIL lines=$n want=$want" . ($bad // "") . ($ok // "") }' "$2")
  case $redraw in
    PASS*) verdict PASS benchmark/full-redraw "p95 <= 4 ms at 160x55 in each of $2 runs:${redraw#PASS}" ;;
    *) verdict FAIL benchmark/full-redraw "want two full_redraw lines per run with p95_ms <= 4 (§6.5): ${redraw#FAIL }" ;;
  esac
  scroll=$(grep 'IWEZ benchmark render scroll ' "$1" | /usr/bin/perl -ne '
    BEGIN { ($runs, $limit) = splice @ARGV, 0, 2 }
    my %f = map { /^([a-z0-9_]+)=(.*)$/ ? ($1, $2) : () } split " ";
    my ($frames, $ratio, $fps, $seconds) = @f{qw(frames hitch_ratio_ms_per_s fps_max seconds)};
    $n++;
    if (grep { !defined $_ || !/^[0-9.]+$/ } ($frames, $ratio, $fps, $seconds)) { $bad = 1; $out .= " run$n=incomplete"; next }
    my $want = $fps * $seconds * 0.9;
    $bad = 1 unless $ratio < $limit && $want > 0 && $frames >= $want;
    $out .= sprintf " run%d: hitch_ratio_ms_per_s=%s hitches=%s frames=%d want_frames>=%.0f", $n, $ratio, $f{hitches} // "-", $frames, $want;
    END { $n //= 0; print(($n == $runs && $n >= 3 && !$bad ? "PASS" : "FAIL scroll_lines=$n want=$runs (at least 3)") . ($out // "")) }' "$2" "$SCROLL_HITCH_LIMIT_MS_PER_S")
  case $scroll in
    PASS*) verdict PASS benchmark/scroll "hitch ratio < $SCROLL_HITCH_LIMIT_MS_PER_S ms/s at the display rate in each of $2 runs (RUN-35, §6.5):${scroll#PASS}" ;;
    *) verdict FAIL benchmark/scroll "want hitch_ratio_ms_per_s < $SCROLL_HITCH_LIMIT_MS_PER_S and frames >= fps_max x seconds x 0.9 in each of at least 3 runs (RUN-35, §6.5): ${scroll#FAIL }" ;;
  esac
}
# benchmark_instruments_summary: one `INFO benchmark/instruments` line over INSTRUMENTS_RESULTS,
# never a verdict. The Instruments recording is best-effort and benchmark/scroll, the in-app hitch
# ratio, is the measurement of record (RUN-35): the probe times every frame the renderer presented
# from inside the app, in every run, while the all-processes recording pulls gigabytes off the
# iPad per run, needs minutes after the scroll to save them, can end on its own (a run of the
# combined round stopped after 0.8 s, "Device disconnected"), and its attach fallback cannot start
# before the app's process exists. A covered run's ratio is still compared with the same limit.
benchmark_instruments_summary() {
  local entry n ratio covered=0 over=0 detail=""
  for entry in ${INSTRUMENTS_RESULTS[@]+"${INSTRUMENTS_RESULTS[@]}"}; do
    n=${entry%%:*}
    ratio=${entry#*:}
    if [ "$ratio" = none ]; then
      detail="$detail run$n=no-data"
    else
      covered=$((covered + 1))
      detail="$detail run$n=$ratio"
      /usr/bin/perl -e 'exit($ARGV[0] < $ARGV[1] ? 0 : 1)' "$ratio" "$SCROLL_HITCH_LIMIT_MS_PER_S" || over=$((over + 1))
    fi
  done
  info benchmark/instruments "best-effort, no verdict: the in-app hitch ratio (benchmark/scroll, RUN-35) is the measurement of record, because the in-app probe times every presented frame in every run while an all-processes Instruments recording pulls gigabytes off the iPad, needs minutes to save and can end early; runs recorded: ${#INSTRUMENTS_RESULTS[@]} of $BENCHMARK_RUNS (INSTRUMENTS_RUNS=$INSTRUMENTS_RUNS), covering the scroll: $covered, at or over $SCROLL_HITCH_LIMIT_MS_PER_S ms/s: $over;${detail:- none recorded}"
}
# benchmark_run N DIR ALL: run N of the benchmark: its recording when N <= $INSTRUMENTS_RUNS
# (xctrace_start all-processes before the launch, or attach right after it), the launch, the wait
# for `benchmark done`, the recording's tables; its `benchmark` lines become INFO lines and are
# appended to ALL
benchmark_run() {
  local n=$1 dir=$2/run-$1 all=$3 src deadline redraws line said recorded=no
  mkdir -p "$dir"
  XCTRACE_PID=""
  XCTRACE_STATE=none
  XCTRACE_BEFORE_SCROLL=no
  XCTRACE_AT_DONE=no
  [ "$n" -gt "$INSTRUMENTS_RUNS" ] || recorded=yes
  if [ "$recorded" = no ]; then
    info benchmark/xctrace "run=$n not recorded (INSTRUMENTS_RUNS=$INSTRUMENTS_RUNS)"
  else
    xctrace_start "$dir" all-processes
    deadline=$((SECONDS + 90))
    while [ "$XCTRACE_STATE" = starting ] && [ $SECONDS -lt $deadline ]; do sleep 0.5; xctrace_poll "$dir"; done
    if [ "$XCTRACE_STATE" = recording ]; then
      XCTRACE_BEFORE_SCROLL=yes
      info benchmark/xctrace "run=$n recording 'Animation Hitches' on all processes, started before the launch"
    else
      said=$(grep -v '^[[:space:]]*$' "$dir/xctrace-record.log" 2>/dev/null | tail -n 1 | cut -c1-300)
      xctrace_stop
      info benchmark/xctrace "run=$n no all-processes recording (${said:-no output within 90 s}); attaching to iWez right after the launch"
      XCTRACE_STATE=none
    fi
  fi
  LAUNCH_CONSOLE=yes launch "02-benchmark-$n" -iwez.seedHost "$PLACEHOLDER_SEED" -iwez.seedOnly YES \
    -iwez.openPane "$NO_PANE" -iwez.benchmark render
  [ "$recorded" = no ] || [ "$XCTRACE_STATE" != none ] || xctrace_start "$dir" attach
  deadline=$((SECONDS + 900))
  while :; do
    src=$(live_log)
    redraws=$(grep -c 'benchmark render full_redraw ' "$src" 2>/dev/null)
    if [ "$XCTRACE_STATE" = starting ]; then
      xctrace_poll "$dir"
      # The probe starts scrolling right after the second full_redraw line.
      if [ "$XCTRACE_STATE" = recording ] && [ "${redraws:-0}" -lt 2 ]; then XCTRACE_BEFORE_SCROLL=yes; fi
    fi
    if [ -n "$(first_match "$src" 'IWEZ benchmark (done|refused|failed)')" ]; then
      if [ "$XCTRACE_STATE" = recording ] && kill -0 "$XCTRACE_PID" 2>/dev/null; then XCTRACE_AT_DONE=yes; fi
      break
    fi
    [ $SECONDS -lt $deadline ] || break
    sleep 0.5
  done
  wait_for 'IWEZ benchmark done' 10
  line=$(last_match "$LOG" 'IWEZ benchmark render scroll ')
  [ "$recorded" = no ] || xctrace_finish "$dir" "$n" "$(kv "$line" seconds)"
  grep 'IWEZ benchmark ' "$LOG" | grep -v 'IWEZ benchmark done' | while IFS= read -r line; do
    info "benchmark/run-$n" "$(printf '%s\n' "$line" | ev)"
  done
  grep 'IWEZ benchmark ' "$LOG" >>"$all"
  console_stop
}
benchmark_leg() {
  local dir=$RUN/benchmark all n done_runs=0 first_log="" line
  [[ $BENCHMARK_RUNS =~ ^[0-9]+$ ]] && [ "$BENCHMARK_RUNS" -ge 3 ] ||
    refuse "BENCHMARK_RUNS=$BENCHMARK_RUNS: RUN-35 judges the scroll over at least 3 runs"
  [[ $INSTRUMENTS_RUNS =~ ^[0-9]+$ ]] || refuse "INSTRUMENTS_RUNS=$INSTRUMENTS_RUNS: want a number of runs"
  [[ $XCTRACE_FINISH_TIMEOUT =~ ^[0-9]+$ ]] || refuse "XCTRACE_FINISH_TIMEOUT=$XCTRACE_FINISH_TIMEOUT: want seconds"
  mkdir -p "$dir"
  all=$dir/benchmark-lines.log
  : >"$all"
  if [ -f "$M2_SCROLL_BASELINE" ]; then
    line=$(grep -m 1 'benchmark render scroll ' "$M2_SCROLL_BASELINE")
    info benchmark/baseline "first Metal scroll measurement ($(basename "$(dirname "$M2_SCROLL_BASELINE")")): hitch_ratio_ms_per_s=$(kv "$line" hitch_ratio_ms_per_s) hitches=$(kv "$line" hitches) frames=$(kv "$line" frames) fps_max=$(kv "$line" fps_max); limit < $SCROLL_HITCH_LIMIT_MS_PER_S ms/s (RUN-35, §6.5 trigger 1)"
  else
    info benchmark/baseline "no first Metal scroll measurement at ${M2_SCROLL_BASELINE:-(M2_SCROLL_BASELINE unset)}; limit < $SCROLL_HITCH_LIMIT_MS_PER_S ms/s (RUN-35)"
  fi
  for ((n = 1; n <= BENCHMARK_RUNS; n++)); do
    benchmark_run "$n" "$dir" "$all"
    [ -n "$first_log" ] || first_log=$LOG
    if [ -n "$(first_match "$LOG" 'IWEZ benchmark done')" ]; then done_runs=$((done_runs + 1)); fi
  done
  if [ "$done_runs" -eq "$BENCHMARK_RUNS" ]; then
    verdict PASS benchmark/completed "benchmark done in each of $BENCHMARK_RUNS runs"
  else
    verdict FAIL benchmark/completed "benchmark done in $done_runs of $BENCHMARK_RUNS runs (900 s each): $(last_match "$LOG" 'IWEZ benchmark ' | ev)"
  fi
  benchmark_renderer_check "$all"
  benchmark_threshold_check "$all" "$BENCHMARK_RUNS"
  benchmark_instruments_summary
  if [ -f "$M1_BENCHMARK_BASELINE" ]; then
    info benchmark/table "run 1 beside the M1 CoreText baseline $(basename "$(dirname "$M1_BENCHMARK_BASELINE")"):"
    benchmark_table "$M1_BENCHMARK_BASELINE" "$first_log" | while IFS= read -r line; do info benchmark/table "$line"; done
  else
    info benchmark/table "no M1 baseline at ${M1_BENCHMARK_BASELINE:-(M1_BENCHMARK_BASELINE unset)}"
  fi
}

case $LEG in
  throwaway) throwaway_leg ;;
  m1) m1_leg ;;
  m2) m2_leg ;;
  m3) m3_leg ;;
  benchmark) benchmark_leg ;;
  remote-readonly) remote_leg ;;
esac
[ "$FAILS" = 0 ]
}
main "$@"
exit
