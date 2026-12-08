#!/bin/bash
# The iWezUITests XCUITest target (DESIGN §12.2 "Manual, on device", automated) against a
# throwaway mux only: gesture measurements with real 149- and 299-column panes (§7.3, §7.4),
# VoiceOver reading of the visible rows, typing through the soft and hardware keyboards (§6.6),
# and the M2 tests (§10.5): long-press selection with the edit menu's Copy, the Reader, the
# overview from a bottom-bar long-press, the accessory bar's D-pad and swipe-up, the iPad split
# focus, and pinch-to-overview behind its Settings switch. All of them run in ONE xcodebuild
# batch; on the iPad, turn on UI Automation (Settings > Developer) right before the run.
#
# usage: scripts/ui-tests.sh sim|device [--no-build] [--only CLASS[/METHOD]]...
#   sim     a simulator this script creates ($SIM_DEVICE_TYPE, default "iPhone 17 Pro", iOS 27.0),
#           addressed by UDID and deleted at the end; the throwaway runs on this Mac
#           (scripts/throwaway.sh up --name uitests --sshd 2256, reached at 127.0.0.1). An iPad
#           type (e.g. SIM_DEVICE_TYPE='iPad Pro 11-inch (M4)') is put into Full Screen Apps
#           before the install (simulator/full-screen-apps: the defaults read back, and FAIL if a
#           terminal launch still got a window smaller than the screen).
#   device  the test iPad, UDID $IWEZ_IPAD_UDID, over USB; the throwaway runs ON the remote Linux
#           host (scripts/remote-throwaway.sh up --name uitests --port 2253), reached at
#           $IWEZ_REMOTE_HOST:2253 over Tailscale. The iPad must be unlocked.
#   --no-build  skip `xcodebuild build-for-testing` (reuse ios/build/DerivedData)
#   --only      run only that test class or method of iWezUITests (repeatable), e.g.
#               --only GestureMeasurementTests/testBottomBar149Columns
#   env: IWEZ_IPAD_UDID (device: the iPad's UDID, required), IWEZ_REMOTE_HOST (device: the remote
#        host's <host>.<tailnet>.ts.net name, required), IWEZ_REMOTE_USER (device: the login there,
#        required), IWEZ_REMOTE_SSH (how this Mac reaches that host over ssh, default $IWEZ_REMOTE_USER@$IWEZ_REMOTE_HOST),
#        WEZTERM_BROWSER_SCRIPT (device: the path of the wezterm-browser script the browser-login
#        test runs on the host; unset skips that test), IWEZ_RUN_DIR (the parent of the default
#        output roots, default ~/.local/state/iwez-run), IWEZ_ARTIFACTS, IWEZ_PRIVATE_RESULTS
#        (default $IWEZ_RUN_DIR/m1-ui-tests: app Documents pulls and quarantined files),
#        SIM_DEVICE_TYPE ("iPhone 17 Pro"; the exact name of an iPhone or iPad simulator device
#        type of this Xcode, `xcrun simctl list devicetypes`). Variables the environment leaves
#        unset are filled from local.env (scripts/local-env.sh).
#
# Locks: the build runs as `lockf -k -t 7200 /tmp/iwez-build.lock … xcodebuild build-for-testing`;
# the script then re-executes itself under the session lock (/tmp/ios-simulator.lock or
# /tmp/ios-device-ipad.lock, `lockf -k -t 3600`) for the whole session, and inside it runs
# `xcodebuild test-without-building` under the build lock again. Run it unwrapped: it takes its
# own locks. Started under the session lock already (`lockf -k -t 3600 SESSION_LOCK
# scripts/ui-tests.sh …`), it runs the session in the same process instead of waiting on its own
# caller forever. It refuses to start under the build lock, which it takes itself for each
# xcodebuild.
#
# Session: install the Debug app; a first launch seeds a placeholder record with empty SSH fields
# and -iwez.seedOnly YES (every other record removed, nothing connects) and reads the device key
# from Documents/iwez-pubkey.txt; the throwaway comes up and authorizes that key ONLY in its own
# authorized_keys; fixture panes are spawned (sizes checked with `list`):
#   uig149   three tabs of 149x40 bash panes; the tests open the middle one
#   uig299   three tabs of 299x40 bash panes; the tests open the middle one
#   uivo     a 40x16 pane printing vo-1…5, then rewriting vo-tick-<n> every 2 s (short rows: the
#            UI tests' VoiceOver speech capture keeps 64 characters)
#   uikeys   an 80x24 bash pane the tap-typing test types `echo ui` (soft keyboard: `echo uix`,
#            Delete) and Return into
#   uihwkeys an 80x24 fixtures/keys.pl pane (one line `k<hex> <cat -v form>` per byte it reads)
#            the hardware-key test presses keys into
#   uim2text an 80x40 pane printing scripts/m2-fixtures.sh ui-text (30 rows of `m2word …`, a
#            327-column line and a line of wide characters) for the selection and Reader tests
#   uim2keys an 80x40 fixtures/keys.pl pane the accessory-bar test sends arrows and `_` into
#   uim2split a 120x40 tab the split script (scripts/m2-fixtures.sh split-script) splits into three
#            panes (left, right top, right bottom); the iPad split-focus test opens its left pane
#   uicommands an 80x24 bash pane, alone in its workspace, the keyboard-shortcut test opens
#   uibrowser a 160x30 pane for the browser-login test (§4.9; device only, the simulator shares the
#            Mac's loopback with its throwaway): at its first Return it sets the open_url user var
#            for "Other-Mac" and for the empty name, at its second it prints `wezterm cli
#            list-clients` and runs $WEZTERM_BROWSER_SCRIPT (read here, passed in) with an
#            httpbin.org redirect-to URL whose redirect_uri is
#            http://127.0.0.1:17846/iwez-login-callback; on the simulator a plain bash pane
#   uihttp   (device only) python3 -m http.server on the host's 127.0.0.1:17846, the login's callback
#   Without WEZTERM_BROWSER_SCRIPT the device session runs neither uihttp nor the browser program
#   (uibrowser is a plain bash pane) and skips BrowserLoginTests (`INFO browser-login SKIP …`).
# The script REFUSES to run unless the seeded socket is the throwaway's $D/sock under /tmp/iwez-;
# the tests check that again and fail before any launch otherwise. Every app launch passes
# -iwez.seedOnly YES, -iwez.skipAppLock YES and -iwez.pduTrace YES. The seed and pane ids reach the
# tests as base64 JSON in TEST_RUNNER_IWEZ_UI_CONFIG.
#
# Checks after the run (PASS/FAIL lines): every test case's result (one that started and never
# reported fails); each typing test reports the keys it sent as `keyboard-test typed test=<name>
# pane=<id> keys=<n>`, and each action test the action PDUs its launch sent as `ui-test actions
# test=<name> pane=<id> pdus=<Name>[,<Name>…]` (xcodebuild log or its attachment); the uikeys
# pane's text (get-text) shows `echo ui` and the line `ui`; the uihwkeys pane's text shows the
# bytes of u, i, Tab, Up and Return in order; the uim2keys pane's text shows only arrows and `_`,
# as many keys as the accessory-bar test reported; every PDU trace of the session passes
# scripts/pdu-trace-check.sh (§4.3): browse-only, except traces with non-read PDUs, each of which
# must be the launch (the app log's open_pane) of exactly one reporting test and match (--expect)
# that test's keys-expected-<name>.txt (SetClientId then <n> SendKeyDown) or
# actions-expected-<name>.txt (SetClientId then the reported PDUs, class=action); every reporting
# test needs exactly one such trace. After the browser-login test (device): the uihttp pane
# logged GET /iwez-login-callback, the uibrowser pane printed "Opening in the browser of iWez (",
# and this session's app log has `browser-login ended … reason=served`. The throwaway goes down,
# the simulator is shut down and deleted, and on the iPad the UI-test runner app is uninstalled
# (iWez stays installed).
# Output: results/m2/ui-tests-<mode>-<stamp>/ keeps the small evidence: summary.txt (checks, test
# results, assertion messages, `INFO window-layout` (on iPad, the app window each terminal launch
# saw beside the screen), the artifacts path, a PASS/FAIL table of the test cases, the gesture
# table, then every `gesture …` sample line), gestures.txt, gesture-notes.txt (the tests' repairs
# between samples), gesture-table.txt (paged/samples by surface, columns, drag speed and travel),
# ui-config.json, keys-expected-*.txt, actions-expected-*.txt, the typing panes' get-text, and
# traces/ (this session's PDU traces and their check outputs).
# Bulky raw output goes to $ARTIFACTS_ROOT/ui-tests-<mode>-<stamp>/, outside the repository:
# build.log, run.log, xcodebuild-test.log, result.xcresult, attachments/, test-results.json,
# Documents/ (this session's app logs and traces), fixture-list.json, simulator or device logs and
# throwaway logs.
# Exit 0 iff every check passed; 1 when a check failed; 2 when a precondition refused the run.
# The whole body is one function, so bash reads the entire file before running any of it.
main() {
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
# shellcheck source=/dev/null
. "$ROOT/scripts/local-env.sh"
RUN_DIR=${IWEZ_RUN_DIR:-$HOME/.local/state/iwez-run}
SELF=$ROOT/scripts/$(basename "$0")
BUILD_LOCK=/tmp/iwez-build.lock
BUNDLE=dev.nickv.iwez
RUNNER_BUNDLE=dev.nickv.iwez.uitests.xctrunner
IPAD_UDID=${IWEZ_IPAD_UDID:-}
PROJECT=$ROOT/ios/iWez.xcodeproj
DERIVED=$ROOT/ios/build/DerivedData
RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-27-0
SIM_DEVICE_TYPE=${SIM_DEVICE_TYPE:-iPhone 17 Pro}
IWEZ_REMOTE_HOST=${IWEZ_REMOTE_HOST:-}
IWEZ_REMOTE_USER=${IWEZ_REMOTE_USER:-}
IWEZ_REMOTE_SSH=${IWEZ_REMOTE_SSH:-${IWEZ_REMOTE_USER:+$IWEZ_REMOTE_USER@}$IWEZ_REMOTE_HOST}
NAME=uitests
D=/tmp/iwez-$NAME
SEED_ID=7A3C9E1B-4D6F-4B8A-9E2C-6F1A3B5D7C92
ALIAS=uitests
NO_PANE=999999
PRIVATE_ROOT=${IWEZ_PRIVATE_RESULTS:-$RUN_DIR/m1-ui-tests}

usage() { sed -n '10,/^#$/p' "$SELF" | sed -e '/^#$/d' -e 's/^# \{0,1\}//' >&2; exit 2; }
refuse() { echo "ui-tests: REFUSED: $*" >&2; exit 2; }
# Bulky raw output of every run goes under the session scripts' shared artifacts root, outside
# the repository (scripts/run-artifacts.sh root: $IWEZ_ARTIFACTS, default $IWEZ_RUN_DIR/m2-artifacts here).
export IWEZ_ARTIFACTS=${IWEZ_ARTIFACTS:-$RUN_DIR/m2-artifacts}
ARTIFACTS_ROOT=$("$ROOT/scripts/run-artifacts.sh" root) || refuse "no artifacts root outside the repository (scripts/run-artifacts.sh root)"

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
# descendants PID: every process below PID (not PID itself)
descendants() {
  /bin/ps -axo pid=,ppid= | awk -v root="$1" '{ pid[NR] = $1; parent[NR] = $2 }
    END {
      tree[root] = 1
      do {
        added = 0
        for (i = 1; i <= NR; i++) if (!(pid[i] in tree) && (parent[i] in tree)) { tree[pid[i]] = 1; added = 1; print pid[i] }
      } while (added)
    }'
}
if [ "${IWEZ_BUILD_LOCKED:-}" = 1 ] || holds_lock "$BUILD_LOCK"; then
  refuse "do not run under $BUILD_LOCK; the script takes it for each xcodebuild"
fi

MODE=${1:-}
case $MODE in sim | device) shift ;; *) usage ;; esac
BUILD=yes
SESSION_STAMP=""
ONLY=()
while [ $# -gt 0 ]; do
  case $1 in
    --no-build) BUILD=no; shift ;;
    --only) [ $# -ge 2 ] && [[ $2 =~ ^[A-Za-z0-9_]+(/[A-Za-z0-9_]+)?$ ]] || usage; ONLY+=("$2"); shift 2 ;;
    --session) [ $# -ge 2 ] && [[ $2 =~ ^[0-9]{8}-[0-9]{6}$ ]] || usage; SESSION_STAMP=$2; shift 2 ;;
    *) usage ;;
  esac
