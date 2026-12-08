#!/bin/bash
# One whole M0 + M1 simulator session (DESIGN §9.1, §10.3, §10.4), or the M2 leg alone (§10.5), or
# the M3 leg alone (§10.6), against throwaway servers only.
# `make run-sim` builds the app and runs this script under `lockf -k -t 3600 /tmp/ios-simulator.lock`;
# started any other way, the script re-executes itself under that lock.
#
# usage: scripts/sim-session.sh [--m1-only | --m2-only | --m3-only]
#   --m1-only  runs the simulator, key and throwaway legs, then only the M1 legs (m1, m1-ipad)
#   --m2-only  runs the m2 leg (below) on an iPad simulator (regular width, several scenes), then
#              again on an iPhone simulator; summary in results/m2/sim-<stamp>/, raw output
#              in <IWEZ_ARTIFACTS, default $IWEZ_RUN_DIR/m2-artifacts>/sim-<stamp>/
#   --m3-only  runs the m3 leg (below) on an iPhone simulator, then again on an iPad simulator;
#              summary in results/m3/sim-<stamp>/, raw output in <IWEZ_ARTIFACTS, default
#              $IWEZ_RUN_DIR/m3-artifacts>/sim-<stamp>/
#   env: CONFIGURATION (default Debug: -iwez.seedHost, -iwez.skipAppLock, -iwez.openScreen and
#        -iwez.exercise work in Debug and Profile builds only)
#        IWEZ_MUX_HOST (the iwez-mux-host binary for the fake-codec server; default
#        target/release/iwez-mux-host, else target/debug/iwez-mux-host; the session refuses to
#        start without one)
#        M2_WINDOWING (--m2-only: default, or stage-manager: Stage Manager is turned on in the m2
#        iPad simulator this session creates, so two windows of the app can be in front at once,
#        and its multi-window-lock step must log mode=concurrent, §7.7)
#        IWEZ_RUN_DIR (the parent of the default artifacts roots, default ~/.local/state/iwez-run)
#        and IWEZ_ARTIFACTS (the artifacts root); variables the environment leaves unset are
#        filled from local.env (scripts/local-env.sh)
# Every launch passes an explicit -iwez.openPane (a run-scoped option, never persisted).
# Launches that must stay on the Board
# pass pane 999999, which exists on no host: the app opens no pane, and the config line proves the
# launch asked for none of the real ones. Every simctl and fixture call has a generous bound.
# Host records: every launch seeds the same record id
# ($SEED_ID, alias m0sim), replacing that record, so the app has exactly that one host until the
# codec leg adds a second record; the m1 launches pass -iwez.seedOnly YES, which removes every
# other record, so the throwaway is the only host they can act on.
#
# Legs, each with PASS/FAIL lines in summary.txt:
#  simulator  creates "iwez-m1-<stamp>" (iPhone 17 Pro, iOS 27.0), addressed by UDID only; boots
#             it; installs ios/build/DerivedData/Build/Products/<Config>-iphonesimulator/iWez.app;
#             then waits (at most 600 s, sampling every 5 s) until the host's 1-minute load is at
#             most twice its logical CPU count, logged as `INFO host/load-settle at=simulator-boot
#             waited_s=<s> load1=<load> max=<limit> settled=yes|no`.
#  key        first launch, no host: the device key (a Secure Enclave key in this Mac's simulator)
#             and Documents/iwez-pubkey.txt.
#  throwaway  scripts/throwaway.sh up --name m0sim --sshd 2251 --keys; the key goes ONLY into the
#             throwaway's authorized_keys; one fixture pane (workspace "signals") runs
#             fixtures/signals.pl, which writes each signal only when told to; PANE_KEYS
#             (workspace "keys") runs fixtures/keys.pl with bracketed paste on.
#  board      config line (127.0.0.1:2251, pinned throwaway host key, socket /tmp/iwez-m0sim/sock,
#             exec fallback off, trace on), live, model with every fixture pane; no subscription
#             in the whole Board launch (checked after its activity and lifecycle phases).
#  activity   §10.3 exit: bell, OSC 9, OSC 777, OSC 9;4 progress written in the signals pane only;
#             each must mark exactly that pane; no other pane gets a bell, notification or
#             progress; Board screenshot with the marks; progress clear.
#  lifecycle  first waits for the host's load to settle again (INFO host/load-settle at=lifecycle).
#             Background (Settings) past the 10 s grace: snapshot saved, graceful close;
#             foreground: live again (§4.6, §6.4). Then 4 more cycles in the same process. Every
#             background must close with closed=yes, the close starting 10-20 s after the
#             background (reason=grace; earlier only with reason=budget, never reason=expiry), and
#             the core's last `.closed` within the 30 s background budget (closed_at_ms). While
#             each background period runs (from the background to the app's `lifecycle
#             foreground`; the snapshot leg's period to its first offline launch), the host's load
#             is sampled every second into <label>-hostload.txt (vm.loadavg and the number of
#             runnable processes); when the period ends it gets an INFO line with its heartbeat
#             gaps over 2 s (the app not running; an open one when the app logged no foreground),
#             load1_max and load1_during_gaps (per gap, the highest 1-minute load sampled inside).
#  terminal   launches opening the busy pane, then the agent pane (simctl cannot swipe): pane at
#             10 Hz, its ±1 tab-major neighbours at 2 Hz (§7.3 prefetch), frames; screenshots.
#  snapshot   background while the busy pane shows: the snapshot keeps its rows; the throwaway sshd
#             stops (the mux keeps running); cold launches: the Board shows the host offline, the
#             busy pane renders its restored rows stale; the sshd restarts: live and frames again
#             through the core's reconnect backoff (§4.6).
#  reconnect  while the agent pane shows, the throwaway sshd's per-connection children (children
#             of the argv-proven throwaway sshd, nothing else) are killed: the host drops, is live
#             again within 20 s, and frames resume on the same pane (subscription restored).
#  tofu       the record without a pinned key: hostKeyUnknown naming 127.0.0.1:2251 and the
#             throwaway's fingerprint, no signature, no retry, no PDU (§6.3); trust-prompt
#             screenshot.
#  mismatch   the record with a wrong pin: hostKeyMismatch hard stop, no signature, no retry, no PDU.
#  screens    -iwez.openScreen debug (after live traffic, so the ingest meter has samples) and
#             hostSetup (key line and QR); screenshots.
#  codec      scripts/throwaway.sh fake-codec serves codec 46 on /tmp/iwez-m0sim/fake-codec.sock; a
#             second record (alias codecfake, same sshd) must stop at codecMismatch server=46
#             client=45 while m0sim stays live; Board screenshot with both chips.
#  trace      every PDU trace of the session passes scripts/pdu-trace-check.sh (§4.3); the traces
#             of the tofu and mismatch launches must contain no PDU at all; the m1 launch's trace
#             is checked by the m1 leg (below) instead.
#  m1         the scripted M1 exercise (§6.6, §7.2-§7.7, §7.10, §10.4) on the iPhone:
#             -iwez.seedOnly YES -iwez.openPane <PANE_KEYS> -iwez.exercise m1 -iwez.hardwareKeyboard NO -iwez.pduTrace YES,
#             refused unless the seeded socket is under /tmp/iwez-. At each `exercise pause` a
#             screenshot (<launch label>-pause-<state>.png), then the handshake that ends the pause:
#             the session writes Documents/exercise-ack-<state> into the app's data container
#             (the launch passes -iwez.exercisePauseMs 90000, the app's longest wait for it). The
#             mux is sampled every 0.5 s with `throwaway.sh query sample` (stopped with every
#             process below it), and once more after `exercise done` (`query final`;
#             LABEL/mux-final fails with its exit status and stderr when it prints no final list
#             and clients line); the keys pane's bytes (get-text). scripts/m1-exercise-check.sh
#             then checks every step ok=yes in order, the pauses (each acknowledged), `exercise
#             done ok=yes`, the mux side (the new tab in the keys
#             pane's window, the splits, tab title m1-renamed-tab, workspace m1ex-renamed, the
#             closed pane and tab gone, the keys pane active after show on desktop, no iWez client
#             in list-clients with a focused pane) and the keys pane's exact bytes. The launch's
#             trace passes `pdu-trace-check.sh --expect` with the exercise's own
#             Documents/traces/exercise-expected-*.txt.
#  m1-ipad    the iPhone simulator is retired (below); a second simulator "iwez-m1-<stamp>-ipad"
#             (iPad Pro 11-inch (M4), iOS 27.0) is created, gets its own key (authorized in the
#             same throwaway) and runs the same exercise on a fresh keys pane (workspace
#             "keys-ipad"), with the split-view pause too; then it is retired.
#  m2         (--m2-only; instead of every leg above but simulator, key and throwaway) the scripted
#             M2 exercise (§6.5, §7.3, §7.5, §7.7, §7.11, §10.5), first on a simulator
#             "iwez-m2-<stamp>-ipad" (iPad Pro 11-inch (M4), iOS 27.0; labels and copies prefixed
#             ipad-), then, that one retired, on "iwez-m2-<stamp>-iphone" (iPhone 17 Pro, iOS 27.0;
#             prefix iphone-), which gets its own key (authorized in the same throwaway). Before each
#             run every pane of workspace "m2" in the throwaway is killed, then the fixture panes
#             are spawned in it (scripts/m2-fixtures.sh): a keys pane
#             (`throwaway.sh keys --workspace m2`, the launch pane), in its window a tab running
#             the split script (three panes) and a tab running fixtures/mouse.pl under 120 lines of
#             scrollback, and a new 80x40 window with the text pane. One launch:
#             -iwez.seedOnly YES -iwez.seedUploadDir $D/upload -iwez.openPane <keys> -iwez.exercise m2
#             -iwez.exercisePanes text=<text>,mouse=<mouse>,split=<split> -iwez.exercisePauseMs 90000
#             -iwez.hardwareKeyboard NO -iwez.pduTrace YES; a screenshot at each pause and its
#             acknowledgement as in the m1 leg (on the iPad the splits and second-window pauses
#             too); the mux sampled every 0.5 s and once more after
#             `exercise done`; the keys and mouse panes' bytes; the uploaded image's sha256 against
#             the image-paste step's (then that one file is deleted); the launch's trace with
#             `pdu-trace-check.sh --expect` and the exercise's own list; scripts/m2-exercise-check.sh
#             --device pad (the iPad) or --device phone (the iPhone: splits and the second window
#             may skip, and the tab swipe with its switch on must page) on the log, samples, both
#             panes' bytes and the trace.
#  m3         (--m3-only; instead of every leg above but simulator, key and throwaway) the scripted
#             M3 exercise (resize to phone, §7.10, §10.6), first on a simulator
#             "iwez-m3-<stamp>-iphone" (iPhone 17 Pro, iOS 27.0; labels and copies prefixed
#             iphone-), then, that one retired, on "iwez-m3-<stamp>-ipad" (iPad Pro 11-inch (M4),
#             iOS 27.0; prefix ipad-), which gets its own key (authorized in the same throwaway).
#             Before each run every pane of workspace "m3" in the throwaway is killed, then
#             `scripts/m2-fixtures.sh m3-split` spawns a window there whose pane Q splits itself
#             right, so the new right pane P is that tab's active pane. One launch:
#             -iwez.seedOnly YES -iwez.openPane <P> -iwez.exercise m3 -iwez.exercisePanes other=<Q>
#             -iwez.exercisePauseMs 90000 -iwez.hardwareKeyboard NO -iwez.pduTrace YES; a
#             screenshot at each pause (resize-ask, phone-sized, restored) and its acknowledgement
#             as in the m1 leg; the mux sampled every 0.5 s from before the launch and once more
#             after `exercise done`; then scripts/m3-exercise-check.sh --device phone (the iPhone)
#             or --device pad (the iPad) on the log, the samples, the launch's trace and the
#             exercise's own expected list (its trace/expect runs `pdu-trace-check.sh --expect`).
# Retiring a simulator (and, on every exit path, the one still in use) copies the app's Documents/,
# saves the simulator's runningboard lines about the app since it was created, adds the heartbeat
# gap INFO lines, shuts the simulator down and deletes it. On exit the throwaway is torn down
# (throwaway.sh down also stops the fake-codec server). Output: every artifact goes to
# <artifacts root>/sim-<stamp>/, outside the repository (scripts/run-artifacts.sh root, default
# $IWEZ_RUN_DIR/m1-artifacts): run.log, per-launch stderr logs, screenshots,
# boot and install logs, traces, Documents/ and runningboard.log, the iPad's as ipad-Documents/ and
# ipad-runningboard.log, the m1 legs' samples and checks in <launch label>/, timeouts.log when a
# bound fired, <label>-hostload.txt per background period. results/m1/sim-<stamp>/ gets
# summary.txt (`INFO artifacts=<that directory>` first; one PASS/FAIL line per check, INFO lines
# (evidence, never a verdict: `uptime` at the start and the end, the load settles, heartbeat gaps
# with the host's load, and the runningboard lines inside every heartbeat gap over 2 s), then
# RESULT) and, at exit, the small evidence copied from the artifacts directory
# (scripts/run-artifacts.sh keep): traces/ and ipad-traces/ (pdu-*.log, *.check) and, per m1
# launch, check.txt, trace-check.txt, keys-text.txt, exercise-expected-*.txt and its pdu-*.log.
# At exit no `query … sample` process of this session's throwaway may be left (cleanup/samplers
# fails and stops any).
# Exit 0 iff every check passed; 1 when a check failed; 2 when a precondition refused the run.
# The whole body is one function, so bash reads the entire file before running any of it.
main() {
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
# shellcheck source=/dev/null
. "$ROOT/scripts/local-env.sh"
RUN_DIR=${IWEZ_RUN_DIR:-$HOME/.local/state/iwez-run}
SELF=$ROOT/scripts/$(basename "$0")
SIM_LOCK=/tmp/ios-simulator.lock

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
if ! holds_lock "$SIM_LOCK"; then
  echo "sim-session: waiting for $SIM_LOCK"
  exec lockf -k -t 3600 "$SIM_LOCK" "$SELF" "$@"
fi

PARTS=all
case "${1:-}" in
  "") ;;
  --m1-only) [ $# = 1 ] || { sed -n '7,14p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }; PARTS=m1 ;;
  --m2-only) [ $# = 1 ] || { sed -n '7,14p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }; PARTS=m2 ;;
  --m3-only) [ $# = 1 ] || { sed -n '7,14p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }; PARTS=m3 ;;
  *) sed -n '7,14p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