done
if [ "$MODE" = sim ]; then
  SESSION_LOCK=/tmp/ios-simulator.lock
  DESTINATION_GENERIC='generic/platform=iOS Simulator'
  APP=$DERIVED/Build/Products/Debug-iphonesimulator/iWez.app
  PROVISIONING=()
else
  [ -n "$IPAD_UDID" ] || refuse "device mode needs IWEZ_IPAD_UDID, the iPad's UDID (see 'xcrun devicectl list devices')"
  [ -n "$IWEZ_REMOTE_HOST" ] && [ -n "$IWEZ_REMOTE_USER" ] ||
    refuse "device mode needs IWEZ_REMOTE_HOST (the remote Linux host's <host>.<tailnet>.ts.net name) and IWEZ_REMOTE_USER (the login there)"
  SESSION_LOCK=/tmp/ios-device-ipad.lock
  DESTINATION_GENERIC='generic/platform=iOS'
  APP=$DERIVED/Build/Products/Debug-iphoneos/iWez.app
  PROVISIONING=(-allowProvisioningUpdates -allowProvisioningDeviceRegistration)
fi
ONLY_ARGS=()
for o in ${ONLY[@]+"${ONLY[@]}"}; do ONLY_ARGS+=(--only "$o"); done
# sim_family NAME: the product family (iPhone, iPad) of this Xcode's simulator device type named
# NAME exactly; empty when there is none
sim_family() {
  xcrun simctl list devicetypes -j 2>/dev/null | /usr/bin/perl -MJSON::PP -e '
    my $name = shift; local $/; my $types = eval { decode_json(<STDIN>)->{devicetypes} } || [];
    for (@$types) { if (($_->{name} // "") eq $name) { print $_->{productFamily} // ""; last } }' "$1"
}
SIM_FAMILY=""
if [ "$MODE" = sim ]; then
  SIM_FAMILY=$(sim_family "$SIM_DEVICE_TYPE")
  [ -n "$SIM_FAMILY" ] || refuse "SIM_DEVICE_TYPE='$SIM_DEVICE_TYPE' names no simulator device type of this Xcode; iPhone and iPad types: $(xcrun simctl list devicetypes | sed -n 's/^\(iP[a-z]* .*\) (com\.apple\..*/\1/p' | paste -sd ';' -)"
fi

# ---------------------------------------------------------------- build (build lock only)
if [ -z "$SESSION_STAMP" ]; then
  STAMP=$(date +%Y%m%d-%H%M%S)
  RUN=$ROOT/results/m2/ui-tests-$MODE-$STAMP
  ART=$ARTIFACTS_ROOT/ui-tests-$MODE-$STAMP
  mkdir -p "$RUN" "$ART"
  if [ "$BUILD" = yes ]; then
    echo "ui-tests: make project, then xcodebuild build-for-testing (waits for $BUILD_LOCK); log $ART/build.log"
    make -C "$ROOT" project >"$ART/build.log" 2>&1 || refuse "make project failed; see $ART/build.log"
    if ! lockf -k -t 7200 "$BUILD_LOCK" env IWEZ_BUILD_LOCKED=1 xcodebuild build-for-testing \
      -project "$PROJECT" -scheme iWez -configuration Debug -derivedDataPath "$DERIVED" \
      -destination "$DESTINATION_GENERIC" -jobs 2 ${PROVISIONING[@]+"${PROVISIONING[@]}"} >>"$ART/build.log" 2>&1; then
      grep -E 'error:|BUILD FAILED|TEST BUILD FAILED' "$ART/build.log" | tail -n 20
      refuse "build-for-testing failed; see $ART/build.log"
    fi
    echo "ui-tests: build done"
  fi
  if holds_lock "$SESSION_LOCK"; then
    # already under the session lock (§9.1): the session runs in this process
    SESSION_STAMP=$STAMP
  else
    echo "ui-tests: waiting for $SESSION_LOCK"
    exec lockf -k -t 3600 "$SESSION_LOCK" "$SELF" "$MODE" --no-build --session "$STAMP" ${ONLY_ARGS[@]+"${ONLY_ARGS[@]}"}
  fi
fi

# ---------------------------------------------------------------- session (session lock held)
holds_lock "$SESSION_LOCK" || refuse "--session runs only under lockf … $SESSION_LOCK (run: scripts/ui-tests.sh $MODE)"
STAMP=$SESSION_STAMP
RUN=$ROOT/results/m2/ui-tests-$MODE-$STAMP
ART=$ARTIFACTS_ROOT/ui-tests-$MODE-$STAMP
SUMMARY=$RUN/summary.txt
mkdir -p "$RUN" "$ART"
exec > >(tee -a "$ART/run.log") 2>&1
echo "== ui-tests $MODE $STAMP -> $RUN"
[ -d "$APP" ] || refuse "missing $APP (run without --no-build)"
[ -d "$PROJECT" ] || refuse "missing $PROJECT (make project)"

FAILS=0
# verdict PASS|FAIL NAME DETAIL
verdict() {
  printf '%s %s %s\n' "$1" "$2" "$3" | tee -a "$SUMMARY"
  [ "$1" = PASS ] || FAILS=$((FAILS + 1))
}
info() { printf 'INFO %s %s\n' "$1" "$2" | tee -a "$SUMMARY"; }
info artifacts "raw output (xcodebuild logs, build.log, result.xcresult, attachments, app Documents) in $ART"

# bounded SECS CMD…: runs CMD; after SECS, TERM (then KILL) its descendants first and CMD itself
# only once they are gone, noted in timeouts.log. Apple's lockf unlocks on SIGTERM without
# signalling its child, and a function run in the background leaves its commands running when
# only its subshell dies; so a lockf CMD releases its lock only after its child has exited. Once
# the watchdog has fired, bounded waits for its KILL pass even when CMD ends at the TERM (a shell
# under lockf dies, lockf exits): a descendant that ignores TERM is still killed.
bounded() {
  local secs=$1 pid watchdog status fired
  shift
  "$@" &
  pid=$!
  fired=$ART/.bounded-$pid
  (
    sleep "$secs"
    kill -0 "$pid" 2>/dev/null || exit 0
    : >"$fired"
    echo "$(date +%T) timed out after ${secs}s: $*" >>"$ART/timeouts.log"
    tree=$(descendants "$pid")
    for p in $tree; do kill -TERM "$p" 2>/dev/null; done
    sleep 5
    for p in $tree $(descendants "$pid"); do kill -KILL "$p" 2>/dev/null; done
    if kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null
      sleep 5
      kill -KILL "$pid" 2>/dev/null
    fi
    rm -f "$fired"
  ) >/dev/null 2>&1 &
  watchdog=$!
  wait "$pid"
  status=$?
  # The watchdog is frozen first, so it cannot fire between the check and its end. When it has
  # not fired, CMD ended by itself and the watchdog and its sleep go; when it has, it finishes.
  kill -STOP "$watchdog" 2>/dev/null
  if [ -e "$fired" ]; then
    kill -CONT "$watchdog" 2>/dev/null
  else
    pkill -P "$watchdog" 2>/dev/null
    kill -KILL "$watchdog" 2>/dev/null
  fi
  wait "$watchdog" 2>/dev/null
  rm -f "$fired"
  return $status
}
# kv LINE KEY: the value of the first KEY=value token
kv() { printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1; }
# gesture_table < gestures.txt: the samples as paged/samples tables, one per surface, columns,
# orientation and device: the speed-by-travel grid, then every other kind of sample.
gesture_table() {
  /usr/bin/perl -e '
    my (%grid, %travels, %other);
    while (<STDIN>) {
      next unless /^gesture surface=/;
      my %f = map { /^([a-z_]+)=(.*)$/ ? ($1, $2) : () } split " ";
      my $group = "surface=$f{surface} cols=$f{cols} orientation=$f{orientation} device=$f{device}";
      my $paged = $f{paged} eq "yes" ? 1 : 0;
      my $cell;
      if ($f{angle} == 0 && $f{hold} < 0.1 && $f{direction} eq "next") {
        my $travel = sprintf "%.2f", $f{travel};
        $travels{$group}{$travel} = 1;
        $cell = $grid{$group}{$f{velocity}}{$travel} //= [0, 0];
      } else {
        my $kind = sprintf "angle=%-2s hold=%.2f direction=%-8s start_x=%-3s start_x_element=%-3s on_surface=%-3s velocity=%-4s travel=%.2f",
          $f{angle}, $f{hold}, $f{direction}, $f{start_x}, $f{start_x_element} // "-", $f{on_surface}, $f{velocity}, $f{travel};
        $cell = $other{$group}{$kind} //= [0, 0, [$f{angle}, $f{hold}, $f{direction}, $f{start_x}, $f{velocity}, $f{travel}]];
      }
      $cell->[0] += $paged;
      $cell->[1]++;
    }
    print "# Paged samples / samples (DESIGN §7.3, §12.2 gesture thresholds), from gestures.txt.\n";
    print "# Grid: horizontal drags (angle 0, toward the next pane, from 16 pt inside the surface, 0.05 s rest).\n";
    print "#   Rows: velocity = XCUITest withVelocity, the speed of the synthesized drag in pt/s. It is not the\n";
    print "#   release velocity the recognizer judges (UIPanGestureRecognizer.velocity at .ended), which is not recorded.\n";
    print "#   Columns: travel = horizontal travel / ref_width (the window width for the bar, the content width for the content).\n";
    print "# Other: diagonals, verticals, left-edge starts (start_x in window points; the dead zone is x < 20) and rests.\n";
    for my $group (sort keys %{{ %grid, %other }}) {
      print "\n== $group\n";
      if (my $rows = $grid{$group}) {
        my @travels = sort { $a <=> $b } keys %{ $travels{$group} };
        printf "%-9s", "velocity";
        printf " %6s", $_ for @travels;
        print "\n";
        for my $velocity (sort { $a <=> $b } keys %$rows) {
          printf "%-9s", $velocity;
          for my $travel (@travels) {
            my $c = $rows->{$velocity}{$travel};
            printf " %6s", $c ? "$c->[0]/$c->[1]" : "-";
          }
          print "\n";
        }
      }
      if (my $kinds = $other{$group}) {
        print "other:\n";
        my $order = sub {
          my ($x, $y) = ($kinds->{$a}[2], $kinds->{$b}[2]);
          $x->[0] <=> $y->[0] || $x->[1] <=> $y->[1] || $x->[2] cmp $y->[2] || $x->[3] <=> $y->[3]
            || $x->[4] <=> $y->[4] || $x->[5] <=> $y->[5];
        };
        printf "  %s  %d/%d\n", $_, @{ $kinds->{$_} }[0, 1] for sort $order keys %$kinds;
      }
    }'
}

# ---------------------------------------------------------------- throwaway, per mode
# wz_local CONFIG ARGS…: `wezterm cli --no-auto-start` on this Mac's throwaway with CONFIG
wz_local() {
  local cfg=$1
  shift
  env -u WEZTERM_UNIX_SOCKET -u WEZTERM_CONFIG_FILE WEZTERM_UNIX_SOCKET="$D/sock" HOME="$D/home" \
    XDG_RUNTIME_DIR="$D/runtime" /opt/homebrew/bin/wezterm --config-file "$cfg" cli --no-auto-start "$@" </dev/null
}
remote_ta() {
  local cmd=$1
  shift
  REMOTE=$IWEZ_REMOTE_SSH "$ROOT/scripts/remote-throwaway.sh" "$cmd" --name "$NAME" "$@"
}
THROWAWAY_UP=0
# ta_up: starts the throwaway; sets TA_HOST TA_PORT TA_USER TA_SOCK TA_HOST_KEY
ta_up() {
  THROWAWAY_UP=1
  TA_SOCK=$D/sock
  if [ "$MODE" = sim ]; then
    TA_HOST=127.0.0.1 TA_PORT=2256 TA_USER=$(id -un)
    bounded 180 "$ROOT/scripts/throwaway.sh" up --name "$NAME" --sshd "$TA_PORT" >"$ART/throwaway.log" 2>&1 || return 1
  else
    TA_HOST=$IWEZ_REMOTE_HOST TA_PORT=2253 TA_USER=$IWEZ_REMOTE_USER
    bounded 300 remote_ta up --port "$TA_PORT" >"$ART/throwaway.log" 2>&1 || return 1
  fi
  TA_HOST_KEY=$(sed -n 's/^host-key //p' "$ART/throwaway.log" | tail -n 1)
  [[ $TA_HOST_KEY == SHA256:* ]]
}
ta_add_key() {
  if [ "$MODE" = sim ]; then
    bounded 30 "$ROOT/scripts/throwaway.sh" add-key --name "$NAME" "$1" >>"$ART/throwaway.log" 2>&1 &&
      grep -qF "$(awk '{ print $2 }' <<<"$1")" "$D/authorized_keys"
  else
    bounded 60 remote_ta add-key "$1" >>"$ART/throwaway.log" 2>&1 &&
      grep -Eq 'remote-throwaway: (already )?authorized: ' "$ART/throwaway.log"
  fi
}
# ta_spawn COLS ROWS (--workspace WS | --window-id ID) [-- PROG ARGS…]: prints
# `spawned pane=<id> window=<id> tab=<id>`
ta_spawn() {
  local cols=$1 rows=$2
  shift 2
  if [ "$MODE" = device ]; then
    bounded 90 remote_ta spawn --cols "$cols" --rows "$rows" "$@"
    return
  fi
  local cfg=$D/wezterm-${cols}x${rows}.lua where=() prog=() pane
  sed -e "s/^  initial_cols = [0-9]*,\$/  initial_cols = $cols,/" -e "s/^  initial_rows = [0-9]*,\$/  initial_rows = $rows,/" \
    "$D/wezterm.lua" >"$cfg"
  grep -qx "  initial_cols = $cols," "$cfg" && grep -qx "  initial_rows = $rows," "$cfg" || {
    echo "$cfg does not set initial_cols $cols and initial_rows $rows" >&2
    return 1
  }
  case $1 in
    --workspace) where=(--new-window --workspace "$2") ;;
    --window-id) where=(--window-id "$2") ;;
    *) return 1 ;;
  esac
  shift 2
  if [ "${1:-}" = -- ]; then shift; prog=(-- "$@"); fi
  pane=$(bounded 30 wz_local "$cfg" spawn "${where[@]}" ${prog[@]+"${prog[@]}"}) || return 1
  [[ $pane =~ ^[0-9]+$ ]] || return 1
  bounded 30 wz_local "$D/wezterm.lua" list --format json | PANE=$pane /usr/bin/perl -MJSON::PP -e '
    my $l = decode_json(join "", <STDIN>);
    for (@$l) { if ($_->{pane_id} == $ENV{PANE}) { print "spawned pane=$_->{pane_id} window=$_->{window_id} tab=$_->{tab_id}\n"; exit 0 } }
    die "pane $ENV{PANE} is not in wezterm cli list\n"'
}
# ta_list: `wezterm cli list --format json` of the throwaway
ta_list() {
  if [ "$MODE" = sim ]; then bounded 30 wz_local "$D/wezterm.lua" list --format json; else bounded 60 remote_ta query list; fi
}
# ta_text PANE: the pane's text
ta_text() {
  if [ "$MODE" = sim ]; then
    bounded 30 "$ROOT/scripts/throwaway.sh" get-text --name "$NAME" --pane "$1"
  else
    bounded 60 remote_ta get-text --pane "$1"
  fi
}
ta_down() {
  if [ "$MODE" = sim ]; then
    for f in mux.log sshd.log; do [ -f "$D/$f" ] && cp "$D/$f" "$ART/throwaway-$f"; done
    "$ROOT/scripts/throwaway.sh" down --name "$NAME" >>"$ART/throwaway.log" 2>&1
  else
    bounded 120 remote_ta down >>"$ART/throwaway.log" 2>&1
  fi
}
ta_absent() {
  local out
  if [ "$MODE" = sim ]; then
    ! { [ -e "$D" ] || [ -L "$D" ]; }
  else
    out=$(bounded 60 remote_ta status 2>&1) && return 1
    case $out in *"$D does not exist"*) return 0 ;; esac
    refuse "cannot tell whether $D exists on $IWEZ_REMOTE_SSH: $out"
  fi
}

# ---------------------------------------------------------------- app, per mode
U=""
INSTALLED=0
DOCS=""
PULL=$PRIVATE_ROOT/.pull-$STAMP
LOGS_BEFORE=" "
TRACES_BEFORE=" "
# pull_docs: DOCS = a copy (sim: the container itself) of the app's Documents/. The simulator's
# data container is looked up on every call: `xcodebuild test-without-building` installs the app
# again, and a reinstall can move the container to a new path.
pull_docs() {
  if [ "$MODE" = sim ]; then
    local container
    DOCS=""
    container=$(bounded 60 xcrun simctl get_app_container "$U" "$BUNDLE" data 2>/dev/null) || return 1
    [ -n "$container" ] && [ -d "$container/Documents" ] || return 1
    DOCS=$container/Documents
    return 0
  fi
  rm -rf "$PULL"
  mkdir -p "$PULL"
  bounded 90 xcrun devicectl device copy from --device "$IPAD_UDID" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --source Documents --destination "$PULL" >"$ART/.pull.log" 2>&1 || return 1
  if [ -d "$PULL/Documents" ]; then DOCS=$PULL/Documents; else DOCS=$PULL; fi
}
# first_launch ARGS…: the app with ARGS, its launch problems into first-launch.log
first_launch() {
  if [ "$MODE" = sim ]; then
    bounded 240 xcrun simctl launch --terminate-running-process --stderr="$ART/first-launch.stderr.log" \
      --stdout=/dev/null "$U" "$BUNDLE" "$@" >/dev/null
  else
    bounded 120 xcrun devicectl device process launch --device "$IPAD_UDID" --terminate-existing -- "$BUNDLE" "$@" \
      >"$ART/first-launch.devicectl.txt" 2>&1
  fi
}
stop_app() {
  if [ "$MODE" = sim ]; then
    bounded 60 xcrun simctl terminate "$U" "$BUNDLE" >/dev/null 2>&1
  else
    bounded 60 xcrun devicectl device process launch --device "$IPAD_UDID" com.apple.Preferences >/dev/null 2>&1
  fi
  return 0
}