CONFIGURATION=${CONFIGURATION:-Debug}
M2_WINDOWING=${M2_WINDOWING:-default}
case $M2_WINDOWING in
  default) ;;
  stage-manager) [ "$PARTS" = m2 ] || { echo "sim-session: M2_WINDOWING=stage-manager needs --m2-only" >&2; exit 2; } ;;
  *) echo "sim-session: M2_WINDOWING must be default or stage-manager, not '$M2_WINDOWING'" >&2; exit 2 ;;
esac
APP=$ROOT/ios/build/DerivedData/Build/Products/$CONFIGURATION-iphonesimulator/iWez.app
BUNDLE=dev.nickv.iwez
RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-27-0
DEVICE_TYPE="iPhone 17 Pro"
IPAD_DEVICE_TYPE=com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M4-8GB
STAMP=$(date +%Y%m%d-%H%M%S)
# The current simulator's start, for its runningboard.log (`log show --start`)
SESSION_START=$(date '+%Y-%m-%d %H:%M:%S%z')
# "" while the iPhone simulator of the M0/M1 legs runs, "ipad-" for an iPad, "iphone-" for the m2
# and m3 legs' iPhone: the prefix of that simulator's launch labels, Documents copy and runningboard.log
SIM_TAG=""
# The run's directory under results/: summary.txt and, at exit, the small evidence copied from RUN
if [ "$PARTS" = m2 ]; then
  RESULTS=$ROOT/results/m2/sim-$STAMP
  export IWEZ_ARTIFACTS=${IWEZ_ARTIFACTS:-$RUN_DIR/m2-artifacts}
elif [ "$PARTS" = m3 ]; then
  RESULTS=$ROOT/results/m3/sim-$STAMP
  export IWEZ_ARTIFACTS=${IWEZ_ARTIFACTS:-$RUN_DIR/m3-artifacts}
else
  RESULTS=$ROOT/results/m1/sim-$STAMP
  export IWEZ_ARTIFACTS=${IWEZ_ARTIFACTS:-$RUN_DIR/m1-artifacts}
fi
SUMMARY=$RESULTS/summary.txt
NAME=m0sim
D=/tmp/iwez-$NAME
SSHD_PORT=2251
ALIAS=m0sim
SEED_ID=5B1A7C3E-0D2F-4E6A-9C1B-3A5D7E9F1B20
CODEC_ALIAS=codecfake
CODEC_SEED_ID=9E4C2A7B-5D1F-4B3E-8A6C-2F4E6A8C0D12
NO_PANE=999999
WRONG_PIN=SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
GO=$D/signals.go
OSC9_TEXT=iwez-osc9-$STAMP
OSC777_BODY=iwez-osc777-$STAMP

refuse() { echo "sim-session: REFUSED: $*" >&2; exit 2; }
[ -d "$APP" ] || refuse "missing $APP (build it first: make ios CONFIGURATION=$CONFIGURATION, or make run-sim)"
# Every artifact of the run (logs, screenshots, Documents/ copies, samples, traces) goes to RUN,
# outside the repository (scripts/run-artifacts.sh)
ARTIFACTS_ROOT=$("$ROOT/scripts/run-artifacts.sh" root) || refuse "no artifacts root outside the repository"
RUN=$ARTIFACTS_ROOT/sim-$STAMP
if [ "$PARTS" = m2 ]; then
  [ -x "$ROOT/scripts/m2-exercise-check.sh" ] && [ -x "$ROOT/scripts/m2-fixtures.sh" ] ||
    refuse "missing scripts/m2-exercise-check.sh or scripts/m2-fixtures.sh"
elif [ "$PARTS" = m3 ]; then
  [ -x "$ROOT/scripts/m3-exercise-check.sh" ] && [ -x "$ROOT/scripts/m2-fixtures.sh" ] ||
    refuse "missing scripts/m3-exercise-check.sh or scripts/m2-fixtures.sh"
else
  [ -x "$ROOT/scripts/m1-exercise-check.sh" ] || refuse "missing scripts/m1-exercise-check.sh"
fi
if [ -e "$D" ] || [ -L "$D" ]; then
  refuse "$D already exists (another session, or a stale throwaway: scripts/throwaway.sh down --name $NAME)"
fi
# has_fake_codec BIN: true when BIN's usage lists --serve-fake-codec
has_fake_codec() {
  local help
  help=$("$1" --help 2>&1 || true)
  case $help in *--serve-fake-codec*) return 0 ;; esac
  return 1
}
if [ -n "${IWEZ_MUX_HOST:-}" ]; then
  [ -x "$IWEZ_MUX_HOST" ] && has_fake_codec "$IWEZ_MUX_HOST" ||
    refuse "IWEZ_MUX_HOST=$IWEZ_MUX_HOST is not an iwez-mux-host with --serve-fake-codec: run make host"
else
  for candidate in "$ROOT/target/release/iwez-mux-host" "$ROOT/target/debug/iwez-mux-host"; do
    if [ -x "$candidate" ] && has_fake_codec "$candidate"; then IWEZ_MUX_HOST=$candidate; break; fi
  done
  [ -n "${IWEZ_MUX_HOST:-}" ] ||
    refuse "no iwez-mux-host with --serve-fake-codec in target/release or target/debug: run make host"
fi
export IWEZ_MUX_HOST

mkdir -p "$RUN" "$RESULTS"
exec > >(tee -a "$RUN/run.log") 2>&1
echo "== sim-session $STAMP -> $RUN (summary $SUMMARY; app $APP; fake codec via $IWEZ_MUX_HOST)"
echo "INFO artifacts=$RUN" | tee -a "$SUMMARY"
echo "note: Board launches pass -iwez.openPane $NO_PANE, a pane id no host has" | tee -a "$SUMMARY"

FAILS=0
# verdict PASS|FAIL NAME DETAIL
verdict() {
  printf '%s %s %s\n' "$1" "$2" "$3" | tee -a "$SUMMARY"
  [ "$1" = PASS ] || FAILS=$((FAILS + 1))
}

# bounded SECS CMD…: runs CMD (stdin /dev/null) in its own process group; after SECS, TERM (then,
# 5 s later, KILL) goes to that whole group, so the processes a shell function CMD starts (wezterm
# cli) stop too and $(bounded …) returns. Timeouts are recorded in timeouts.log and the run log.
# An INT or TERM of this shell meanwhile is passed to the group before the shell exits. The
# watchdog's output is detached so $(bounded …) returns as soon as CMD does.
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
  if [ "$status" = 143 ] || [ "$status" = 137 ]; then echo "sim-session: stopped after ${secs}s: $*"; fi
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
# stop_tree PID: TERM to PID and every process below it (a background function or subshell leaves
# its children running when only it is killed), KILL to any left after 5 s; then reaps PID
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
# leftover_samplers: `pid args` of every `throwaway.sh query … sample` process of this session's
# throwaway (NAME) still running
leftover_samplers() {
  /bin/ps -axo pid=,args= | awk -v name="$NAME" '$3 ~ /(^|\/)(remote-)?throwaway\.sh$/ && $4 == "query" &&
    index($0 " ", " sample ") && index($0 " ", " --name " name " ")'
}

# line_count FILE
line_count() { if [ -f "$1" ]; then wc -l <"$1" | tr -d ' '; else echo 0; fi; }
# first_match FILE ERE [FROM_LINE]: the first matching line after FROM_LINE
first_match() { awk -v from="${3:-0}" -v re="$2" 'NR > from && $0 ~ re { print; exit }' "$1" 2>/dev/null; }
# line_of FILE ERE [FROM_LINE]: the number of that line (empty when none)
line_of() { awk -v from="${3:-0}" -v re="$2" 'NR > from && $0 ~ re { print NR; exit }' "$1" 2>/dev/null; }
# last_match FILE ERE [FROM_LINE]
last_match() { awk -v from="${3:-0}" -v re="$2" 'NR > from && $0 ~ re { l = $0 } END { if (l != "") print l }' "$1" 2>/dev/null; }
# wait_for FILE ERE SECS [FROM_LINE]: 0 once a line after FROM_LINE matches
wait_for() {
  local deadline=$((SECONDS + $3))
  while :; do
    [ -n "$(first_match "$1" "$2" "${4:-0}")" ] && return 0
    [ $SECONDS -lt $deadline ] || return 1
    sleep 0.5
  done
}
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
# listed ID CSV: true when ID is one of the comma-separated values
listed() { case ",$2," in *",$1,"*) return 0 ;; esac; return 1; }
# literal TEXT: TEXT as an ERE matching itself (for fingerprints: . + * ? ( ) { } | $ in brackets)
literal() { printf '%s' "$1" | sed 's/[.+*?(){}|$]/[&]/g'; }
# info NAME DETAIL: an INFO line in summary.txt (evidence, never a verdict)
info() { printf 'INFO %s %s\n' "$1" "$2" | tee -a "$SUMMARY"; }
# EPOCH_AWK: awk functions from UTC times to seconds since the epoch: epoch("YYYY-MM-DD",
# "HH:MM:SS.mmm") (runningboard.log) and wall_epoch("YYYY-MM-DDTHH:MM:SS.mmmZ") (a heartbeat's wall=)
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
# HOSTLOAD_PID: the host-load sampler of the background period in progress (hostload_start)
HOSTLOAD_PID=""
# hostload_start FILE FROM: samples the host's load every second into FILE until LOG has a
# `lifecycle foreground` line after line FROM (at most 600 samples; period_evidence stops it
# too). One line per sample: `epoch=<s> wall=<UTC> load1= load5= load15= runnable=<n>` (sysctl
# vm.loadavg; runnable: processes in state R).
hostload_start() {
  : >"$1"
  (
    for ((i = 0; i < 600; i++)); do
      now=$(date -u +%s)
      read -r load1 load5 load15 _ <<<"$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}')"
      runnable=$(/bin/ps -axo stat= 2>/dev/null | awk '/^R/ { n++ } END { print n + 0 }')
      printf 'epoch=%s wall=%s load1=%s load5=%s load15=%s runnable=%s\n' "$now" \
        "$(date -u -r "$now" +%Y-%m-%dT%H:%M:%SZ)" "${load1:--}" "${load5:--}" "${load15:--}" "$runnable" >>"$1"
      [ -z "$(first_match "$LOG" 'IWEZ lifecycle foreground ' "$2")" ] || break
      sleep 1
    done
  ) &
  HOSTLOAD_PID=$!
}
# hostload_summary FILE GAPS: `load1_max=<the highest load1 in FILE> load1_during_gaps=<for each
# heartbeat_gaps line of GAPS, the highest load1 sampled from its wall_from to its wall_to (now for
# an open gap), comma-separated; - for a gap with no sample inside; none without gaps>`
hostload_summary() {
  printf '%s\n' "$2" | awk -v samples="$1" -v now="$(date -u +%s)" "$EPOCH_AWK"'
    function field(key,   i) {
      for (i = 1; i <= NF; i++) if (index($i, key "=") == 1) return substr($i, length(key) + 2)
      return ""
    }
    FILENAME == samples {
      e = field("epoch"); l = field("load1")
      if (e == "" || l == "" || l == "-") next
      n++; at[n] = e + 0; load[n] = l
      if (max == "" || l + 0 > max + 0) max = l
      next
    }
    /period=/ {
      lo = wall_epoch(field("wall_from")); w = field("wall_to"); hi = (w == "now") ? now : wall_epoch(w)
      m = ""
      for (i = 1; i <= n; i++) if (at[i] >= int(lo) && at[i] <= hi && (m == "" || load[i] + 0 > m + 0)) m = load[i]
      out = out (out == "" ? "" : ",") (m == "" ? "-" : m)
    }
    END { printf "load1_max=%s load1_during_gaps=%s\n", (max == "" ? "-" : max), (out == "" ? "none" : out) }' "$1" -
}
# LOAD_SETTLE_MAX: the 1-minute load average at or below which the host counts as settled (twice
# its logical CPU count); LOAD_SETTLE_SECS: the longest settle_load waits
LOAD_SETTLE_MAX=$((2 * $(sysctl -n hw.ncpu 2>/dev/null || echo 8)))
LOAD_SETTLE_SECS=600
# load1_now: the host's current 1-minute load average (sysctl vm.loadavg)
load1_now() { sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{ print $1 }'; }
# settle_load AT: waits, sampling every 5 s for at most LOAD_SETTLE_SECS, until load1 is at most
# LOAD_SETTLE_MAX, so that the lifecycle checks time the app rather than a host still busy with a
# simulator boot; `INFO host/load-settle at=AT waited_s= load1= max= settled=yes|no` records the wait
settle_load() {
  local start=$SECONDS load1 settled=no
  while :; do
    load1=$(load1_now)
    if awk -v l="$load1" -v max="$LOAD_SETTLE_MAX" 'BEGIN { exit !(l ~ /^[0-9.]+$/ && l + 0 <= max) }'; then
      settled=yes
      break
    fi
    [ $((SECONDS - start)) -lt "$LOAD_SETTLE_SECS" ] || break
    sleep 5
  done
  info host/load-settle "at=$1 waited_s=$((SECONDS - start)) load1=${load1:--} max=$LOAD_SETTLE_MAX settled=$settled"
}
# RUNNINGBOARD_PREDICATE: runningboardd's lines naming the app (assertions acquired and
# invalidated; process states such as running-suspended; suspend and resume) and the app process's
# own RunningBoard and background-task lines; state dumps and signposts are left out
RUNNINGBOARD_PREDICATE='eventType == logEvent AND ((process == "runningboardd" AND composedMessage CONTAINS[c] "iwez") OR (process == "iWez" AND (subsystem == "com.apple.runningboard" OR category == "BackgroundTask")))'
# capture_runningboard: <SIM_TAG>runningboard.log, the booted simulator's RUNNINGBOARD_PREDICATE
# lines since SESSION_START, with UTC times
capture_runningboard() {
  bounded 300 xcrun simctl spawn "$U" log show --style compact --timezone UTC --info --debug \
    --start "$SESSION_START" --predicate "$RUNNINGBOARD_PREDICATE" >"$RUN/${SIM_TAG}runningboard.log" 2>&1 ||
    echo "log show for ${SIM_TAG}runningboard.log failed; see $RUN/${SIM_TAG}runningboard.log"
}
# runningboard_gaps: for every heartbeat gap over 2 s in every stderr log of the current simulator's
# launches (labels starting with SIM_TAG), INFO lines in summary.txt: the gap (heartbeat_gaps),
# then the <SIM_TAG>runningboard.log lines inside it (±0.25 s)
runningboard_gaps() {
  local log name gap lines n line
  for log in "$RUN/$SIM_TAG"*.stderr.log; do
    [ -f "$log" ] || continue
    name=$(basename "$log" .stderr.log)
    heartbeat_gaps "$log" 0 | while IFS= read -r gap; do
      info "runningboard/$name/gap" "$gap"
      lines=$(awk -v from="$(kv "$gap" wall_from)" -v to="$(kv "$gap" wall_to)" "$EPOCH_AWK"'
        BEGIN { lo = wall_epoch(from) - 0.25; hi = wall_epoch(to) + 0.25 }
        /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] / { s = epoch($1, $2); if (s >= lo && s <= hi) print }' \
        "$RUN/${SIM_TAG}runningboard.log" 2>/dev/null)
      n=$(printf '%s' "$lines" | grep -c .)
      if [ "$n" = 0 ]; then
        info "runningboard/$name/period=$(kv "$gap" period)" "no runningboard.log line inside the gap"
        continue
      fi
      printf '%s\n' "$lines" | head -n 80 | cut -c1-300 | while IFS= read -r line; do
        info "runningboard/$name/period=$(kv "$gap" period)" "$line"
      done
      [ "$n" -le 80 ] || info "runningboard/$name/period=$(kv "$gap" period)" "$((n - 80)) more lines inside the gap in runningboard.log"
    done
  done
}

wz() {
  env -u WEZTERM_UNIX_SOCKET -u WEZTERM_CONFIG_FILE WEZTERM_UNIX_SOCKET="$D/sock" HOME="$D/home" \
    /opt/homebrew/bin/wezterm --config-file "$D/wezterm.lua" cli --no-auto-start "$@"
}

# The throwaway sshd as throwaway.sh starts it; only a process with this argv is ever stopped.
SSHD_PATTERN="*/usr/sbin/sshd -D -e -f /dev/null * -h $D/hostkey *"
# sshd_pid: the throwaway sshd listener's pid, when its pidfile names a process with its argv
sshd_pid() {
  local pid args
  pid=$(cat "$D/sshd.pid" 2>/dev/null) || return 1
  [[ $pid =~ ^[0-9]+$ ]] || return 1
  args=$(/bin/ps -o args= -p "$pid" 2>/dev/null) || return 1
  # shellcheck disable=SC2254
  case $args in $SSHD_PATTERN) echo "$pid" ;; *) return 1 ;; esac
}
# sshd_children PID: the per-connection sshd processes below the listener PID
sshd_children() {
  /bin/ps -axo pid=,ppid=,comm= | awk -v p="$1" '$2 == p && $3 ~ /sshd/ { print $1 }'
}