cleanup() {
  local status=$?
  set +e
  echo "== cleanup $(date +%T)"
  if [ "$INSTALLED" = 1 ] && pull_docs && [ -n "$DOCS" ]; then
    mkdir -p "$ART/Documents/logs" "$ART/Documents/traces"
    local f base
    for f in "$DOCS"/logs/app-*.log "$DOCS"/traces/pdu-*.log; do
      [ -f "$f" ] || continue
      base=$(basename "$f")
      case " $LOGS_BEFORE $TRACES_BEFORE " in *" $base "*) continue ;; esac
      cp "$f" "$ART/Documents/$(basename "$(dirname "$f")")/"
    done
  fi
  rm -rf "$PULL"
  if [ "$MODE" = sim ] && [ -n "$U" ]; then
    bounded 180 xcrun simctl shutdown "$U" >/dev/null 2>&1
    bounded 180 xcrun simctl delete "$U" >/dev/null 2>&1
    if xcrun simctl list devices 2>/dev/null | grep -q "$U"; then
      echo "WARNING: simulator $U still exists; delete it with: xcrun simctl delete $U"
    else
      echo "simulator $U shut down and deleted"
    fi
  fi
  if [ "$MODE" = device ] && [ "$INSTALLED" = 1 ]; then
    bounded 120 xcrun devicectl device uninstall app --device "$IPAD_UDID" "$RUNNER_BUNDLE" >"$ART/runner-uninstall.log" 2>&1 ||
      echo "note: uninstalling $RUNNER_BUNDLE failed or it was not installed; see $ART/runner-uninstall.log"
  fi
  if [ "$THROWAWAY_UP" = 1 ]; then
    ta_down || echo "WARNING: taking the $MODE throwaway $D down failed; see $ART/throwaway.log"
  fi
  # No file recording a session with a non-throwaway socket stays in the repository.
  local bad dest
  for bad in $("$ROOT/scripts/real-mux-guard.sh" "$RUN" 2>/dev/null); do
    dest=$PRIVATE_ROOT/quarantine-$STAMP/${bad#"$ROOT"/}
    mkdir -p "$(dirname "$dest")" && mv "$bad" "$dest" &&
      echo "note: moved $bad out of the repository to $dest (it records a real-mux session)" | tee -a "$SUMMARY"
  done
  if [ -s "$RUN/gesture-table.txt" ]; then
    echo "== gesture table (gesture-table.txt)" >>"$SUMMARY"
    cat "$RUN/gesture-table.txt" >>"$SUMMARY"
  fi
  if [ -s "$RUN/gestures.txt" ]; then
    echo "== gesture samples ($(wc -l <"$RUN/gestures.txt" | tr -d ' '))" >>"$SUMMARY"
    cat "$RUN/gestures.txt" >>"$SUMMARY"
  fi
  # The test cases' PASS/FAIL table last, next to the result.
  if [ -s "$ART/test-table.txt" ]; then
    {
      echo "== test cases: $(grep -c '^PASS' "$ART/test-table.txt") PASS, $(grep -c '^FAIL' "$ART/test-table.txt") FAIL, $(grep -c '^SKIP' "$ART/test-table.txt") SKIP"
      cat "$ART/test-table.txt"
    } | tee -a "$SUMMARY"
  fi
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

mkdir -p "$PRIVATE_ROOT" || refuse "cannot create $PRIVATE_ROOT"
PRIVATE_ROOT=$(cd -P "$PRIVATE_ROOT" && pwd)
case $PRIVATE_ROOT/ in "$ROOT"/*) refuse "IWEZ_PRIVATE_RESULTS=$PRIVATE_ROOT is inside the repository $ROOT" ;; esac
ta_absent || refuse "$D already exists on $MODE's throwaway host (a stale throwaway: $([ "$MODE" = sim ] && echo scripts/throwaway.sh || echo scripts/remote-throwaway.sh) down --name $NAME)"

# ---------------------------------------------------------------- install
# full_screen_apps: puts the iPad simulator U this script created (and no other) into iPadOS's
# Full Screen Apps mode. The iOS 27 iPad simulator starts in Windowed Apps, where the app gets a
# small floating window without the full-screen layout the tests drive (splits, tab strip, bar
# swipes). SpringBoard derives the mode from two com.apple.springboard defaults (SpringBoardDisplay's
# logWindowingMode): SBChamoisWindowingEnabled means Stage Manager; else SBMedusaMultitaskingEnabled
# means Windowed Apps; else Full Screen Apps. Both are written false with `simctl spawn U defaults`,
# U reboots so SpringBoard starts with them, and both are read back into the verdict.
full_screen_apps() {
  local key value readback="" ok=yes
  for key in SBChamoisWindowingEnabled SBMedusaMultitaskingEnabled; do
    bounded 60 xcrun simctl spawn "$U" defaults write com.apple.springboard "$key" -bool false >>"$ART/boot.log" 2>&1
  done
  bounded 180 xcrun simctl shutdown "$U" >>"$ART/boot.log" 2>&1
  bounded 300 xcrun simctl boot "$U" >>"$ART/boot.log" 2>&1
  if ! bounded 600 xcrun simctl bootstatus "$U" -b >>"$ART/boot.log" 2>&1; then
    verdict FAIL simulator/full-screen-apps "the reboot after the windowing defaults failed; see boot.log"
    exit 1
  fi
  for key in SBChamoisWindowingEnabled SBMedusaMultitaskingEnabled; do
    value=$(bounded 60 xcrun simctl spawn "$U" defaults read com.apple.springboard "$key" 2>/dev/null)
    readback="$readback $key=${value:-unset}"
    [ "$value" = 0 ] || ok=no
  done
  if [ "$ok" = yes ]; then
    verdict PASS simulator/full-screen-apps "Full Screen Apps in simulator $U only, rebooted; read back:$readback"
  else
    verdict FAIL simulator/full-screen-apps "want both 0 after the reboot; read back:$readback"
  fi
}
if [ "$MODE" = sim ]; then
  echo "== simulator $(date +%T)"
  U=$(bounded 120 xcrun simctl create "iwez-uitests-$STAMP" "$SIM_DEVICE_TYPE" "$RUNTIME")
  if ! [[ $U =~ ^[0-9A-F-]{36}$ ]]; then
    U=""
    verdict FAIL simulator "simctl create \"$SIM_DEVICE_TYPE\" $RUNTIME failed"
    exit 1
  fi
  bounded 300 xcrun simctl boot "$U" >"$ART/boot.log" 2>&1
  bounded 600 xcrun simctl bootstatus "$U" -b >>"$ART/boot.log" 2>&1 || { verdict FAIL simulator "boot; see boot.log"; exit 1; }
  [ "$SIM_FAMILY" != iPad ] || full_screen_apps
  bounded 300 xcrun simctl install "$U" "$APP" >"$ART/install.log" 2>&1 || { verdict FAIL simulator "install; see install.log"; exit 1; }
  INSTALLED=1
  DESTINATION="id=$U"
  verdict PASS simulator "created $U ($SIM_DEVICE_TYPE, $SIM_FAMILY), booted, installed"
else
  bounded 60 xcrun devicectl list devices >"$ART/devices.txt" 2>&1
  grep "$IPAD_UDID" "$ART/devices.txt" | grep -Eq '[[:space:]]connected([[:space:]]|$)' ||
    refuse "the iPad $IPAD_UDID is not connected (see $ART/devices.txt)"
  bounded 600 xcrun devicectl device install app --device "$IPAD_UDID" "$APP" >"$ART/install.log" 2>&1 ||
    refuse "installing $APP failed; see $ART/install.log"
  INSTALLED=1
  DESTINATION="id=$IPAD_UDID"
  verdict PASS install "$APP on $IPAD_UDID"
fi
if pull_docs && [ -n "$DOCS" ]; then
  TRACES_BEFORE=" $(cd "$DOCS/traces" 2>/dev/null && ls -1 pdu-*.log 2>/dev/null | tr '\n' ' ')"
  LOGS_BEFORE=" $(cd "$DOCS/logs" 2>/dev/null && ls -1 app-*.log 2>/dev/null | tr '\n' ' ')"
fi

# ---------------------------------------------------------------- device key
PLACEHOLDER_SEED=$(printf '{"id":"%s","alias":"%s","sshHost":"","user":"","socketPath":""}' "$SEED_ID" "$ALIAS")
first_launch -iwez.seedHost "$PLACEHOLDER_SEED" -iwez.seedOnly YES -iwez.openPane "$NO_PANE" -iwez.skipAppLock YES ||
  echo "the first launch returned an error; the key check decides"
KEY_LINE=""
for ((i = 0; i < 40; i++)); do
  if pull_docs && [ -s "$DOCS/iwez-pubkey.txt" ]; then KEY_LINE=$(head -n 1 "$DOCS/iwez-pubkey.txt"); break; fi
  sleep 3
done
stop_app
if [[ $KEY_LINE == "ecdsa-sha2-nistp256 AAAA"* ]]; then
  verdict PASS key "${KEY_LINE:0:60}…"
else
  verdict FAIL key "no Documents/iwez-pubkey.txt authorized_keys line after the first launch"
  exit 1
fi

# ---------------------------------------------------------------- throwaway and fixtures
echo "== throwaway $(date +%T)"
if ! ta_up; then verdict FAIL throwaway "no host key; see throwaway.log"; exit 1; fi
if ! ta_add_key "$KEY_LINE"; then verdict FAIL throwaway "the key could not be authorized; see throwaway.log"; exit 1; fi
verdict PASS throwaway "$MODE: $D sshd $TA_HOST:$TA_PORT host-key $TA_HOST_KEY; key authorized only in $D/authorized_keys"

# three_tabs WS COLS ROWS: a workspace of three tabs; prints the middle tab's pane id
three_tabs() {
  local out window middle
  out=$(ta_spawn "$2" "$3" --workspace "$1") || return 1
  window=$(kv "$out" window)
  [[ $window =~ ^[0-9]+$ ]] || return 1
  out=$(ta_spawn "$2" "$3" --window-id "$window") || return 1
  middle=$(kv "$out" pane)
  ta_spawn "$2" "$3" --window-id "$window" >/dev/null || return 1
  echo "$middle"
}
VOICEOVER_PROGRAM='for i in 1 2 3 4 5; do printf "vo-%s\n" "$i"; done; k=0; while :; do k=$((k+1)); printf "\r\033[2Kvo-tick-%s" "$k"; sleep 2; done'
P149=$(three_tabs uig149 149 40)
P299=$(three_tabs uig299 299 40)
PVO=$(kv "$(ta_spawn 40 16 --workspace uivo -- /bin/sh -c "$VOICEOVER_PROGRAM")" pane)
PKEYS=$(kv "$(ta_spawn 80 24 --workspace uikeys)" pane)
# The throwaway runs its fixture programs from its own copies in $D/fixtures (both modes).
PHWKEYS=$(kv "$(ta_spawn 80 24 --workspace uihwkeys -- /usr/bin/perl "$D/fixtures/keys.pl")" pane)
PCOMMANDS=$(kv "$(ta_spawn 80 24 --workspace uicommands)" pane)
M2_TEXT_LINES=()
while IFS= read -r line; do M2_TEXT_LINES+=("$line"); done < <("$ROOT/scripts/m2-fixtures.sh" ui-text)
PM2TEXT=$(kv "$(ta_spawn 80 40 --workspace uim2text -- /bin/sh -c 'printf "%s\n" "$@"; exec sleep 86400' sh "${M2_TEXT_LINES[@]}")" pane)
PM2KEYS=$(kv "$(ta_spawn 80 40 --workspace uim2keys -- /usr/bin/perl "$D/fixtures/keys.pl")" pane)
# The split script splits its own pane twice through the throwaway's wezterm CLI.
if [ "$MODE" = sim ]; then FIXTURE_WEZTERM=/opt/homebrew/bin/wezterm; else FIXTURE_WEZTERM=/usr/bin/wezterm; fi
PM2SPLIT=$(kv "$(ta_spawn 120 40 --workspace uim2split -- /bin/sh -c "$("$ROOT/scripts/m2-fixtures.sh" split-script)" \
  sh "$FIXTURE_WEZTERM" "$D/sock" "$D/wezterm.lua")" pane)
# Browser logins (§4.9), device only, with WEZTERM_BROWSER_SCRIPT set. The uibrowser pane stands
# for a program on the host: its first Return sets open_url for another client and for the empty
# name; its second runs the user's own wezterm-browser (read from $WEZTERM_BROWSER_SCRIPT, never
# changed) with a login URL that redirects the sheet to the loopback callback that the uihttp
# pane serves on the host.
BROWSER_LOGIN=no
SKIP_TESTING=()
if [ "$MODE" = device ]; then
  if [ -n "${WEZTERM_BROWSER_SCRIPT:-}" ]; then
    BROWSER_LOGIN=yes
  else
    info browser-login "SKIP: WEZTERM_BROWSER_SCRIPT is unset (the path of a wezterm-browser script); BrowserLoginTests not run"
    SKIP_TESTING=(-skip-testing:iWezUITests/BrowserLoginTests)
  fi
fi
BROWSER_CALLBACK=/iwez-login-callback
BROWSER_URL="https://httpbin.org/redirect-to?url=http%3A%2F%2F127.0.0.1%3A17846%2Fiwez-login-callback%3Fcode%3Dui-test&redirect_uri=http%3A%2F%2F127.0.0.1%3A17846%2Fiwez-login-callback"
BROWSER_LOGIN_PROGRAM='export WEZTERM_UNIX_SOCKET=$1
printf "browser-login ready\n"
read -r _
for value in "Other-Mac\thttps://example.com/other-client" "\thttps://example.com/no-client"; do
  printf "\033]1337;SetUserVar=open_url=%s\007" "$(printf "$value" | base64 -w0)"
done
printf "browser-login other-clients-asked\n"
read -r _
printf "browser-login clients %s\n" "$(wezterm cli --no-auto-start list-clients --format json | tr -d "\n ")"
bash -c "$2" wezterm-browser "$3"
exec sleep 86400'
PHTTP=""
if [ "$BROWSER_LOGIN" = yes ]; then
  BROWSER_SCRIPT=$(cat "$WEZTERM_BROWSER_SCRIPT") || { verdict FAIL fixtures "cannot read WEZTERM_BROWSER_SCRIPT=$WEZTERM_BROWSER_SCRIPT"; exit 1; }
  PHTTP=$(kv "$(ta_spawn 80 24 --workspace uihttp -- /usr/bin/python3 -m http.server 17846 --bind 127.0.0.1 --directory "$D/home")" pane)
  PBROWSER=$(kv "$(ta_spawn 160 30 --workspace uibrowser -- /bin/bash -c "$BROWSER_LOGIN_PROGRAM" browser-login "$D/sock" \
    "$BROWSER_SCRIPT" "$BROWSER_URL")" pane)
else
  PBROWSER=$(kv "$(ta_spawn 80 24 --workspace uibrowser)" pane)
fi
# tab_panes PANE: how many panes the tab of PANE has in a fresh list
tab_panes() {
  [[ $1 =~ ^[0-9]+$ ]] || { echo 0; return; }
  ta_list | PANE=$1 /usr/bin/perl -MJSON::PP -e '
    my $l = decode_json(join "", <STDIN>);
    my ($tab) = map { $_->{tab_id} } grep { $_->{pane_id} == $ENV{PANE} } @$l;
    print scalar(defined $tab ? grep { $_->{tab_id} == $tab } @$l : ())' 2>/dev/null
}
for ((i = 0; i < 20; i++)); do [ "$(tab_panes "$PM2SPLIT")" = 3 ] && break; sleep 1; done
[ "$(tab_panes "$PM2SPLIT")" = 3 ] || { verdict FAIL fixtures "the uim2split tab of pane '$PM2SPLIT' never had three panes"; exit 1; }
LIST=$(ta_list)
printf '%s\n' "$LIST" >"$ART/fixture-list.json"
# cols_of PANE: the pane's column count in LIST (nothing when PANE is not a pane id)
cols_of() {
  [[ $1 =~ ^[0-9]+$ ]] || return 0
  printf '%s' "$LIST" | PANE=$1 /usr/bin/perl -MJSON::PP -e '
    my $l = decode_json(join "", <STDIN>);
    for (@$l) { if ($_->{pane_id} == $ENV{PANE}) { print $_->{size}{cols}; exit 0 } }' 2>/dev/null
}
SIZES="uig149=$P149:$(cols_of "$P149") uig299=$P299:$(cols_of "$P299") uivo=$PVO:$(cols_of "$PVO") uikeys=$PKEYS:$(cols_of "$PKEYS") uihwkeys=$PHWKEYS:$(cols_of "$PHWKEYS") uicommands=$PCOMMANDS:$(cols_of "$PCOMMANDS") uim2text=$PM2TEXT:$(cols_of "$PM2TEXT") uim2keys=$PM2KEYS:$(cols_of "$PM2KEYS")"
if [ "$(cols_of "$P149")" = 149 ] && [ "$(cols_of "$P299")" = 299 ] && [ "$(cols_of "$PVO")" = 40 ] &&
  [ "$(cols_of "$PKEYS")" = 80 ] && [ "$(cols_of "$PHWKEYS")" = 80 ] && [ "$(cols_of "$PCOMMANDS")" = 80 ] &&
  [ "$(cols_of "$PM2TEXT")" = 80 ] && [ "$(cols_of "$PM2KEYS")" = 80 ]; then
  verdict PASS fixtures "pane:cols $SIZES"
else
  verdict FAIL fixtures "want uig149 149, uig299 299, uivo 40, uikeys 80, uihwkeys 80, uicommands 80, uim2text 80, uim2keys 80 columns: $SIZES"
  exit 1
fi
VO_READY=no
for ((i = 0; i < 10; i++)); do
  ta_text "$PVO" 2>/dev/null | grep -q 'vo-tick-' && { VO_READY=yes; break; }
  sleep 1
done
[ $VO_READY = yes ] || { verdict FAIL fixtures "the voiceover pane $PVO never printed a tick line"; exit 1; }
# pane_shows PANE TEXT: true once the pane's text contains TEXT (at most 10 s)
pane_shows() {
  local i
  for ((i = 0; i < 10; i++)); do
    [[ $(ta_text "$1" 2>/dev/null) == *"$2"* ]] && return 0
    sleep 1
  done
  return 1
}
pane_shows "$PHWKEYS" 'keys ready' || { verdict FAIL fixtures "the keys.pl pane $PHWKEYS never printed \"keys ready\""; exit 1; }
pane_shows "$PM2KEYS" 'keys ready' || { verdict FAIL fixtures "the keys.pl pane $PM2KEYS never printed \"keys ready\""; exit 1; }
pane_shows "$PM2TEXT" 'm2-wide:' || { verdict FAIL fixtures "the m2 text pane $PM2TEXT never printed its wide line"; exit 1; }
if [ "$BROWSER_LOGIN" = yes ]; then
  pane_shows "$PHTTP" 'Serving HTTP on 127.0.0.1 port 17846' || { verdict FAIL fixtures "the uihttp pane $PHTTP never served 127.0.0.1:17846"; exit 1; }
  pane_shows "$PBROWSER" 'browser-login ready' || { verdict FAIL fixtures "the uibrowser pane $PBROWSER never printed \"browser-login ready\""; exit 1; }
fi

# ---------------------------------------------------------------- the seed, and the throwaway-only guard
case $TA_SOCK in
  /tmp/iwez-*/*) ;;
  *) refuse "the seeded socket $TA_SOCK is not under /tmp/iwez-" ;;