U=""
C=""
THROWAWAY_UP=0
# retire_simulator: copies the current simulator's app Documents/ to <SIM_TAG>Documents, saves its
# <SIM_TAG>runningboard.log and heartbeat-gap INFO lines, shuts it down and deletes it
retire_simulator() {
  [ -n "$U" ] || return 0
  [ -n "$C" ] || C=$(bounded 60 xcrun simctl get_app_container "$U" "$BUNDLE" data 2>/dev/null)
  if [ -n "$C" ] && [ -d "$C/Documents" ]; then
    rm -rf "$RUN/${SIM_TAG}Documents"
    cp -R "$C/Documents" "$RUN/${SIM_TAG}Documents"
  fi
  capture_runningboard
  runningboard_gaps
  bounded 180 xcrun simctl shutdown "$U" >/dev/null 2>&1
  bounded 180 xcrun simctl delete "$U" >/dev/null 2>&1
  if xcrun simctl list devices 2>/dev/null | grep -q "$U"; then
    echo "WARNING: simulator $U still exists; delete it with: xcrun simctl delete $U"
  else
    echo "simulator $U shut down and deleted"
  fi
  U=""
  C=""
}
cleanup() {
  local status=$?
  set +e
  echo "== cleanup $(date +%T)"
  stop_tree "${SAMPLER_PID:-}"
  stop_tree "${HOSTLOAD_PID:-}"
  local left pid
  left=$(leftover_samplers)
  if [ -n "$left" ]; then
    verdict FAIL cleanup/samplers "query sample processes of $NAME still running: $(printf '%s' "$left" | tr '\n' ';')"
    for pid in $(printf '%s\n' "$left" | awk '{ print $1 }'); do stop_tree "$pid"; done
  fi
  info host/uptime-end "$(uptime)"
  retire_simulator
  if [ "$THROWAWAY_UP" = 1 ]; then
    for f in mux.log sshd.log fake-codec.log; do [ -f "$D/$f" ] && cp "$D/$f" "$RUN/throwaway-$f"; done
    "$ROOT/scripts/throwaway.sh" down --name "$NAME" >>"$RUN/throwaway.log" 2>&1 ||
      echo "WARNING: throwaway.sh down --name $NAME failed; see $RUN/throwaway.log"
  fi
  "$ROOT/scripts/run-artifacts.sh" keep "$RUN" "$RESULTS" ||
    echo "WARNING: copying the evidence from $RUN to $RESULTS failed"
  if [ "$status" = 2 ] && [ "$FAILS" = 0 ]; then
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

# exercise_guard APP ARGS…: -iwez.exercise types into panes and takes §7.10 actions, so a launch
# passing it is refused (the session ends, exit 2) unless it also seeds a host whose socketPath is
# under /tmp/iwez- (a throwaway) and passes -iwez.seedOnly YES (no other host record remains).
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
  socket=$(printf '%s' "$seed" | sed -n 's/.*"socketPath":"\([^"]*\)".*/\1/p')
  case $socket in
    */../* | */..) refuse "-iwez.exercise with socketPath '$socket'" ;;
    /tmp/iwez-?*/*) ;;
    *) refuse "-iwez.exercise only goes to a throwaway: the seeded socketPath '$socket' is not under /tmp/iwez-" ;;
  esac
  [ "$seed_only" = yes ] || refuse "-iwez.exercise needs -iwez.seedOnly YES, so no other host record remains"
}
# launch LABEL [APP ARGS…]: a fresh launch; LOG = its stderr (every IWEZ line). Every launch passes
# -iwez.skipAppLock YES, so the app lock never asks for Face ID (its system permission alert would
# stay over every later launch); LABEL/app-lock-skipped checks the launch line says so.
launch() {
  local label=$1 line
  shift
  exercise_guard "$@"
  LOG=$RUN/$label.stderr.log
  : >"$LOG"
  echo "== $label $(date +%T)${*:+: $*}"
  bounded 240 xcrun simctl launch --terminate-running-process --stderr="$LOG" --stdout=/dev/null \
    "$U" "$BUNDLE" -iwez.skipAppLock YES "$@" >/dev/null || echo "simctl launch $label returned an error; the checks below decide"
  wait_for "$LOG" 'IWEZ launch ' 60
  line=$(first_match "$LOG" 'IWEZ launch ')
  if [ "$(kv "$line" skip_app_lock)" = yes ]; then
    verdict PASS "$label/app-lock-skipped" "skip_app_lock=yes"
  else
    verdict FAIL "$label/app-lock-skipped" "${line:-no IWEZ launch line within 60 s}"
  fi
}
shot() {
  bounded 60 xcrun simctl io "$U" screenshot "$RUN/$1.png" >/dev/null 2>&1 || echo "screenshot $1 failed"
}
background_app() { bounded 120 xcrun simctl launch "$U" com.apple.Preferences >/dev/null || echo "launching Settings failed"; }
# foreground_app: brings the running app back; with -iwez.skipAppLock YES, so that should iOS have
# ended the process, the cold start it becomes does not ask for Face ID either (a running app
# ignores the arguments). Its stderr keeps going to LOG only when it resumes.
foreground_app() {
  bounded 120 xcrun simctl launch "$U" "$BUNDLE" -iwez.skipAppLock YES >/dev/null || echo "foregrounding $BUNDLE failed"
}
# app_logs: the app's launch-log file names so far (one per process start)
app_logs() { (cd "$C/Documents/logs" 2>/dev/null && ls -1 app-*.log 2>/dev/null | sort | tr '\n' ' '); }
# check_resumed LABEL FROM LOGS_BEFORE: the foregrounded app resumed (no new process, i.e. no new
# launch log) and its host went live again after line FROM of LOG
check_resumed() {
  if [ "$(app_logs)" != "$3" ]; then
    verdict FAIL "$1/foreground-live" "the app started afresh instead of resuming (new launch log: $(app_logs))"
  elif wait_for "$LOG" 'IWEZ lifecycle foreground' 30 "$2" && wait_for "$LOG" "IWEZ state host=$ALIAS live" 60 "$2"; then
    verdict PASS "$1/foreground-live" "$(first_match "$LOG" "IWEZ state host=$ALIAS live" "$2" | ev)"
  else
    verdict FAIL "$1/foreground-live" "$(last_match "$LOG" "IWEZ (lifecycle|state host=$ALIAS) " "$2" | ev)"
  fi
}

# new_simulator NAME DEVICE_TYPE: creates simulator NAME (addressed by its UDID U only), boots it,
# installs the app and waits for the host's load to settle after the boot (settle_load);
# SESSION_START restarts for its runningboard.log
new_simulator() {
  echo "== simulator $1 $(date +%T)"
  SESSION_START=$(date '+%Y-%m-%d %H:%M:%S%z')
  U=$(bounded 120 xcrun simctl create "$1" "$2" "$RUNTIME")
  if ! [[ $U =~ ^[0-9A-F-]{36}$ ]]; then
    U=""
    verdict FAIL "${SIM_TAG}simulator/create" "simctl create \"$2\" $RUNTIME failed"
    exit 1
  fi
  echo "simulator $U ($1, $2, $RUNTIME)"
  bounded 300 xcrun simctl boot "$U" >"$RUN/${SIM_TAG}boot.log" 2>&1
  if ! bounded 600 xcrun simctl bootstatus "$U" -b >>"$RUN/${SIM_TAG}boot.log" 2>&1; then
    verdict FAIL "${SIM_TAG}simulator/boot" "see ${SIM_TAG}boot.log"
    exit 1
  fi
  if ! bounded 300 xcrun simctl install "$U" "$APP" >"$RUN/${SIM_TAG}install.log" 2>&1; then
    verdict FAIL "${SIM_TAG}simulator/install" "see ${SIM_TAG}install.log"
    exit 1
  fi
  verdict PASS "${SIM_TAG}simulator" "created $U ($1, $2), booted, installed"
  settle_load "${SIM_TAG}simulator-boot"
}
# device_key LABEL: the first launch, no host: the simulator's device key; KEY_LINE = its
# authorized_keys line (also in <SIM_TAG>device.pub); C = the app's data container
device_key() {
  local event
  launch "$1" -iwez.openPane "$NO_PANE"
  C=$(bounded 60 xcrun simctl get_app_container "$U" "$BUNDLE" data 2>/dev/null)
  for ((i = 0; i < 120; i++)); do [ -n "$C" ] && [ -s "$C/Documents/iwez-pubkey.txt" ] && break; sleep 0.5; done
  wait_for "$LOG" 'IWEZ key ' 30
  KEY_LINE=$(head -n 1 "$C/Documents/iwez-pubkey.txt" 2>/dev/null)
  event=$(first_match "$LOG" 'IWEZ key ')
  shot "$1"
  bounded 120 xcrun simctl terminate "$U" "$BUNDLE" >/dev/null 2>&1
  if [[ $KEY_LINE == "ecdsa-sha2-nistp256 AAAA"* ]] && [ -n "$(kv "$event" kind)" ]; then
    printf '%s\n' "$KEY_LINE" >"$RUN/${SIM_TAG}device.pub"
    verdict PASS "${SIM_TAG}key" "kind=$(kv "$event" kind) created=$(kv "$event" created) comment=${KEY_LINE##* }"
  else
    verdict FAIL "${SIM_TAG}key" "no authorized_keys line (${event:-no IWEZ key line})"
    exit 1
  fi
}
# stage_manager_on: turns Stage Manager on in the simulator U this session created (and in no
# other: its SpringBoard's own defaults, com.apple.springboard SBChamoisWindowingEnabled, written
# with `simctl spawn U defaults`), then reboots U so SpringBoard starts with it; the installed app
# stays. The multi-window step then logs the mode the system gave two windows of the app, and the
# iPad check requires mode=concurrent (m2-exercise-check.sh --window-mode concurrent).
stage_manager_on() {
  local value
  bounded 60 xcrun simctl spawn "$U" defaults write com.apple.springboard SBChamoisWindowingEnabled -bool true \
    >>"$RUN/${SIM_TAG}boot.log" 2>&1
  bounded 180 xcrun simctl shutdown "$U" >>"$RUN/${SIM_TAG}boot.log" 2>&1
  bounded 300 xcrun simctl boot "$U" >>"$RUN/${SIM_TAG}boot.log" 2>&1
  if ! bounded 600 xcrun simctl bootstatus "$U" -b >>"$RUN/${SIM_TAG}boot.log" 2>&1; then
    verdict FAIL "${SIM_TAG}simulator/stage-manager" "the reboot after the Stage Manager default failed; see ${SIM_TAG}boot.log"
    exit 1
  fi
  value=$(bounded 60 xcrun simctl spawn "$U" defaults read com.apple.springboard SBChamoisWindowingEnabled 2>/dev/null)
  if [ "$value" = 1 ]; then
    verdict PASS "${SIM_TAG}simulator/stage-manager" "SBChamoisWindowingEnabled=1 in simulator $U only, rebooted"
  else
    verdict FAIL "${SIM_TAG}simulator/stage-manager" "SBChamoisWindowingEnabled reads '${value:-nothing}' after the reboot"
  fi
  settle_load "${SIM_TAG}simulator-stage-manager"
}

info host/uptime-start "$(uptime)"

# ---------------------------------------------------------------- simulator
if [ "$PARTS" = m2 ]; then
  # Regular width and several scenes first: the iPad layout (split view, tab strip, windows) most
  # M2 features live in; the iPhone follows in the m2 leg.
  SIM_TAG=ipad-
  new_simulator "iwez-m2-$STAMP-ipad" "$IPAD_DEVICE_TYPE"
  [ "$M2_WINDOWING" = default ] || stage_manager_on
elif [ "$PARTS" = m3 ]; then
  # The phone first (the size a resize to phone sends fits the phone's terminal view, §10.6); the
  # iPad follows in the m3 leg.
  SIM_TAG=iphone-
  new_simulator "iwez-m3-$STAMP-iphone" "$DEVICE_TYPE"
else
  new_simulator "iwez-m1-$STAMP" "$DEVICE_TYPE"
fi

# ---------------------------------------------------------------- key
device_key "${SIM_TAG}01-first-launch"

# ---------------------------------------------------------------- throwaway
echo "== throwaway $(date +%T)"
THROWAWAY_UP=1
if ! bounded 180 "$ROOT/scripts/throwaway.sh" up --name "$NAME" --sshd "$SSHD_PORT" --keys >"$RUN/throwaway.log" 2>&1; then
  verdict FAIL throwaway "throwaway.sh up failed; see throwaway.log"
  exit 1
fi
HOST_KEY=$(sed -n 's/^host-key //p' "$RUN/throwaway.log" | tail -n 1)
# shellcheck source=/dev/null
. "$D/panes.env"
bounded 30 "$ROOT/scripts/throwaway.sh" add-key --name "$NAME" "$KEY_LINE" >>"$RUN/throwaway.log" 2>&1
SIGNALS_PANE=$(bounded 30 wz spawn --new-window --workspace signals -- /usr/bin/perl "$D/fixtures/signals.pl" \
  --go "$GO" wait bell wait "osc9:$OSC9_TEXT" wait "osc777:iWez:$OSC777_BODY" wait progress:set:42 wait progress:clear)
if [[ $HOST_KEY == SHA256:* ]] && [[ $SIGNALS_PANE =~ ^[0-9]+$ ]] && [[ ${PANE_KEYS:-} =~ ^[0-9]+$ ]] &&
  grep -qF "${KEY_LINE#* }" "$D/authorized_keys"; then
  verdict PASS throwaway "$D sshd 127.0.0.1:$SSHD_PORT host-key $HOST_KEY; key authorized only in $D/authorized_keys; signals pane $SIGNALS_PANE; keys pane $PANE_KEYS"
else
  verdict FAIL throwaway "host_key=${HOST_KEY:-none} signals_pane=${SIGNALS_PANE:-none} keys_pane=${PANE_KEYS:-none}; see throwaway.log"
  exit 1
fi
FIXTURE_PANES="$PANE_DEFAULT $PANE_IWEZ_MASTER $PANE_RELAY_AGENT $PANE_RELAY_BUSY $PANE_STATUS_SPINNER $PANE_NOTES_MASTER $SIGNALS_PANE $PANE_KEYS"

# seed_args PIN|- : the m0sim record (PIN "-" leaves it unpinned) plus the per-run options
seed_args() {
  local pin=""
  [ "$1" = - ] || pin=$(printf ',"pinnedHostKey":"%s"' "$1")
  SEED_ARGS=(-iwez.seedHost "$(printf '{"id":"%s","alias":"%s","sshHost":"127.0.0.1","port":%d,"user":"%s"%s,"socketPath":"%s/sock"}' \
    "$SEED_ID" "$ALIAS" "$SSHD_PORT" "$(id -un)" "$pin" "$D")" -iwez.pduTrace YES)
}
seed_args "$HOST_KEY"
COMMON_ARGS=("${SEED_ARGS[@]}")

# check_config LABEL OPEN_PANE [PIN]: the launch's config line names this host, port, socket,
# pin (default: the throwaway's host key; "none" when unpinned), pane and a trace
check_config() {
  local label=$1 pane=$2 pin=${3:-$HOST_KEY} cfg why=""
  wait_for "$LOG" "IWEZ config host=$ALIAS " 60
  cfg=$(first_match "$LOG" "IWEZ config host=$ALIAS ")
  [ "$(kv "$cfg" ssh_host)" = 127.0.0.1 ] || why+=" ssh_host=$(kv "$cfg" ssh_host)"
  [ "$(kv "$cfg" port)" = "$SSHD_PORT" ] || why+=" port=$(kv "$cfg" port)"
  [ "$(kv "$cfg" socket)" = "$D/sock" ] || why+=" socket=$(kv "$cfg" socket)"
  [ "$(kv "$cfg" pinned)" = "$pin" ] || why+=" pinned=$(kv "$cfg" pinned)(want $pin)"
  [ "$(kv "$cfg" exec_fallback)" = off ] || why+=" exec_fallback=$(kv "$cfg" exec_fallback)"
  [ "$(kv "$cfg" open_pane)" = "$pane" ] || why+=" open_pane=$(kv "$cfg" open_pane)(want $pane)"
  case $(kv "$cfg" pdu_trace) in */Documents/traces/pdu-*.log) ;; *) why+=" pdu_trace=$(kv "$cfg" pdu_trace)" ;; esac
  grep -q 'IWEZ launch-problem' "$LOG" && why+=" $(grep -m1 'IWEZ launch-problem' "$LOG")"
  if [ -z "$why" ]; then verdict PASS "$label/config" "${cfg#*IWEZ }"; else verdict FAIL "$label/config" "${why# } (${cfg:-no config line})"; fi
}
# check_live LABEL [FROM_LINE]
check_live() {
  if wait_for "$LOG" "IWEZ state host=$ALIAS live" 90 "${2:-0}"; then
    verdict PASS "$1/live" "$(first_match "$LOG" "IWEZ state host=$ALIAS live" "${2:-0}" | ev)"
    return 0
  fi
  verdict FAIL "$1/live" "not live within 90 s: $(last_match "$LOG" "IWEZ state host=$ALIAS " "${2:-0}" | ev 200)"
  return 1
}
# check_background_close LABEL: backgrounds the app; the snapshot is saved and every connection
# closes gracefully after the grace. SAVED = the snapshot line. The host's load is sampled into
# <LABEL>-hostload.txt from the background until the app's foreground; PERIOD_FROM = LOG's line
# count at the background, for period_evidence.
check_background_close() {
  local from
  from=$(line_count "$LOG")
  PERIOD_FROM=$from
  hostload_start "$RUN/$1-hostload.txt" "$from"
  background_app
  if wait_for "$LOG" 'IWEZ snapshot saved ' 30 "$from"; then
    SAVED=$(first_match "$LOG" 'IWEZ snapshot saved ' "$from")
    verdict PASS "$1/snapshot-saved" "${SAVED#*IWEZ }"
  else
    SAVED=""
    verdict FAIL "$1/snapshot-saved" "no snapshot saved within 30 s of the background"
  fi
  if wait_for "$LOG" 'IWEZ lifecycle disconnect ' 45 "$from" &&
    [ "$(kv "$(first_match "$LOG" 'IWEZ lifecycle disconnect ' "$from")" closed)" = yes ] &&
    [ -n "$(first_match "$LOG" "IWEZ state host=$ALIAS closed" "$from")" ]; then
    verdict PASS "$1/background-close" "$(first_match "$LOG" 'IWEZ lifecycle disconnect ' "$from" | ev)"
  else
    verdict FAIL "$1/background-close" "$(last_match "$LOG" 'IWEZ (lifecycle|state) ' "$from" | ev)"
  fi
  check_grace "$1" "$from"
}
# period_evidence LABEL: once the app is foregrounded after check_background_close LABEL, stops
# the period's load sampler and adds its INFO line: the heartbeat gaps over 2 s (an open one when
# the app logged no foreground), then hostload_summary of <LABEL>-hostload.txt
period_evidence() {
  local from=$PERIOD_FROM foreground gaps beats i
  foreground=$(line_of "$LOG" 'IWEZ lifecycle foreground ' "$from")
  # The period's last heartbeat, logged as the period ends, may follow its foreground line.
  [ -z "$foreground" ] || wait_for "$LOG" 'IWEZ lifecycle heartbeat ' 5 "$foreground"
  for ((i = 0; i < 6; i++)); do kill -0 "$HOSTLOAD_PID" 2>/dev/null || break; sleep 0.5; done
  stop_tree "$HOSTLOAD_PID"
  HOSTLOAD_PID=""
  gaps=$(heartbeat_gaps "$LOG" "$from" "$(date -u +%s)")
  beats=$(awk -v from="$from" 'NR > from && /IWEZ lifecycle heartbeat / { n++ } END { print n + 0 }' "$LOG" 2>/dev/null)
  info "$1/heartbeat-gaps" "heartbeats=${beats:-0} gaps_over_2s=$(printf '%s' "$gaps" | grep -c .): $(printf '%s' "${gaps:-none}" | tr '\n' ';') $(hostload_summary "$RUN/$1-hostload.txt" "$gaps")"
}
# check_grace LABEL FROM: by the log's monotonic t_ms (§4.5, §6.4), the close started no later than
# 20 s after the background, and no earlier than the 10 s grace unless iOS's budget ran short
# (`reason=budget`); a close started by the expiration handler (`reason=expiry`) fails. The core
# reported the last `.closed` within the 30 s background budget (`closed_at_ms`).
check_grace() {
  local ms start reason finished closed_at
  ms=$(grace_ms "$LOG" "$2")
  start=$(first_match "$LOG" 'IWEZ lifecycle close-start ' "$2")
  reason=$(kv "$start" reason)
  if [ -z "$ms" ]; then
    verdict FAIL "$1/grace" "no 'lifecycle background' and 'lifecycle close-start' pair after line $2"
  elif [ "$reason" = grace ] && awk -v ms="$ms" 'BEGIN { exit !(ms >= 10000 && ms <= 20000) }'; then
    verdict PASS "$1/grace" "close started ${ms} ms after the background: $(printf '%s' "$start" | ev)"
  elif [ "$reason" = budget ] && awk -v ms="$ms" 'BEGIN { exit !(ms <= 20000) }'; then
    verdict PASS "$1/grace" "close started ${ms} ms after the background, early because iOS's budget ran short: $(printf '%s' "$start" | ev)"
  else
    verdict FAIL "$1/grace" "close started ${ms} ms after the background with reason=${reason:-none} (want grace in 10000-20000 ms, or budget by 20000 ms)"
  fi
  finished=$(first_match "$LOG" 'IWEZ lifecycle disconnect ' "$2")
  closed_at=$(kv "$finished" closed_at_ms)
  if [ "$(kv "$finished" closed)" = yes ] && awk -v ms="$closed_at" 'BEGIN { exit !(ms != "" && ms != "-" && ms + 0 <= 30000) }'; then
    verdict PASS "$1/closed-in-budget" "the core reported closed ${closed_at} ms after the background"
  else
    verdict FAIL "$1/closed-in-budget" "want closed=yes and closed_at_ms <= 30000: $(printf '%s' "${finished:-no lifecycle disconnect line}" | ev)"
  fi
}

# The M0 legs, board to codec (--m1-only skips them). The traces they leave for the trace leg:
# stopped at the host key (EMPTY_TRACES), and offline launches (OFFLINE_TRACES).
EMPTY_TRACES=" "
OFFLINE_TRACES=""
if [ "$PARTS" = all ]; then

# ---------------------------------------------------------------- board
launch 02-board "${COMMON_ARGS[@]}" -iwez.openPane "$NO_PANE"
check_config board "$NO_PANE"
check_live board || exit 1
wait_for "$LOG" "IWEZ model host=$ALIAS .*panes=" 30
MODEL=$(last_match "$LOG" "IWEZ model host=$ALIAS ")
MISSING=""
for p in $FIXTURE_PANES; do listed "$p" "$(kv "$MODEL" panes)" || MISSING+=" $p"; done
if [ -n "$MODEL" ] && [ -z "$MISSING" ]; then
  verdict PASS board/model "${MODEL#*IWEZ }"
else
  verdict FAIL board/model "missing panes:${MISSING:- (no model line)}"
fi
sleep 3
shot 02-board

# ---------------------------------------------------------------- activity
# signal NAME ERE: lets the signals pane write its next step, then waits for that pane's mark
signal() {
  local name=$1 want=$2 from i line
  for ((i = 0; i < 40; i++)); do [ -e "$GO" ] || break; sleep 0.5; done
  if [ -e "$GO" ]; then
    verdict FAIL "activity/$name" "the signals pane did not take the previous step"
    return
  fi
  from=$(line_count "$LOG")
  touch "$GO"
  if wait_for "$LOG" "IWEZ activity host=$ALIAS pane=$SIGNALS_PANE .*$want" 30 "$from"; then
    line=$(first_match "$LOG" "IWEZ activity host=$ALIAS pane=$SIGNALS_PANE .*$want" "$from")
    verdict PASS "activity/$name" "${line#*IWEZ }"
  else
    verdict FAIL "activity/$name" "no '$want' mark on pane $SIGNALS_PANE within 30 s: $(last_match "$LOG" "IWEZ activity host=$ALIAS pane=$SIGNALS_PANE " "$from" | ev)"
  fi
}
signal bell 'bell=1 '
signal osc9 "notification=$OSC9_TEXT "
signal osc777 "notification=$OSC777_BODY "
signal progress 'progress=percent:42 '
sleep 2
shot 03-board-marks
signal progress-clear 'progress=none '
OTHERS=$(awk -v host="$ALIAS" -v pane="$SIGNALS_PANE" '
  /IWEZ activity / {
    delete f
    for (i = 1; i <= NF; i++) if (split($i, kv, "=") >= 2) f[kv[1]] = substr($i, length(kv[1]) + 2)
    if (f["host"] == host && f["pane"] != pane && (f["bell"] == "1" || f["notification"] != "-" || f["progress"] != "none")) print
  }' "$LOG")
if [ -z "$OTHERS" ]; then
  verdict PASS activity/only-that-pane "no other pane got a bell, notification or progress"
else
  verdict FAIL activity/only-that-pane "$(printf '%s' "$OTHERS" | head -n 3 | tr '\n' ';')"
fi

# ---------------------------------------------------------------- lifecycle
echo "== lifecycle $(date +%T)"
# The app launches since the boot add load too: the lifecycle timings need a settled host.
settle_load lifecycle
for cycle in 0 1 2 3 4; do
  label=lifecycle
  [ "$cycle" = 0 ] || label=lifecycle-cycle$cycle
  check_background_close "$label"
  FROM=$(line_count "$LOG")
  LOGS_BEFORE=$(app_logs)
  foreground_app
  check_resumed "$label" "$FROM" "$LOGS_BEFORE"
  period_evidence "$label"
done
# The activity and lifecycle phases ran in the Board launch too (the same LOG).
if grep -q "IWEZ subscribe host=$ALIAS " "$LOG"; then
  verdict FAIL board/no-subscriptions "the Board subscribed a pane: $(grep -m1 "IWEZ subscribe host=$ALIAS " "$LOG")"
else
  verdict PASS board/no-subscriptions "no pane subscribed while the Board showed (launch, activity, lifecycle cycles)"
fi

# ---------------------------------------------------------------- terminal
# terminal LABEL PANE NEIGHBOUR…: a launch that opens PANE
terminal() {
  local label=$1 pane=$2 missing="" n frame
  shift 2
  launch "$label" "${COMMON_ARGS[@]}" -iwez.openPane "$pane"
  check_config "$label" "$pane"
  check_live "$label" || return
  if wait_for "$LOG" "IWEZ subscribe host=$ALIAS pane=$pane lod=full max_hz=10[.0]*\$" 60 &&
    wait_for "$LOG" "IWEZ frame pane=$pane n=" 60; then
    sleep 4
    frame=$(last_match "$LOG" "IWEZ frame pane=$pane n=")
    verdict PASS "$label/frames" "${frame#*IWEZ }"
  else
    verdict FAIL "$label/frames" "subscribe: $(first_match "$LOG" "IWEZ subscribe host=$ALIAS pane=$pane " | ev); no frame line for pane $pane"
  fi
  for n in "$@"; do
    wait_for "$LOG" "IWEZ subscribe host=$ALIAS pane=$n lod=full max_hz=2[.0]*\$" 20 || missing+=" $n"
  done
  if [ -z "$missing" ]; then
    verdict PASS "$label/prefetch" "neighbours $* subscribed at full detail, 2 Hz"
  else
    verdict FAIL "$label/prefetch" "neighbours not subscribed at full detail, 2 Hz:$missing"
  fi
  shot "$label"
}
terminal 04-terminal-busy "$PANE_RELAY_BUSY" "$PANE_RELAY_AGENT" "$PANE_STATUS_SPINNER"
RESTORED=$(first_match "$LOG" 'IWEZ snapshot restored ')
if [ -n "$RESTORED" ] && [ "$(kv "$RESTORED" hosts)" -ge 1 ] 2>/dev/null; then
  verdict PASS terminal/cold-start-restore "${RESTORED#*IWEZ }"
else
  verdict FAIL terminal/cold-start-restore "${RESTORED:-no snapshot restored line}"
fi

# ---------------------------------------------------------------- snapshot with rows, offline
echo "== snapshot $(date +%T)"
check_background_close snapshot
if [ -n "$SAVED" ] && listed "$PANE_RELAY_BUSY" "$(kv "$SAVED" pane_ids)"; then
  verdict PASS snapshot/rows-saved "the busy pane's rows are in the snapshot: ${SAVED#*IWEZ }"
else
  verdict FAIL snapshot/rows-saved "want pane $PANE_RELAY_BUSY in pane_ids: ${SAVED:-no snapshot saved line}"
fi
SSHD=$(sshd_pid)
if [ -n "$SSHD" ]; then
  kill "$SSHD"
  for ((i = 0; i < 40; i++)); do sshd_pid >/dev/null || break; sleep 0.25; done
fi
if [ -n "$SSHD" ] && ! sshd_pid >/dev/null; then
  verdict PASS snapshot/sshd-stopped "throwaway sshd $SSHD stopped; the mux keeps running"
else
  verdict FAIL snapshot/sshd-stopped "the throwaway sshd (pidfile $D/sshd.pid) could not be proven or stopped"
fi
# The period ends with the next launch, which terminates the backgrounded app.
period_evidence snapshot
# Offline launches whose log never shows the host live: "<trace file> <launch log>" per line.
# Their traces must hold no PDU at all (nothing was ever connected to send one to).
OFFLINE_TRACES=""
# offline_launch LABEL PANE: cold launch while the sshd is down
offline_launch() {
  local cfg
  launch "$1" "${COMMON_ARGS[@]}" -iwez.openPane "$2"
  wait_for "$LOG" 'IWEZ (snapshot (restored|none|load-error|unavailable)|startup-failed)' 60
  RESTORED=$(first_match "$LOG" 'IWEZ snapshot restored ')
  if listed "$PANE_RELAY_BUSY" "$(kv "$RESTORED" pane_ids)"; then
    verdict PASS "$1/restored" "${RESTORED#*IWEZ }"
  else
    verdict FAIL "$1/restored" "want pane $PANE_RELAY_BUSY restored: ${RESTORED:-no snapshot restored line}"
  fi
  wait_for "$LOG" "IWEZ config host=$ALIAS " 30
  cfg=$(first_match "$LOG" "IWEZ config host=$ALIAS ")
  OFFLINE_TRACES+="$(basename "$(kv "$cfg" pdu_trace)") $LOG"$'\n'
  if wait_for "$LOG" "IWEZ state host=$ALIAS offline" 45; then
    verdict PASS "$1/offline" "$(first_match "$LOG" "IWEZ state host=$ALIAS offline" | ev 200)"
  else
    verdict FAIL "$1/offline" "not offline within 45 s: $(last_match "$LOG" "IWEZ state host=$ALIAS " | ev 200)"
  fi
  sleep 3
  shot "$1"
}
offline_launch 06-offline-board "$NO_PANE"
offline_launch 07-stale-terminal "$PANE_RELAY_BUSY"
FROM=$(line_count "$LOG")
if bounded 180 "$ROOT/scripts/throwaway.sh" up --name "$NAME" --sshd "$SSHD_PORT" >>"$RUN/throwaway.log" 2>&1 && sshd_pid >/dev/null; then
  verdict PASS snapshot/sshd-restarted "throwaway sshd $(sshd_pid) with the same host key"
else
  verdict FAIL snapshot/sshd-restarted "throwaway.sh up could not restart the sshd; see throwaway.log"
fi
if wait_for "$LOG" "IWEZ state host=$ALIAS live" 60 "$FROM"; then
  LIVE_AT=$(line_of "$LOG" "IWEZ state host=$ALIAS live" "$FROM")
  if wait_for "$LOG" "IWEZ frame pane=$PANE_RELAY_BUSY n=" 60 "$LIVE_AT"; then
    verdict PASS snapshot/reconnect-live "$(first_match "$LOG" "IWEZ state host=$ALIAS live" "$FROM" | ev); $(first_match "$LOG" "IWEZ frame pane=$PANE_RELAY_BUSY n=" "$LIVE_AT" | ev)"
  else
    verdict FAIL snapshot/reconnect-live "live again, but no frame for pane $PANE_RELAY_BUSY after it"
  fi
  sleep 2
  shot 07-stale-terminal-live
else
  verdict FAIL snapshot/reconnect-live "not live within 60 s of the sshd restart: $(last_match "$LOG" "IWEZ state host=$ALIAS " "$FROM" | ev 200)"
fi

# ---------------------------------------------------------------- reconnect
terminal 05-terminal-agent "$PANE_RELAY_AGENT" "$PANE_IWEZ_MASTER" "$PANE_RELAY_BUSY"
echo "== reconnect $(date +%T)"
SSHD=$(sshd_pid)
KIDS=""
[ -z "$SSHD" ] || KIDS=$(sshd_children "$SSHD" | tr '\n' ' ')
FROM=$(line_count "$LOG")
if [ -n "$KIDS" ]; then
  # shellcheck disable=SC2086
  kill $KIDS 2>/dev/null
  if wait_for "$LOG" "IWEZ state host=$ALIAS (offline|connecting)" 30 "$FROM" &&
    DROP_AT=$(line_of "$LOG" "IWEZ state host=$ALIAS (offline|connecting)" "$FROM") &&
    wait_for "$LOG" "IWEZ state host=$ALIAS live" 20 "$DROP_AT"; then
    LIVE_AT=$(line_of "$LOG" "IWEZ state host=$ALIAS live" "$DROP_AT")
    if wait_for "$LOG" "IWEZ frame pane=$PANE_RELAY_AGENT n=" 30 "$LIVE_AT"; then
      verdict PASS reconnect "killed sshd session processes $KIDS(children of $SSHD); $(first_match "$LOG" "IWEZ state host=$ALIAS (offline|connecting)" "$FROM" | ev 120) → $(first_match "$LOG" "IWEZ state host=$ALIAS live" "$DROP_AT" | ev); $(first_match "$LOG" "IWEZ frame pane=$PANE_RELAY_AGENT n=" "$LIVE_AT" | ev)"
    else
      verdict FAIL reconnect "live again, but no frame for pane $PANE_RELAY_AGENT after it"
    fi
  else
    verdict FAIL reconnect "no drop and live again within the bounds: $(last_match "$LOG" "IWEZ state host=$ALIAS " "$FROM" | ev 200)"
  fi
  shot 05-terminal-agent-reconnected
else
  verdict FAIL reconnect "no sshd session process under the throwaway sshd ${SSHD:-(not proven)}"
fi

# ---------------------------------------------------------------- host-key trust
EMPTY_TRACES=" "
# host_key_stop LABEL PIN|- STATE ERE: a Board launch that must stop at the host key
host_key_stop() {
  local label=$1 pin=$2 want=$3 cfg at why=""
  seed_args "$pin"
  launch "$label" "${SEED_ARGS[@]}" -iwez.openPane "$NO_PANE"
  if [ "$pin" = - ]; then check_config "$label" "$NO_PANE" none; else check_config "$label" "$NO_PANE" "$pin"; fi
  cfg=$(first_match "$LOG" "IWEZ config host=$ALIAS ")
  EMPTY_TRACES+="$(basename "$(kv "$cfg" pdu_trace)") "
  if wait_for "$LOG" "IWEZ state host=$ALIAS $want" 60; then
    at=$(line_of "$LOG" "IWEZ state host=$ALIAS $want")
    sleep 12
    [ -z "$(first_match "$LOG" "IWEZ state host=$ALIAS (connecting|live)" "$at")" ] || why+=" retried: $(first_match "$LOG" "IWEZ state host=$ALIAS (connecting|live)" "$at" | ev 120)"
    [ -z "$(first_match "$LOG" 'IWEZ signer sign')" ] || why+=" signed: $(first_match "$LOG" 'IWEZ signer sign' | ev)"
    if [ -z "$why" ]; then
      verdict PASS "$label/stop" "$(first_match "$LOG" "IWEZ state host=$ALIAS $want" | ev); no signature, no retry in 12 s"
    else
      verdict FAIL "$label/stop" "${why# }"
    fi
  else
    verdict FAIL "$label/stop" "no '$want' within 60 s: $(last_match "$LOG" "IWEZ state host=$ALIAS " | ev 200)"
  fi
  shot "$label"
}
host_key_stop 08-tofu - "host_key_unknown host_name=127[.]0[.]0[.]1 port=$SSHD_PORT offered=$(literal "$HOST_KEY")\$"
host_key_stop 09-mismatch "$WRONG_PIN" \
  "host_key_mismatch host_name=127[.]0[.]0[.]1 port=$SSHD_PORT expected=$(literal "$WRONG_PIN") offered=$(literal "$HOST_KEY")\$"

# ---------------------------------------------------------------- screens
# screen LABEL SCREEN: a launch showing SCREEN over the Board (the record pinned again)
screen() {
  launch "$1" "${COMMON_ARGS[@]}" -iwez.openPane "$NO_PANE" -iwez.openScreen "$2"
  check_config "$1" "$NO_PANE"
  if [ "$(kv "$(first_match "$LOG" 'IWEZ launch ')" open_screen)" = "$2" ]; then
    verdict PASS "$1/open-screen" "$(first_match "$LOG" 'IWEZ launch ' | ev)"
  else
    verdict FAIL "$1/open-screen" "launch line: $(first_match "$LOG" 'IWEZ launch ' | ev)"
  fi
  check_live "$1"
}
screen 10-debug debug
sleep 10 # a few 1 Hz ingest samples from the busy fixture panes
shot 10-debug
screen 11-host-setup hostSetup
sleep 3
shot 11-host-setup

# ---------------------------------------------------------------- codec gate
echo "== codec $(date +%T)"
if bounded 60 "$ROOT/scripts/throwaway.sh" fake-codec --name "$NAME" --codec 46 >"$RUN/fake-codec.txt" 2>&1 &&
  grep -q "^fake-codec socket $D/fake-codec.sock codec 46 pid " "$RUN/fake-codec.txt"; then
  verdict PASS codec/server "$(head -n 1 "$RUN/fake-codec.txt")"
  CODEC_SEED=$(printf '{"id":"%s","alias":"%s","sshHost":"127.0.0.1","port":%d,"user":"%s","pinnedHostKey":"%s","socketPath":"%s/fake-codec.sock"}' \
    "$CODEC_SEED_ID" "$CODEC_ALIAS" "$SSHD_PORT" "$(id -un)" "$HOST_KEY" "$D")
  # The m0sim record is already stored (pinned); this launch adds the codecfake record.
  launch 12-codec -iwez.seedHost "$CODEC_SEED" -iwez.pduTrace YES -iwez.openPane "$NO_PANE"
  if wait_for "$LOG" "IWEZ state host=$CODEC_ALIAS codec_mismatch server=46 client=45" 60; then
    verdict PASS codec/mismatch "$(first_match "$LOG" "IWEZ state host=$CODEC_ALIAS codec_mismatch" | ev)"
  else
    verdict FAIL codec/mismatch "no codec_mismatch server=46 client=45: $(last_match "$LOG" "IWEZ state host=$CODEC_ALIAS " | ev 200)"
  fi
  if wait_for "$LOG" "IWEZ state host=$ALIAS live" 60; then
    sleep 5
    if [ -z "$(first_match "$LOG" "IWEZ state host=$ALIAS (offline|codec_mismatch|closed)")" ]; then
      verdict PASS codec/other-host-live "$(first_match "$LOG" "IWEZ state host=$ALIAS live" | ev)"
    else
      verdict FAIL codec/other-host-live "$(first_match "$LOG" "IWEZ state host=$ALIAS (offline|codec_mismatch|closed)" | ev 200)"
    fi
  else
    verdict FAIL codec/other-host-live "m0sim not live: $(last_match "$LOG" "IWEZ state host=$ALIAS " | ev 200)"
  fi
  shot 12-codec-board
else
  verdict FAIL codec/server "throwaway.sh fake-codec failed: $(tr '\n' ' ' <"$RUN/fake-codec.txt")"
fi
bounded 120 xcrun simctl terminate "$U" "$BUNDLE" >/dev/null 2>&1
fi

# ---------------------------------------------------------------- m1
M1_CHECK=$ROOT/scripts/m1-exercise-check.sh
# The pauses the exercise dwells in on every device; the iPad adds split-view
M1_PAUSES="keyboard-up paste-confirm accessory-docked key-row composer copy-sheet actions-menu"
# The m1 launches' trace files: checked with --expect by m1_exercise, skipped by the trace leg
M1_TRACES=" "
SAMPLER_PID=""
# The longest wait of each exercise pause for its acknowledgement (-iwez.exercisePauseMs): more
# than a bounded screenshot (60 s) takes
EXERCISE_PAUSE_MS=90000
# ack_pause STATE: acknowledges STATE's screenshot by creating Documents/exercise-ack-STATE in the
# app's data container (C), which ends the app's pause
ack_pause() {
  [[ $1 =~ ^[a-z][a-z-]*$ ]] && [ -n "$C" ] || { echo "cannot acknowledge pause '$1' (container '${C:-}')"; return 1; }
  : >"$C/Documents/exercise-ack-$1" || echo "acknowledging pause $1 failed"
}
# mux_final LABEL DIR CMD…: appends CMD's output (the throwaway's `query final`) to
# DIR/mux-samples.txt; LABEL/mux-final fails with CMD's exit status, output and stderr when it
# printed no `final <ms> list <json>` and `final <ms> clients <json>` line
mux_final() {
  local label=$1 dir=$2 status
  shift 2
  bounded 60 "$@" >"$dir/mux-final.txt" 2>"$dir/mux-final.err"
  status=$?
  cat "$dir/mux-final.txt" >>"$dir/mux-samples.txt"
  cat "$dir/mux-final.err" >>"$dir/mux-samples.err"
  awk '$1 == "final" && $3 == "list" && $4 != "null" { l = 1 } $1 == "final" && $3 == "clients" && $4 != "null" { c = 1 }
    END { exit !(l && c) }' "$dir/mux-final.txt" ||
    verdict FAIL "$label/mux-final" "query final (exit $status) printed no final list and clients line; stdout: $(head -c 300 "$dir/mux-final.txt" | tr '\n' ' ') stderr: $(tail -n 5 "$dir/mux-final.err" | tr '\n' ' ')"
}
# m1_preclean: kills the panes an earlier m1 run left in workspace m1ex or m1ex-renamed, so each run
# sees only its own new workspace
m1_preclean() {
  local p list=$RUN/m1-preclean-list.json
  bounded 30 wz list --format json >"$list" 2>/dev/null || return 0
  for p in $(/usr/bin/perl -MJSON::PP -e \
    'local $/; for (@{decode_json(<STDIN>)}) { print "$_->{pane_id}\n" if $_->{workspace} =~ /^m1ex(-renamed)?$/ }' <"$list"); do
    bounded 30 wz kill-pane --pane-id "$p" >/dev/null 2>&1
  done
}
# m1_exercise LABEL KEYS_PANE iphone|ipad: the scripted M1 exercise on KEYS_PANE (see the header);
# its samples, keys-pane text, checker output and trace copies go to $RUN/LABEL/
m1_exercise() {
  local label=$1 pane=$2 device=$3 dir=$RUN/$1 line key state seen=" " deadline v name detail finished
  local cfg trace rel expected ipad=()
  mkdir -p "$dir"
  m1_preclean
  seed_args "$HOST_KEY"
  # The first sample is taken before the launch, so it shows the mux before any action.
  "$ROOT/scripts/throwaway.sh" query sample 1800 --name "$NAME" >"$dir/mux-samples.txt" 2>"$dir/mux-samples.err" &
  SAMPLER_PID=$!
  sleep 1
  # No acknowledgement from an earlier run may end a pause early (the app removes them too).
  [ -z "$C" ] || rm -f "$C"/Documents/exercise-ack-*
  # -iwez.hardwareKeyboard NO: the Simulator reports the Mac's keyboard, which hides the accessory
  # bar (§7.5); the exercise verifies the docked bar and the soft-keyboard path.
  launch "$label" "${SEED_ARGS[@]}" -iwez.seedOnly YES -iwez.openPane "$pane" -iwez.exercise m1 \
    -iwez.exercisePauseMs "$EXERCISE_PAUSE_MS" -iwez.hardwareKeyboard NO
  check_config "$label" "$pane"
  check_live "$label"
  wait_for "$LOG" 'IWEZ exercise (start|refused|done) ' 120
  # Each pause: a screenshot, then its acknowledgement, which lets the app go on. Pauses logged
  # before `exercise done` was seen are all handled before the loop ends.
  deadline=$((SECONDS + 1200))
  while :; do
    finished=$(first_match "$LOG" 'IWEZ exercise done ')
    while IFS= read -r line; do
      state=$(kv "$line" state)
      key="$(kv "$line" t_ms):$state"
      case $seen in *" $key "*) continue ;; esac
      seen+="$key "
      sleep 0.8
      shot "$label-pause-$state"
      ack_pause "$state"
    done < <(grep 'IWEZ exercise pause ' "$LOG")
    [ -z "$finished" ] || break
    [ $SECONDS -lt $deadline ] || break
    sleep 0.3
  done
  [ -n "$(first_match "$LOG" 'IWEZ exercise done ')" ] ||
    verdict FAIL "$label/exercise" "no 'exercise done' within 1200 s: $(last_match "$LOG" 'IWEZ exercise ' | ev)"
  # The final state, while the app is still connected (its client shows in list-clients).
  sleep 2
  stop_tree "$SAMPLER_PID"
  SAMPLER_PID=""
  mux_final "$label" "$dir" "$ROOT/scripts/throwaway.sh" query final --name "$NAME"
  bounded 30 wz get-text --pane-id "$pane" --start-line -3500 >"$dir/keys-text.txt" 2>&1
  shot "$label-done"
  [ "$device" = ipad ] && ipad=(--ipad)
  "$M1_CHECK" --log "$LOG" --mux "$dir/mux-samples.txt" --keys-text "$dir/keys-text.txt" --keys-pane "$pane" \
    ${ipad[@]+"${ipad[@]}"} >"$dir/check.txt" 2>&1
  while read -r v name detail; do
    case $v in PASS | FAIL) verdict "$v" "$label/$name" "$detail" ;; esac
  done <"$dir/check.txt"
  grep -Eq '^(PASS|FAIL) ' "$dir/check.txt" ||
    verdict FAIL "$label/check" "m1-exercise-check.sh printed no verdict: $(head -n 3 "$dir/check.txt" | tr '\n' ' ')"
  for state in $M1_PAUSES ${ipad[@]+split-view}; do
    if [ -s "$RUN/$label-pause-$state.png" ]; then
      verdict PASS "$label/shot/$state" "$label-pause-$state.png"
    else
      verdict FAIL "$label/shot/$state" "no screenshot: the pause was not logged, or the screenshot failed"
    fi
  done
  # The trace, complete once the app has ended, against the exercise's own expected list.
  cfg=$(first_match "$LOG" "IWEZ config host=$ALIAS ")
  trace=$(basename "$(kv "$cfg" pdu_trace)")
  rel=$(kv "$(first_match "$LOG" 'IWEZ exercise expected ')" path)
  rel=${rel#Documents/}
  bounded 120 xcrun simctl terminate "$U" "$BUNDLE" >/dev/null 2>&1
  sleep 1
  M1_TRACES+="$trace "
  expected=$dir/$(basename "$rel")
  if [ -n "$trace" ] && [ -f "$C/Documents/traces/$trace" ] && [ -n "$rel" ] && [[ $rel != *..* ]] &&
    [ -f "$C/Documents/$rel" ]; then
    cp "$C/Documents/traces/$trace" "$C/Documents/$rel" "$dir/"
    if "$ROOT/scripts/pdu-trace-check.sh" --expect "$expected" "$dir/$trace" >"$dir/trace-check.txt" 2>&1; then
      verdict PASS "$label/trace" "$trace --expect $(basename "$rel"): $(grep -h '^summary' "$dir/trace-check.txt")"
    else
      verdict FAIL "$label/trace" "$trace --expect $(basename "$rel"): $(grep -h -e '^summary' -e '^FAIL' "$dir/trace-check.txt" | tr '\n' ' ')"
    fi
  else
    verdict FAIL "$label/trace" "trace '${trace:-none}' or expected list '${rel:-none}' missing in the app's Documents/"
  fi
}