esac
[ "$TA_SOCK" = "$D/sock" ] && [ "$D" = "/tmp/iwez-$NAME" ] || refuse "the seeded socket $TA_SOCK is not the throwaway's $D/sock"
case /$TA_SOCK/ in */../* | */./*) refuse "the seeded socket $TA_SOCK has a . or .. component" ;; esac
SEED=$(printf '{"id":"%s","alias":"%s","sshHost":"%s","port":%d,"user":"%s","pinnedHostKey":"%s","socketPath":"%s"}' \
  "$SEED_ID" "$ALIAS" "$TA_HOST" "$TA_PORT" "$TA_USER" "$TA_HOST_KEY" "$TA_SOCK")
CONFIG=$(SEED="$SEED" P149="$P149" P299="$P299" PVO="$PVO" PKEYS="$PKEYS" PHWKEYS="$PHWKEYS" PCOMMANDS="$PCOMMANDS" \
  PM2TEXT="$PM2TEXT" PM2KEYS="$PM2KEYS" PM2SPLIT="$PM2SPLIT" PBROWSER="$PBROWSER" /usr/bin/perl -MJSON::PP -e '
  print JSON::PP->new->canonical->encode({ seedHost => $ENV{SEED}, gesture149 => $ENV{P149} + 0,
    gesture299 => $ENV{P299} + 0, voiceOver => $ENV{PVO} + 0, keys => $ENV{PKEYS} + 0,
    hardwareKeys => $ENV{PHWKEYS} + 0, commands => $ENV{PCOMMANDS} + 0, m2Text => $ENV{PM2TEXT} + 0,
    m2Keys => $ENV{PM2KEYS} + 0, m2Split => $ENV{PM2SPLIT} + 0, browserLogin => $ENV{PBROWSER} + 0 })')
printf '%s\n' "$CONFIG" >"$RUN/ui-config.json"
CONFIG_B64=$(printf '%s' "$CONFIG" | base64 | tr -d '\n')

# ---------------------------------------------------------------- the tests
ONLY_TESTING=()
if [ ${#ONLY[@]} -eq 0 ]; then
  ONLY_TESTING=(-only-testing:iWezUITests)
else
  for o in "${ONLY[@]}"; do ONLY_TESTING+=("-only-testing:iWezUITests/$o"); done
fi
if [ "$MODE" = device ]; then
  echo "=================================================================================="
  echo "ui-tests: the iPad must have UI Automation on (Settings > Developer > UI Automation)"
  echo "ui-tests: and stay unlocked; the whole batch starts now: $(date +%T)"
  echo "=================================================================================="
fi
echo "== xcodebuild test-without-building $(date +%T) (waits for $BUILD_LOCK); log $ART/xcodebuild-test.log"
# A real command as bounded's pid (not a function's subshell), so its timeout reaches xcodebuild.
bounded 9000 lockf -k -t 7200 "$BUILD_LOCK" env TEST_RUNNER_IWEZ_UI_CONFIG="$CONFIG_B64" xcodebuild test-without-building \
  -project "$PROJECT" -scheme iWez -configuration Debug -derivedDataPath "$DERIVED" \
  -destination "$DESTINATION" "${ONLY_TESTING[@]}" ${SKIP_TESTING[@]+"${SKIP_TESTING[@]}"} \
  -resultBundlePath "$ART/result.xcresult" -jobs 2 \
  >"$ART/xcodebuild-test.log" 2>&1
TEST_STATUS=$?
echo "xcodebuild exited $TEST_STATUS"

# Sample and note lines start the tests' output lines; assertion messages quote samples mid-line.
grep -E '^gesture surface=' "$ART/xcodebuild-test.log" >"$RUN/gestures.txt" 2>/dev/null
grep -E '^gesture-note ' "$ART/xcodebuild-test.log" >"$RUN/gesture-notes.txt" 2>/dev/null
mkdir -p "$ART/attachments"
bounded 300 xcrun xcresulttool export attachments --path "$ART/result.xcresult" --output-path "$ART/attachments" \
  >"$ART/attachments.log" 2>&1 || echo "note: exporting attachments failed; see attachments.log"
bounded 300 xcrun xcresulttool get test-results tests --path "$ART/result.xcresult" >"$ART/test-results.json" 2>&1 ||
  echo "note: reading the test results from result.xcresult failed; see test-results.json"
# The gesture attachments hold the same lines, should the log not carry the tests' output.
if ! [ -s "$RUN/gestures.txt" ]; then
  grep -rh '^gesture surface=' "$ART/attachments" >"$RUN/gestures.txt" 2>/dev/null
  grep -rh '^gesture-note ' "$ART/attachments" >"$RUN/gesture-notes.txt" 2>/dev/null
fi
gesture_table <"$RUN/gestures.txt" >"$RUN/gesture-table.txt"

# Class and method names may hold digits (M2UITests).
CASES=$(grep -E "^Test Case '-\[iWezUITests\.[A-Za-z0-9_]+ [A-Za-z0-9_]+\]' (passed|failed|skipped)" "$ART/xcodebuild-test.log")
# none, or the test's result (passed, failed or skipped), of each test that reports what it sent
TAP_RESULT=none
HARDWARE_RESULT=none
ACCESSORY_RESULT=none
COMMANDS_RESULT=none
BROWSER_RESULT=none
: >"$ART/test-table.txt"
while IFS= read -r line; do
  [ -n "$line" ] || continue
  name=$(printf '%s' "$line" | sed -E "s/^Test Case '-\[iWezUITests\.([A-Za-z0-9_]+) ([A-Za-z0-9_]+)\]'.*/\1\/\2/")
  result=$(printf '%s' "$line" | sed -E "s/^Test Case '[^']*' (passed|failed|skipped) \(([0-9.]+) seconds\).*/\1 \2s/")
  case $name in
    KeyboardTests/testTapRaisesKeyboardAndTypingReachesPane) TAP_RESULT=${result%% *} ;;
    KeyboardTests/testHardwareKeysReachPaneAsTheirBytes) HARDWARE_RESULT=${result%% *} ;;
    M2UITests/testAccessoryDPadAndSwipeUp) ACCESSORY_RESULT=${result%% *} ;;
    CommandTests/testShortcutsOnATerminal) COMMANDS_RESULT=${result%% *} ;;
    BrowserLoginTests/testOpenURLForThisDeviceShowsALoginWhoseRedirectReachesTheHost) BROWSER_RESULT=${result%% *} ;;
  esac
  case $result in
    passed*) verdict PASS "test/$name" "$result"; printf '%-5s %-72s %s\n' PASS "$name" "${result#* }" >>"$ART/test-table.txt" ;;
    skipped*) info "test/$name" "$result"; printf '%-5s %-72s %s\n' SKIP "$name" "${result#* }" >>"$ART/test-table.txt" ;;
    *) verdict FAIL "test/$name" "$result"; printf '%-5s %-72s %s\n' FAIL "$name" "${result#* }" >>"$ART/test-table.txt" ;;
  esac