# ---------------------------------------------------------------- m2
# The pauses of the M2 exercise (M2ExerciseStep): a screenshot each; the splits and second-window
# pauses on the iPad always, on the iPhone only where their steps ran (not skipped).
M2_PAUSES="render selection-menu copy-sheet reader saved-commands accessory-docked split-tab overview"
M2_OPTIONAL_PAUSES="splits second-window"
# m2_preclean: kills the panes an earlier m2 run left in workspace m2, so each run's workspace holds
# only its own fixture panes (the checker builds the pane order from the whole workspace)
m2_preclean() {
  local p list=$RUN/m2-preclean-list.json
  bounded 30 wz list --format json >"$list" 2>/dev/null || return 0
  for p in $(/usr/bin/perl -MJSON::PP -e \
    'local $/; for (@{decode_json(<STDIN>)}) { print "$_->{pane_id}\n" if $_->{workspace} eq "m2" }' <"$list"); do
    bounded 30 wz kill-pane --pane-id "$p" >/dev/null 2>&1
  done
}
# m2_exercise LABEL pad|phone: the fixture panes (scripts/m2-fixtures.sh spawn), then the scripted
# M2 exercise on the keys pane (see the header), checked with m2-exercise-check.sh --device pad|phone;
# its samples, keys- and mouse-pane text, checker output and trace copies go to $RUN/LABEL/. The
# image-paste step uploads into $D/upload: the uploaded file must have the PNG's sha256, and is then
# deleted (that file only).
m2_exercise() {
  local label=$1 device=$2 dir=$RUN/$1 line key state seen=" " deadline v name detail finished cfg trace rel expected
  local M2_KEYS="" M2_SPLIT="" M2_MOUSE="" M2_TEXT="" pauses upload path sha have
  mkdir -p "$dir"
  m2_preclean
  if ! eval "$(bounded 120 "$ROOT/scripts/m2-fixtures.sh" spawn --name "$NAME" --where mac 2>>"$RUN/throwaway.log" |
    grep -E '^M2_[A-Z]+=[0-9]+$')" || ! [[ $M2_KEYS =~ ^[0-9]+$ && $M2_TEXT =~ ^[0-9]+$ && $M2_MOUSE =~ ^[0-9]+$ ]]; then
    verdict FAIL "$label/fixtures" "scripts/m2-fixtures.sh spawn did not report the m2 panes; see throwaway.log"
    return
  fi
  verdict PASS "$label/fixtures" "workspace m2: keys $M2_KEYS, split tab $M2_SPLIT, mouse $M2_MOUSE, text $M2_TEXT (80 columns)"
  seed_args "$HOST_KEY"
  "$ROOT/scripts/throwaway.sh" query sample 1800 --name "$NAME" >"$dir/mux-samples.txt" 2>"$dir/mux-samples.err" &
  SAMPLER_PID=$!
  sleep 1
  [ -z "$C" ] || rm -f "$C"/Documents/exercise-ack-*
  launch "$label" "${SEED_ARGS[@]}" -iwez.seedOnly YES -iwez.seedUploadDir "$D/upload" -iwez.openPane "$M2_KEYS" \
    -iwez.exercise m2 -iwez.exercisePanes "text=$M2_TEXT,mouse=$M2_MOUSE,split=$M2_SPLIT" \
    -iwez.exercisePauseMs "$EXERCISE_PAUSE_MS" -iwez.hardwareKeyboard NO
  check_config "$label" "$M2_KEYS"
  check_live "$label"
  wait_for "$LOG" 'IWEZ exercise (start|refused|done) ' 120
  deadline=$((SECONDS + 1200))
  while :; do
    finished=$(first_match "$LOG" 'IWEZ exercise done ')
    while IFS= read -r line; do
      state=$(kv "$line" state)
      key="$(kv "$line" t_ms):$state"
      case $seen in *" $key "*) continue ;; esac
      seen+="$key "
      sleep 0.8
      shot "$label-pause-$state"
      ack_pause "$state"
    done < <(grep 'IWEZ exercise pause ' "$LOG")
    [ -z "$finished" ] || break
    [ $SECONDS -lt $deadline ] || break
    sleep 0.3
  done
  [ -n "$(first_match "$LOG" 'IWEZ exercise done ')" ] ||
    verdict FAIL "$label/exercise" "no 'exercise done' within 1200 s: $(last_match "$LOG" 'IWEZ exercise ' | ev)"
  sleep 2
  stop_tree "$SAMPLER_PID"
  SAMPLER_PID=""
  mux_final "$label" "$dir" "$ROOT/scripts/throwaway.sh" query final --name "$NAME"
  bounded 30 wz get-text --pane-id "$M2_KEYS" --start-line -3500 >"$dir/keys-text.txt" 2>&1
  bounded 30 wz get-text --pane-id "$M2_MOUSE" --start-line -3500 >"$dir/mouse-text.txt" 2>&1
  shot "$label-done"
  # The uploaded image, on this Mac (the throwaway's host): the PNG's bytes, then removed.
  upload=$(first_match "$LOG" 'IWEZ exercise step=image-paste ')
  path=$(kv "$upload" path)
  sha=$(kv "$upload" sha256)
  # Exactly one file directly in $D/upload (macOS may report it under /private), so `rm` can touch
  # nothing else.
  if [[ $path =~ ^(/private)?/tmp/iwez-$NAME/upload/iwez-paste-[A-Za-z0-9._-]+\.png$ && $path != *..* ]]; then
    have=$(shasum -a 256 "$path" 2>/dev/null | awk '{ print $1 }')
    if [ -n "$have" ] && [ "$have" = "$sha" ]; then
      verdict PASS "$label/upload-file" "$path sha256 $have (as logged)"
    else
      verdict FAIL "$label/upload-file" "$path: sha256 '${have:-missing}', logged '$sha'"
    fi
    rm -f -- "$path"
  else
    verdict FAIL "$label/upload-file" "image-paste logged no path under $D/upload: '${path:-none}'"
  fi
  pauses=$M2_PAUSES
  for state in $M2_OPTIONAL_PAUSES; do
    if [ "$device" = pad ] || grep -q "IWEZ exercise pause state=$state " "$LOG"; then pauses+=" $state"; fi
  done
  for state in $pauses; do
    if [ -s "$RUN/$label-pause-$state.png" ]; then
      verdict PASS "$label/shot/$state" "$label-pause-$state.png"
    else
      verdict FAIL "$label/shot/$state" "no screenshot: the pause was not logged, or the screenshot failed"
    fi
  done
  cfg=$(first_match "$LOG" "IWEZ config host=$ALIAS ")
  trace=$(basename "$(kv "$cfg" pdu_trace)")
  rel=$(kv "$(first_match "$LOG" 'IWEZ exercise expected ')" path)
  rel=${rel#Documents/}
  bounded 120 xcrun simctl terminate "$U" "$BUNDLE" >/dev/null 2>&1
  sleep 1
  expected=$dir/$(basename "$rel")
  if [ -n "$trace" ] && [ -f "$C/Documents/traces/$trace" ] && [ -n "$rel" ] && [[ $rel != *..* ]] &&
    [ -f "$C/Documents/$rel" ]; then
    cp "$C/Documents/traces/$trace" "$C/Documents/$rel" "$dir/"
    if "$ROOT/scripts/pdu-trace-check.sh" --expect "$expected" "$dir/$trace" >"$dir/trace-check.txt" 2>&1; then
      verdict PASS "$label/trace" "$trace --expect $(basename "$rel"): $(grep -h '^summary' "$dir/trace-check.txt")"
    else
      verdict FAIL "$label/trace" "$trace --expect $(basename "$rel"): $(grep -h -e '^summary' -e '^FAIL' "$dir/trace-check.txt" | tr '\n' ' ')"
    fi
  else
    verdict FAIL "$label/trace" "trace '${trace:-none}' or expected list '${rel:-none}' missing in the app's Documents/"
    trace=missing-trace.log
    : >"$dir/$trace"
  fi
  local window_mode=any
  [ "$device" != pad ] || [ "$M2_WINDOWING" = default ] || window_mode=concurrent
  "$ROOT/scripts/m2-exercise-check.sh" --device "$device" --window-mode "$window_mode" --log "$LOG" \
    --mux "$dir/mux-samples.txt" --keys-text "$dir/keys-text.txt" --mouse-text "$dir/mouse-text.txt" \
    --trace "$dir/$trace" --keys-pane "$M2_KEYS" --text-pane "$M2_TEXT" \
    >"$dir/check.txt" 2>&1
  while read -r v name detail; do
    case $v in PASS | FAIL) verdict "$v" "$label/$name" "$detail" ;; esac
  done <"$dir/check.txt"
  grep -Eq '^(PASS|FAIL) ' "$dir/check.txt" ||
    verdict FAIL "$label/check" "m2-exercise-check.sh printed no verdict: $(head -n 3 "$dir/check.txt" | tr '\n' ' ')"
}
if [ "$PARTS" = m2 ]; then
  m2_exercise ipad-02-m2 pad
  retire_simulator
  # The iPhone (§7.3: the tab swipe pages there; compact, one scene): its own simulator and key.
  SIM_TAG=iphone-
  new_simulator "iwez-m2-$STAMP-iphone" "$DEVICE_TYPE"
  device_key iphone-01-first-launch
  if bounded 30 "$ROOT/scripts/throwaway.sh" add-key --name "$NAME" "$KEY_LINE" >>"$RUN/throwaway.log" 2>&1 &&
    grep -qF "${KEY_LINE#* }" "$D/authorized_keys"; then
    verdict PASS iphone-throwaway "the iPhone simulator's key authorized only in $D/authorized_keys"
    m2_exercise iphone-02-m2 phone
  else
    verdict FAIL iphone-throwaway "the iPhone simulator's key could not be authorized; see throwaway.log"
  fi
  retire_simulator
  [ "$FAILS" = 0 ]
  return
fi

# ---------------------------------------------------------------- m3
# The pauses of the M3 exercise (resize to phone, §10.6): a screenshot each
M3_PAUSES="resize-ask phone-sized restored"
# m3_preclean: kills the panes an earlier m3 run left in workspace m3, so each run's fixture is its
# own two-pane tab
m3_preclean() {
  local p list=$RUN/m3-preclean-list.json
  bounded 30 wz list --format json >"$list" 2>/dev/null || return 0
  for p in $(/usr/bin/perl -MJSON::PP -e \
    'local $/; for (@{decode_json(<STDIN>)}) { print "$_->{pane_id}\n" if $_->{workspace} eq "m3" }' <"$list"); do
    bounded 30 wz kill-pane --pane-id "$p" >/dev/null 2>&1
  done
}
# m3_exercise LABEL pad|phone: the fixture (scripts/m2-fixtures.sh m3-split), then the scripted M3
# exercise on its active pane P (see the header), checked with m3-exercise-check.sh --device
# pad|phone; its samples, checker output and trace copies go to $RUN/LABEL/
m3_exercise() {
  local label=$1 device=$2 dir=$RUN/$1 line key state seen=" " deadline finished cfg trace rel expected v name detail
  local M3_PANE="" M3_OTHER=""
  mkdir -p "$dir"
  m3_preclean
  if ! eval "$(bounded 120 "$ROOT/scripts/m2-fixtures.sh" m3-split --name "$NAME" --where mac 2>>"$RUN/throwaway.log" |
    grep -E '^M3_[A-Z]+=[0-9]+$')" || ! [[ $M3_PANE =~ ^[0-9]+$ && $M3_OTHER =~ ^[0-9]+$ ]]; then
    verdict FAIL "$label/fixtures" "scripts/m2-fixtures.sh m3-split did not report the m3 panes; see throwaway.log"
    return
  fi
  verdict PASS "$label/fixtures" "workspace m3: pane $M3_PANE (active) split right of $M3_OTHER"
  seed_args "$HOST_KEY"
  # The first sample is taken before the launch: the layout the restores must return to.
  "$ROOT/scripts/throwaway.sh" query sample 1800 --name "$NAME" >"$dir/mux-samples.txt" 2>"$dir/mux-samples.err" &
  SAMPLER_PID=$!
  sleep 1
  [ -z "$C" ] || rm -f "$C"/Documents/exercise-ack-*
  launch "$label" "${SEED_ARGS[@]}" -iwez.seedOnly YES -iwez.openPane "$M3_PANE" -iwez.exercise m3 \
    -iwez.exercisePanes "other=$M3_OTHER" -iwez.exercisePauseMs "$EXERCISE_PAUSE_MS" -iwez.hardwareKeyboard NO
  check_config "$label" "$M3_PANE"
  check_live "$label"
  wait_for "$LOG" 'IWEZ exercise (start|refused|done) ' 120
  deadline=$((SECONDS + 1200))
  while :; do
    finished=$(first_match "$LOG" 'IWEZ exercise done ')
    while IFS= read -r line; do
      state=$(kv "$line" state)
      key="$(kv "$line" t_ms):$state"
      case $seen in *" $key "*) continue ;; esac
      seen+="$key "
      sleep 0.8
      shot "$label-pause-$state"
      ack_pause "$state"
    done < <(grep 'IWEZ exercise pause ' "$LOG")
    [ -z "$finished" ] || break
    [ $SECONDS -lt $deadline ] || break
    sleep 0.3
  done
  [ -n "$(first_match "$LOG" 'IWEZ exercise done ')" ] ||
    verdict FAIL "$label/exercise" "no 'exercise done' within 1200 s: $(last_match "$LOG" 'IWEZ exercise ' | ev)"
  sleep 2
  stop_tree "$SAMPLER_PID"
  SAMPLER_PID=""
  mux_final "$label" "$dir" "$ROOT/scripts/throwaway.sh" query final --name "$NAME"
  shot "$label-done"
  for state in $M3_PAUSES; do
    if [ -s "$RUN/$label-pause-$state.png" ]; then
      verdict PASS "$label/shot/$state" "$label-pause-$state.png"
    else
      verdict FAIL "$label/shot/$state" "no screenshot: the pause was not logged, or the screenshot failed"
    fi
  done
  # The trace, complete once the app has ended, and the exercise's own expected list.
  cfg=$(first_match "$LOG" "IWEZ config host=$ALIAS ")
  trace=$(basename "$(kv "$cfg" pdu_trace)")
  rel=$(kv "$(first_match "$LOG" 'IWEZ exercise expected ')" path)
  rel=${rel#Documents/}
  bounded 120 xcrun simctl terminate "$U" "$BUNDLE" >/dev/null 2>&1
  sleep 1
  if [ -n "$trace" ] && [ -f "$C/Documents/traces/$trace" ]; then
    cp "$C/Documents/traces/$trace" "$dir/"
  else
    verdict FAIL "$label/trace" "trace '${trace:-none}' missing in the app's Documents/"
    trace=missing-trace.log
    : >"$dir/$trace"
  fi
  if [ -n "$rel" ] && [[ $rel != *..* ]] && [ -f "$C/Documents/$rel" ]; then
    cp "$C/Documents/$rel" "$dir/"
    expected=$dir/$(basename "$rel")
  else
    expected=$dir/missing-expected-list
  fi
  "$ROOT/scripts/m3-exercise-check.sh" --device "$device" --log "$LOG" --mux "$dir/mux-samples.txt" \
    --trace "$dir/$trace" --expect "$expected" --pane "$M3_PANE" --other "$M3_OTHER" >"$dir/check.txt" 2>&1
  while read -r v name detail; do
    case $v in PASS | FAIL) verdict "$v" "$label/$name" "$detail" ;; esac
  done <"$dir/check.txt"
  grep -Eq '^(PASS|FAIL) ' "$dir/check.txt" ||
    verdict FAIL "$label/check" "m3-exercise-check.sh printed no verdict: $(head -n 3 "$dir/check.txt" | tr '\n' ' ')"
}
if [ "$PARTS" = m3 ]; then
  m3_exercise iphone-02-m3 phone
  retire_simulator
  # The iPad (regular width): its own simulator and key.
  SIM_TAG=ipad-
  new_simulator "iwez-m3-$STAMP-ipad" "$IPAD_DEVICE_TYPE"
  device_key ipad-01-first-launch
  if bounded 30 "$ROOT/scripts/throwaway.sh" add-key --name "$NAME" "$KEY_LINE" >>"$RUN/throwaway.log" 2>&1 &&
    grep -qF "${KEY_LINE#* }" "$D/authorized_keys"; then
    verdict PASS ipad-throwaway "the iPad simulator's key authorized only in $D/authorized_keys"
    m3_exercise ipad-02-m3 pad
  else
    verdict FAIL ipad-throwaway "the iPad simulator's key could not be authorized; see throwaway.log"
  fi
  retire_simulator
  [ "$FAILS" = 0 ]
  return