done <<<"$CASES"
if [ -z "$CASES" ]; then verdict FAIL tests "no test case ran (xcodebuild exit $TEST_STATUS); see xcodebuild-test.log"; fi
# A test that started and never reported (the runner crashed or was cut off) is a failure too.
ENDED=$(printf '%s\n' "$CASES" | sed -E "s/^Test Case '-\[iWezUITests\.([A-Za-z0-9_]+) ([A-Za-z0-9_]+)\]'.*/\1\/\2/")
STARTED=$(grep -E "^Test Case '-\[iWezUITests\.[A-Za-z0-9_]+ [A-Za-z0-9_]+\]' started" "$ART/xcodebuild-test.log" |
  sed -E "s/^Test Case '-\[iWezUITests\.([A-Za-z0-9_]+) ([A-Za-z0-9_]+)\]'.*/\1\/\2/" | sort -u)
while IFS= read -r name; do
  [ -n "$name" ] || continue
  printf '%s\n' "$ENDED" | grep -qxF "$name" && continue
  verdict FAIL "test/$name" "started, no result (the runner stopped); see xcodebuild-test.log"
  printf '%-5s %-72s %s\n' FAIL "$name" "no result" >>"$ART/test-table.txt"
done <<<"$STARTED"
grep -E 'error: -\[iWezUITests\.|: error: .*iWezUITests' "$ART/xcodebuild-test.log" | cut -c1-400 | while IFS= read -r line; do
  info assertion "$line"
done
if [ "$TEST_STATUS" = 0 ]; then
  verdict PASS xcodebuild "test-without-building exit 0"
else
  verdict FAIL xcodebuild "test-without-building exit $TEST_STATUS; see xcodebuild-test.log"
fi
info gestures "$(wc -l <"$RUN/gestures.txt" | tr -d ' ') samples in gestures.txt, table in gesture-table.txt (both also appended below)"
info gesture-notes "$(wc -l <"$RUN/gesture-notes.txt" | tr -d ' ') repairs between samples in gesture-notes.txt: $(sed -E 's/^gesture-note surface=([a-z]+) cols=([0-9]+) ([a-z-]+)( .*(after=[a-z-]+))?.*/\1-\2 \3 \5/' "$RUN/gesture-notes.txt" | sort | uniq -c | awk '{ printf "%s%s %s %s ×%s", (NR > 1 ? "; " : ""), $2, $3, $4, $1 }')"
# The app window the tests' terminal launches saw (`ui-test layout window WxH of screen WxH`,
# "(windowed)" when smaller than the screen), with how many launches saw each.
info window-layout "$(sed -n 's/^ui-test layout //p' "$ART/xcodebuild-test.log" | sort | uniq -c | awk '{ n = $1; $1 = ""; printf "%s%s ×%s", (NR > 1 ? "; " : ""), substr($0, 2), n }')"
# On an iPad simulator every launch must have had the whole screen: a windowed one means the Full
# Screen Apps setup did not take, whatever the defaults read back (the split test skips there).
if [ "$SIM_FAMILY" = iPad ] && grep -q '^ui-test layout .*(windowed)' "$ART/xcodebuild-test.log"; then
  verdict FAIL simulator/full-screen-apps "$(grep -c '^ui-test layout .*(windowed)' "$ART/xcodebuild-test.log") terminal launches got a window smaller than the screen: $(grep -m 1 '^ui-test layout .*(windowed)' "$ART/xcodebuild-test.log" | sed 's/^ui-test layout //')"
fi

# ---------------------------------------------------------------- the typing tests' reports
# One line `keyboard-test typed test=<name> pane=<id> keys=<n>` per typing test that sent keys,
# from the test output or, should the log not carry it, the test's `typed-keys` attachment.
TYPED_RE='^keyboard-test typed test=[a-z-]+ pane=[0-9]+ keys=[0-9]+$'
TYPED=$({ grep -Eh "$TYPED_RE" "$ART/xcodebuild-test.log"; grep -rhE "$TYPED_RE" "$ART/attachments"; } 2>/dev/null | sort -u)
TYPED_TESTS=$(printf '%s\n' "$TYPED" | sed -n 's/^keyboard-test typed test=\([a-z-]*\) .*/\1/p')
# typed_field TEST FIELD: FIELD (pane or keys) of TEST's report
typed_field() { printf '%s\n' "$TYPED" | sed -n "s/^keyboard-test typed test=$1 .*$2=\([0-9]*\).*/\1/p"; }
for test in $(printf '%s\n' "$TYPED_TESTS" | sort | uniq -d); do
  verdict FAIL "typed/$test" "reported twice with different counts: $(printf '%s\n' "$TYPED" | grep " test=$test " | tr '\n' ' ')"
done
for test in $TYPED_TESTS; do
  keys=$(typed_field "$test" keys | head -n 1)
  {
    echo "# $test: SetClientId, then one SendKeyDown per key the test reports sending ($keys)"
    echo "pdu=SetClientId class=input"
    for ((i = 0; i < keys; i++)); do echo "pdu=SendKeyDown class=input"; done
  } >"$RUN/keys-expected-$test.txt"
  info "typed/$test" "pane $(typed_field "$test" pane | head -n 1) keys $keys (keys-expected-$test.txt)"
done
# A typing test that passed without reporting its keys leaves its trace unchecked.
if [ "$TAP_RESULT" = passed ] && ! printf '%s\n' "$TYPED_TESTS" | grep -qx tap-typing; then
  verdict FAIL typed/tap-typing "the test passed without a keyboard-test typed report"
fi
if [ "$HARDWARE_RESULT" = passed ] && ! printf '%s\n' "$TYPED_TESTS" | grep -qx hardware-keys; then
  verdict FAIL typed/hardware-keys "the test passed without a keyboard-test typed report"
fi
if [ "$ACCESSORY_RESULT" = passed ] && ! printf '%s\n' "$TYPED_TESTS" | grep -qx accessory-bar; then
  verdict FAIL typed/accessory-bar "the test passed without a keyboard-test typed report"
fi
if [ "$BROWSER_RESULT" = passed ] && ! printf '%s\n' "$TYPED_TESTS" | grep -qx browser-login; then
  verdict FAIL typed/browser-login "the test passed without a keyboard-test typed report"
fi

# ---------------------------------------------------------------- the action tests' reports
# One line `ui-test actions test=<name> pane=<id> pdus=<Name>[,<Name>…]` per test that sent
# action PDUs from the pane it opened, in order; from the test output or its `actions` attachment.
ACTIONS_RE='^ui-test actions test=[a-z-]+ pane=[0-9]+ pdus=[A-Za-z0-9]+(,[A-Za-z0-9]+)*$'
ACTIONS=$({ grep -Eh "$ACTIONS_RE" "$ART/xcodebuild-test.log"; grep -rhE "$ACTIONS_RE" "$ART/attachments"; } 2>/dev/null | sort -u)
ACTION_TESTS=$(printf '%s\n' "$ACTIONS" | sed -n 's/^ui-test actions test=\([a-z-]*\) .*/\1/p')
# actions_field TEST FIELD: FIELD (pane or pdus) of TEST's report
actions_field() { printf '%s\n' "$ACTIONS" | sed -n "s/^ui-test actions test=$1 .*$2=\([A-Za-z0-9,]*\).*/\1/p"; }
for test in $(printf '%s\n' "$ACTION_TESTS" | sort | uniq -d); do
  verdict FAIL "actions/$test" "reported twice with different PDUs: $(printf '%s\n' "$ACTIONS" | grep " test=$test " | tr '\n' ' ')"