fi
m1_exercise 13-m1 "$PANE_KEYS" iphone

# ---------------------------------------------------------------- traces
# browse_traces PREFIX: every PDU trace in the current simulator's app container, except the m1
# launches' (checked above), as the trace leg describes; check names PREFIXtrace/<file>
browse_traces() {
  local t base n count=0 offline_log
  mkdir -p "$RUN/${1}traces"
  for t in "$C"/Documents/traces/pdu-*.log; do
    [ -f "$t" ] || continue
    count=$((count + 1))
    base=$(basename "$t" .log)
    case $M1_TRACES in *" $base.log "*) continue ;; esac
    cp "$t" "$RUN/${1}traces/"
    case $EMPTY_TRACES in
      *" $base.log "*)
        n=$(grep -c ' pdu=' "$t")
        if [ "$n" = 0 ]; then
          verdict PASS "${1}trace/$base" "no PDU sent: the launch stopped at the host key"
        else
          verdict FAIL "${1}trace/$base" "$n PDUs sent although the launch stopped at the host key"
        fi
        continue
        ;;
    esac
    offline_log=$(awk -v f="$base.log" '$1 == f { print $2; exit }' <<<"$OFFLINE_TRACES")
    if [ -n "$offline_log" ] && [ -z "$(first_match "$offline_log" "IWEZ state host=$ALIAS live")" ]; then
      n=$(grep -c ' pdu=' "$t")
      if [ "$n" = 0 ]; then
        verdict PASS "${1}trace/$base" "no PDU sent: never connected ($(basename "$offline_log") has no live state)"
      else
        verdict FAIL "${1}trace/$base" "$n PDUs sent although $(basename "$offline_log") never reached live"
      fi
      continue
    fi
    if "$ROOT/scripts/pdu-trace-check.sh" "$t" >"$RUN/${1}traces/$base.check" 2>&1; then
      verdict PASS "${1}trace/$base" "$(grep -h '^summary' "$RUN/${1}traces/$base.check")"
    else
      verdict FAIL "${1}trace/$base" "$(grep -h -e '^summary' -e '^FAIL' "$RUN/${1}traces/$base.check" | tr '\n' ' ')"
    fi
  done
  [ "$count" -gt 0 ] || verdict FAIL "${1}trace" "no Documents/traces/pdu-*.log in the app container"
}
browse_traces ""

# ---------------------------------------------------------------- m1-ipad
retire_simulator
SIM_TAG=ipad-
new_simulator "iwez-m1-$STAMP-ipad" "$IPAD_DEVICE_TYPE"
device_key ipad-01-first-launch
if bounded 30 "$ROOT/scripts/throwaway.sh" add-key --name "$NAME" "$KEY_LINE" >>"$RUN/throwaway.log" 2>&1 &&
  grep -qF "${KEY_LINE#* }" "$D/authorized_keys"; then
  verdict PASS ipad-throwaway "the iPad simulator's key authorized only in $D/authorized_keys"
else
  verdict FAIL ipad-throwaway "the iPad simulator's key could not be authorized; see throwaway.log"
  exit 1
fi
IPAD_KEYS=$(bounded 60 "$ROOT/scripts/throwaway.sh" keys --name "$NAME" --workspace keys-ipad 2>>"$RUN/throwaway.log" |
  sed -n 's/^PANE_KEYS=//p')
if [[ $IPAD_KEYS =~ ^[0-9]+$ ]]; then
  m1_exercise ipad-02-m1 "$IPAD_KEYS" ipad
  browse_traces ipad-
else
  verdict FAIL ipad-02-m1 "no keys pane for the iPad (throwaway.sh keys); see throwaway.log"
fi
retire_simulator
[ "$FAILS" = 0 ]
}
main "$@"
exit