done
for test in $ACTION_TESTS; do
  sent=$(actions_field "$test" pdus | head -n 1)
  {
    echo "# $test: SetClientId, then the action PDUs the test reports sending ($sent)"
    echo "pdu=SetClientId class=input"
    for name in ${sent//,/ }; do echo "pdu=$name class=action"; done
  } >"$RUN/actions-expected-$test.txt"
  info "actions/$test" "pane $(actions_field "$test" pane | head -n 1) pdus $sent (actions-expected-$test.txt)"
done
if [ "$COMMANDS_RESULT" = passed ] && ! printf '%s\n' "$ACTION_TESTS" | grep -qx commands; then
  verdict FAIL actions/commands "the test passed without a ui-test actions report"
fi

# ---------------------------------------------------------------- the typing panes, from the mux side
if [ "$TAP_RESULT" = passed ] || [ "$TAP_RESULT" = failed ]; then
  info keys-input-path "$(grep -ho 'keyboard-test input_path=[A-Za-z-]*' "$ART/xcodebuild-test.log" | sort -u | tr '\n' ' ')"
  ta_text "$PKEYS" >"$RUN/keys-pane.txt" 2>&1
  if grep -Eq '^ui[[:space:]]*$' "$RUN/keys-pane.txt" && grep -Eq 'echo ui[[:space:]]*$' "$RUN/keys-pane.txt"; then
    verdict PASS keys-pane "get-text of pane $PKEYS shows the typed \`echo ui\` and its output line \`ui\`"
  else
    verdict FAIL keys-pane "get-text of pane $PKEYS lacks \`echo ui\` and the line \`ui\`; see keys-pane.txt"
  fi
else
  info keys-pane "the tap-typing test did not run (result: $TAP_RESULT)"
fi
# keys.pl's lines for u, i, Tab, Up (ESC [ A) and Return, the keys the hardware-key test requires.
HARDWARE_BYTES='k75 u|k69 i|k09 ^I|k1b ^[|k5b [|k41 A|k0d ^M'
if [ "$HARDWARE_RESULT" = passed ] || [ "$HARDWARE_RESULT" = failed ]; then
  ta_text "$PHWKEYS" >"$RUN/hardware-keys-pane.txt" 2>&1
  received=$(grep -E '^k[0-9a-f]{2} ' "$RUN/hardware-keys-pane.txt" | sed 's/[[:space:]]*$//' | tr '\n' '|')
  received=${received%|}
  after=${received#"$HARDWARE_BYTES"}
  after=${after#|}
  case $received in
    "$HARDWARE_BYTES" | "$HARDWARE_BYTES|"*)
      verdict PASS hardware-keys-pane "get-text of pane $PHWKEYS: u, i, Tab, Up, Return arrived as ${HARDWARE_BYTES//|/, }; after them: ${after:-nothing}" ;;
    *) verdict FAIL hardware-keys-pane "get-text of pane $PHWKEYS: want ${HARDWARE_BYTES//|/, } first, got ${received//|/, }; see hardware-keys-pane.txt" ;;
  esac
else
  info hardware-keys-pane "the hardware-key test did not run (result: $HARDWARE_RESULT)"
fi
# The accessory-bar test's keys.pl pane: one Right (the D-pad swipe), at least two Lefts (the held
# drag: the first arrow and its repeats), then `_` (the swipe-up on -), and as many keys (arrows
# plus `_`) as the test reported.
if [ "$ACCESSORY_RESULT" = passed ] || [ "$ACCESSORY_RESULT" = failed ]; then
  ta_text "$PM2KEYS" >"$RUN/accessory-bar-pane.txt" 2>&1
  received=$(grep -E '^k[0-9a-f]{2} ' "$RUN/accessory-bar-pane.txt" | sed 's/[[:space:]]*$//' | tr '\n' '|')
  received=${received%|}
  lefts=$(RECEIVED=$received /usr/bin/perl -e '
    my $r = "|$ENV{RECEIVED}|";
    my $arrow = sub { "\\|k1b \\^\\[\\|k5b \\[\\|k$_[0] $_[1]" };
    my ($right, $left) = ($arrow->("43", "C"), $arrow->("44", "D"));
    my $n = 0;
    if ($r =~ /^$right((?:$left)+)\|k5f _\|$/) { my $lefts = $1; $n = () = $lefts =~ /k44/g }
    print "$n\n"')
  reported=$(typed_field accessory-bar keys | head -n 1)
  if [ "${lefts:-0}" -ge 2 ] && [ "$reported" = "$((lefts + 2))" ]; then
    verdict PASS accessory-bar-pane "get-text of pane $PM2KEYS: Right, $lefts Lefts, _ ($reported keys, as reported)"
  else
    verdict FAIL accessory-bar-pane "get-text of pane $PM2KEYS: want Right, at least 2 Lefts, _ and the reported key count (${reported:-none}); got ${received//|/, }"
  fi
else
  info accessory-bar-pane "the accessory-bar test did not run (result: $ACCESSORY_RESULT)"
fi
# The browser-login test (§4.9), from the host side: wezterm-browser named this device, and the
# login's callback reached the program's port on the host through the forward.
if [ "$MODE" = device ] && { [ "$BROWSER_RESULT" = passed ] || [ "$BROWSER_RESULT" = failed ]; }; then
  ta_text "$PBROWSER" >"$RUN/browser-login-pane.txt" 2>&1
  ta_text "$PHTTP" >"$RUN/browser-login-http.txt" 2>&1
  opened=$(grep -o 'Opening in the browser of [^:]*' "$RUN/browser-login-pane.txt" | head -n 1)
  case $opened in
    "Opening in the browser of iWez ("*) verdict PASS browser-login-target "wezterm-browser: $opened" ;;
    *) verdict FAIL browser-login-target "wezterm-browser did not name an iWez client: ${opened:-no line}; see browser-login-pane.txt" ;;
  esac
  if grep -q "\"GET $BROWSER_CALLBACK?code=ui-test HTTP/1.1\"" "$RUN/browser-login-http.txt"; then
    verdict PASS browser-login-callback "the uihttp pane on the host logged $(grep -o "\"GET $BROWSER_CALLBACK[^\"]*\" [0-9]*" "$RUN/browser-login-http.txt" | head -n 1)"
  else
    verdict FAIL browser-login-callback "the uihttp pane logged no GET $BROWSER_CALLBACK; see browser-login-http.txt"
  fi
else
  info browser-login-host "the browser-login test did not run on a device (result: $BROWSER_RESULT)"
fi

# ---------------------------------------------------------------- PDU traces (§4.3)
# trace_pane TRACE_BASE: the pane the launch that wrote TRACE_BASE opened (its app log names the
# trace and, on its launch line, open_pane)
trace_pane() {
  local log
  for log in "$DOCS"/logs/app-*.log; do
    [ -f "$log" ] && grep -q " IWEZ trace path=[^ ]*/$1\.log" "$log" || continue
    grep -m 1 ' IWEZ launch ' "$log" | sed -n 's/.* open_pane=\([0-9][0-9]*\).*/\1/p'
    return 0
  done
}
if pull_docs && [ -n "$DOCS" ]; then
  mkdir -p "$RUN/traces"
  NON_READ_TRACES=0
  TRACE_COUNT=0
  # the reporting test (a typing test's name, or actions/<name>) of each checked trace with
  # non-read PDUs, one per line
  MATCHED=""
  for t in "$DOCS"/traces/pdu-*.log; do
    [ -f "$t" ] || continue
    base=$(basename "$t" .log)
    case $TRACES_BEFORE in *" $base.log "*) continue ;; esac
    TRACE_COUNT=$((TRACE_COUNT + 1))
    cp "$t" "$RUN/traces/"
    pdus=$(grep -c ' pdu=' "$t")
    non_read=$(grep ' pdu=' "$t" | grep -Evc 'class=read( |$)')
    if [ "$pdus" = 0 ]; then
      info "trace/$base" "no PDU (a launch that never connected)"
      continue
    fi
    if [ "$non_read" = 0 ]; then
      kind=browse-only
      args=("$t")
    else
      NON_READ_TRACES=$((NON_READ_TRACES + 1))
      pane=$(trace_pane "$base")
      test="" expected=""
      if [ -n "$pane" ]; then
        test=$(printf '%s\n' "$TYPED" | sed -n "s/^keyboard-test typed test=\([a-z-]*\) pane=$pane keys=[0-9]*\$/\1/p" | head -n 1)
        if [ -n "$test" ]; then
          expected=keys-expected-$test.txt
        else
          test=$(printf '%s\n' "$ACTIONS" | sed -n "s/^ui-test actions test=\([a-z-]*\) pane=$pane pdus=.*\$/\1/p" | head -n 1)
          if [ -n "$test" ]; then
            expected=actions-expected-$test.txt
            test=actions/$test
          fi
        fi
      fi
      if [ -z "$test" ]; then
        verdict FAIL "trace/$base" "non-read PDUs from the launch of pane ${pane:-?} (app log), which no typing or action test reported sending to"
        continue
      fi
      MATCHED+="$test"$'\n'
      kind="$test --expect $expected"
      args=(--expect "$RUN/$expected" "$t")
    fi
    if "$ROOT/scripts/pdu-trace-check.sh" "${args[@]}" >"$RUN/traces/$base.check" 2>&1; then
      verdict PASS "trace/$base" "$kind: $(grep -h '^summary' "$RUN/traces/$base.check")"
    else
      verdict FAIL "trace/$base" "$kind: $(grep -h -e '^summary' -e '^FAIL' "$RUN/traces/$base.check" | tr '\n' ' ')"
    fi
  done
  TRACES_OK=yes
  for test in $TYPED_TESTS; do
    want=1
    [ "$(typed_field "$test" keys | head -n 1)" = 0 ] && want=0
    got=$(printf '%s' "$MATCHED" | grep -cx "$test")
    if [ "$got" != "$want" ]; then
      TRACES_OK=no
      verdict FAIL "traces/$test" "$got traces with input PDUs on its pane $(typed_field "$test" pane | head -n 1), want $want"
    fi
  done
  for test in $ACTION_TESTS; do
    got=$(printf '%s' "$MATCHED" | grep -cx "actions/$test")
    if [ "$got" != 1 ]; then
      TRACES_OK=no
      verdict FAIL "traces/actions/$test" "$got traces with action PDUs on its pane $(actions_field "$test" pane | head -n 1), want 1"
    fi
  done
  if [ "$TRACE_COUNT" = 0 ]; then
    verdict FAIL traces "no Documents/traces/pdu-*.log from this session"
  elif [ "$TRACES_OK" = yes ]; then
    reporting=$(printf '%s\n' $TYPED_TESTS ${ACTION_TESTS:+$(printf 'actions/%s\n' $ACTION_TESTS)} | tr '\n' ' ')
    verdict PASS traces "$TRACE_COUNT traces; $NON_READ_TRACES with non-read PDUs, one per reporting test (${reporting% })"
  fi
  # The login sheet closed because the forward reported the callback served (§4.9).
  if [ "$MODE" = device ] && { [ "$BROWSER_RESULT" = passed ] || [ "$BROWSER_RESULT" = failed ]; }; then
    ended=""
    for log in "$DOCS"/logs/app-*.log; do
      [ -f "$log" ] || continue
      case $LOGS_BEFORE in *" $(basename "$log") "*) continue ;; esac
      ended+=$(grep -h ' IWEZ browser-login ended ' "$log")$'\n'
    done
    printf '%s' "$ended" >"$RUN/browser-login-app-log.txt"
    if printf '%s' "$ended" | grep -q 'reason=served'; then
      verdict PASS browser-login-served "$(printf '%s' "$ended" | grep -m 1 'reason=served' | sed 's/.* IWEZ //')"
    else
      verdict FAIL browser-login-served "no \`browser-login ended … reason=served\` in this session's app logs: ${ended:-none}"
    fi
  fi
else
  verdict FAIL traces "cannot read the app's Documents/"
fi
exit 0
}
main "$@"
