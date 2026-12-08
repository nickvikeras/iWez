#!/bin/bash
# usage: scripts/test-throwaway.sh
# What `make test-throwaway` runs (DESIGN §9, §12.1). It takes /tmp/iwez-build.lock itself for each
# cargo call (scripts/build-lock.sh), so it need not run under the lock; under it, it still works.
#   1. Resolves the throwaway directory (IWEZ_TEST_DIR, default /tmp/iwez-m0test) and its socket,
#      and refuses unless the resolved path is <resolved /tmp>/iwez-<name> (symlinks resolved), and
#      if that directory already exists (another run, or a stale one: scripts/throwaway.sh down
#      --name <name>).
#   2. Fetches vendor/wezterm (scripts/fetch-wezterm.sh; the workspace's path dependencies point
#      there), then brings up the throwaway (scripts/throwaway.sh up --name <name>) and tears it
#      down on every exit path.
#   3. Runs the contract tests: cargo test -p iwez-mux-host -- --include-ignored --test-threads=1,
#      with IWEZ_TEST_SOCK and IWEZ_TEST_DIR set.
#   4. Runs iwez-mux-host --trace-pdus for a busy 20 s window with subscriptions and a scrollback
#      request, then checks the trace with scripts/pdu-trace-check.sh (browse-only mode).
#   5. Runs iwez-mux-host --trace-pdus for a typing and action window (§6.6, §7.10): a fixed
#      script that arms a fixtures/keys.pl pane, sends keys, a paste, a write and a one-shot key,
#      arms a fixtures/mouse.pl pane (mouse reporting on, so it grabs the mouse) and sends it one
#      wheel notch (wheel-only SendMouseEvent, §4.3, §7.3), takes every §7.10 action on fixture
#      panes and shows one on the desktop. The typing window fails when the keys pane never prints
#      "keys ready" or the mouse pane "mouse ready" within 10 s. It checks the harness output, the
#      bytes the keys and mouse panes received and the actions' effects, then checks the trace
#      with scripts/pdu-trace-check.sh --expect and the expect file the script generates from the
#      same steps ($D/typing-expect.txt).
#   6. Runs iwez-mux-host --trace-pdus for a refused-wheel window: a wheel to the mouse pane
#      unarmed, to an armed plain shell pane (no mouse grab) and as a one-shot must all be refused
#      (exit 4, three ok=false steps), the mouse pane must receive nothing, and the trace must
#      pass the browse-only check (no PDU outside the §4.3 read set).
#   7. Prints a PASS/FAIL summary; logs are kept in target/test-throwaway/.
# Exit 0 iff every step passed; 1 on a failure; 2 on a refusal.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
TARGET_DIR=${CARGO_TARGET_DIR:-$ROOT/target}
LOGS=$TARGET_DIR/test-throwaway
LOCK=("$ROOT/scripts/build-lock.sh" env CARGO_BUILD_JOBS=2 NUM_JOBS=2 MAKEFLAGS=-j2)
REQUESTED=${IWEZ_TEST_DIR:-/tmp/iwez-m0test}

refuse() { echo "test-throwaway: REFUSED: $*" >&2; exit 2; }

# resolve PATH: PATH with every symlink resolved, also when its tail does not exist yet.
resolve() {
  local path=$1 tail=
  while [ ! -e "$path" ] && [ ! -L "$path" ]; do
    tail=/$(basename "$path")$tail
    path=$(dirname "$path")
  done
  if [ -d "$path" ]; then
    printf '%s%s\n' "$(cd -P "$path" && pwd)" "$tail"
  else
    # An existing non-directory (or dangling symlink) where a directory is needed.
    printf '%s%s\n' "$(cd -P "$(dirname "$path")" && pwd)/$(basename "$path")" "$tail"
  fi
}

case $REQUESTED in /*) ;; *) refuse "IWEZ_TEST_DIR=$REQUESTED is not absolute" ;; esac
TMP_REAL=$(cd -P /tmp && pwd)
RESOLVED=$(resolve "$REQUESTED")
SOCK_RESOLVED=$RESOLVED/sock
echo "test-throwaway: socket $REQUESTED/sock resolves to $SOCK_RESOLVED"
case $SOCK_RESOLVED in
  "$TMP_REAL"/iwez-*/sock) ;;
  *) refuse "$SOCK_RESOLVED does not start with /tmp/iwez- ($TMP_REAL/iwez-) after resolving symlinks" ;;
esac
NAME=${RESOLVED#"$TMP_REAL"/iwez-}
[[ $NAME =~ ^[A-Za-z0-9_-]+$ ]] || refuse "$RESOLVED is not $TMP_REAL/iwez-<name> with <name> in [A-Za-z0-9_-]"
D=/tmp/iwez-$NAME
[ "$(resolve "$D")" = "$RESOLVED" ] || refuse "$D does not resolve to $RESOLVED"
if [ -e "$D" ] || [ -L "$D" ]; then
  refuse "$D already exists (another run, or a stale throwaway: scripts/throwaway.sh down --name $NAME)"
fi
"${LOCK[@]}" "$ROOT/scripts/fetch-wezterm.sh" || { echo "test-throwaway: FAIL: scripts/fetch-wezterm.sh failed" >&2; exit 1; }

UP=0
cleanup() {
  local status=$?
  if [ "$UP" = 1 ] || [ -e "$D" ]; then
    mkdir -p "$LOGS"
    for f in mux.log trace.log trace-check.txt harness.log cargo-test.log typing.log typing-trace.log typing-expect.txt typing-trace-check.txt; do [ -f "$D/$f" ] && cp "$D/$f" "$LOGS/"; done
    "$ROOT/scripts/throwaway.sh" down --name "$NAME" || status=1
  fi
  exit $status
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

rm -rf "$LOGS"
mkdir -p "$LOGS"
UP=1
"$ROOT/scripts/throwaway.sh" up --name "$NAME" || { echo "test-throwaway: FAIL: the throwaway did not come up" >&2; exit 1; }
# shellcheck source=/dev/null
. "$D/panes.env"

cd "$ROOT"
echo "== contract tests (IWEZ_TEST_SOCK=$D/sock)"
IWEZ_TEST_SOCK=$D/sock IWEZ_TEST_DIR=$D "${LOCK[@]}" cargo test -p iwez-mux-host -- --include-ignored --test-threads=1 \
  2>&1 | tee "$D/cargo-test.log"
TEST_STATUS=${PIPESTATUS[0]}

wz() {
  env -u WEZTERM_UNIX_SOCKET -u WEZTERM_CONFIG_FILE -u WEZTERM_PANE WEZTERM_UNIX_SOCKET="$D/sock" HOME="$D/home" \
    /opt/homebrew/bin/wezterm --config-file "$D/wezterm.lua" cli --no-auto-start "$@"
}
# pane_field PANE KEY: the `wezterm cli list --format json` field KEY of pane PANE.
pane_field() {
  wz list --format json | /usr/bin/perl -MJSON::PP -e \
    'for (@{decode_json(join "", <STDIN>)}) { print "$_->{$ARGV[1]}\n" if $_->{pane_id} == $ARGV[0] }' "$1" "$2"
}

echo "== harness: busy 20 s window with --trace-pdus"
HARNESS_STATUS=1 HARNESS_NOTE="not run"
BUILD_STATUS=1
if "${LOCK[@]}" cargo build -p iwez-mux-host; then
  BUILD_STATUS=0
  BUSY=$(wz spawn --new-window --workspace trace -- /usr/bin/perl "$D/fixtures/busy.pl" 1500 120)
  "$TARGET_DIR/debug/iwez-mux-host" --socket "$D/sock" --secs 20 --trace-pdus "$D/trace.log" \
    --watch "$BUSY:full:30" --watch "$PANE_RELAY_AGENT:full:10" --watch "$PANE_STATUS_SPINNER:thumb:5" \
    --scrollback "$BUSY:200" >"$D/harness.log" 2>&1
  HARNESS_STATUS=$?
  HARNESS_NOTE="exit $HARNESS_STATUS"
  if [ $HARNESS_STATUS = 0 ]; then
    grep -q '^handshake codec=' "$D/harness.log" || { HARNESS_STATUS=1; HARNESS_NOTE="no handshake"; }
    grep -q "^frame pane=$BUSY .*flags=FULL" "$D/harness.log" || { HARNESS_STATUS=1; HARNESS_NOTE="no FULL frame for pane $BUSY"; }
    grep -q "^frame pane=$BUSY .*flags=[A-Z_|]*SCROLLBACK" "$D/harness.log" || { HARNESS_STATUS=1; HARNESS_NOTE="no scrollback frame for pane $BUSY"; }
  fi
  [ $HARNESS_STATUS = 0 ] && HARNESS_NOTE="$(grep -c '^frame ' "$D/harness.log") frames; $(grep '^# stats' "$D/harness.log")"
  grep -Ev '^(frame|title|activity|ingest) ' "$D/harness.log" | tail -15
fi

echo "== PDU trace check"
TRACE_STATUS=1
if [ -s "$D/trace.log" ]; then
  "$ROOT/scripts/pdu-trace-check.sh" "$D/trace.log" | tee "$D/trace-check.txt"
  TRACE_STATUS=${PIPESTATUS[0]}
fi

echo "== harness: typing and actions with --trace-pdus"
TYPING_STATUS=1 TYPING_NOTE="not run"
if [ $BUILD_STATUS = 0 ]; then
  KEYS=$(wz spawn --new-window --workspace typing -- /usr/bin/perl "$D/fixtures/keys.pl")
  MOUSE=$(wz spawn --new-window --workspace typing -- /usr/bin/perl "$D/fixtures/mouse.pl")
  ACT=$(wz spawn --new-window --workspace typing-act --cwd "$D/work/iWez/master")
  VICTIM=$(wz spawn --new-window --workspace typing-act)
  ACT_WINDOW=$(pane_field "$ACT" window_id)
  ACT_TAB=$(pane_field "$ACT" tab_id)
  CWD=$(cd -P "$D/work/iWez/master" && pwd)
  KEYS_READY=no MOUSE_READY=no
  for _ in $(seq 100); do
    case $(wz get-text --pane-id "$KEYS") in *'keys ready'*) KEYS_READY=yes; break ;; esac
    sleep 0.1
  done
  [ $KEYS_READY = yes ] || echo "FAIL: the keys fixture (pane $KEYS) never printed \"keys ready\" within 10 s" >&2
  for _ in $(seq 100); do
    case $(wz get-text --pane-id "$MOUSE") in *'mouse ready'*) MOUSE_READY=yes; break ;; esac
    sleep 0.1
  done
  [ $MOUSE_READY = yes ] || echo "FAIL: the mouse fixture (pane $MOUSE) never printed \"mouse ready\" within 10 s" >&2
  # pane_bytes PANE: the bytes a keys.pl or mouse.pl pane received, as hex; each prints
  # "k<hex> <cat -v>" and only the hex counts (a space byte's line ends in blanks).
  pane_bytes() {
    wz get-text --pane-id "$1" --start-line -3500 | sed -n 's/^k\([0-9a-f][0-9a-f]\).*/\1/p' | tr -d '\n'
  }
  # step FLAG VALUE [EXPECTED_PDU [KEYS_HEX]]: one harness flag, the non-read PDU it sends (a
  # pdu-trace-check.sh --expect line) and the bytes the keys pane receives, as hex.
  FLAGS=() EXPECT=("pdu=SetClientId class=input") KEYS_WANT=
  step() { FLAGS+=("$1" "$2"); [ -z "${3:-}" ] || EXPECT+=("$3"); KEYS_WANT+=${4:-}; }
  step --arm "$KEYS"
  step --send-key "$KEYS:a" "pdu=SendKeyDown class=input" 61
  step --send-key "$KEYS:Enter" "pdu=SendKeyDown class=input" 0d
  step --send-key "$KEYS:c+ctrl" "pdu=SendKeyDown class=input" 03
  step --send-key "$KEYS:Up" "pdu=SendKeyDown class=input" 1b5b41
  step --send-key "$KEYS:x+alt" "pdu=SendKeyDown class=input" 1b78
  step --paste "$KEYS:typed paste" "pdu=SendPaste class=input" 7479706564207061737465
  step --write "$KEYS:1b5b42" "pdu=WriteToPane class=input" 1b5b42
  step --once "$KEYS:key:Tab" "pdu=SendKeyDown class=input" 09
  step --arm "$MOUSE"
  # One wheel notch up over column 4, row 2; wezterm reports it in SGR form: ESC [ < 64 ; 5 ; 3 M.
  step --wheel "$MOUSE:up:4:2" "pdu=SendMouseEvent class=input"
  MOUSE_WANT=1b5b3c36343b353b334d
  step --action "spawn-tab:$ACT_WINDOW:typing-act:120:40:$CWD" "pdu=SpawnV2 class=action"
  step --action "spawn-workspace:typing-new:120:40:$CWD" "pdu=SpawnV2 class=action"
  step --action "split-right:$ACT" "pdu=SplitPane class=action"
  step --action "split-down:$ACT" "pdu=SplitPane class=action"
  step --action "rename-tab:$ACT_TAB:typed title" "pdu=TabTitleChanged class=action"
  step --action "rename-workspace:typing-act:typing-renamed" "pdu=RenameWorkspace class=action"
  step --action "kill-pane:$VICTIM" "pdu=KillPane class=action"
  step --show-on-desktop "$ACT" "pdu=SetFocusedPane class=action session=side"
  {
    echo "# Generated by scripts/test-throwaway.sh: the typing window's non-read PDUs in order (§4.3)."
    printf '%s\n' "${EXPECT[@]}"
  } >"$D/typing-expect.txt"
  "$TARGET_DIR/debug/iwez-mux-host" --socket "$D/sock" --secs 8 --trace-pdus "$D/typing-trace.log" \
    --watch "$MOUSE:full:10" "${FLAGS[@]}" >"$D/typing.log" 2>&1
  TYPING_STATUS=$?
  TYPING_NOTE="exit $TYPING_STATUS"
  typing_fail() { TYPING_STATUS=1; TYPING_NOTE=$1; }
  if [ $TYPING_STATUS = 0 ]; then
    ACTIONS_OK=$(grep -c '^action id=[0-9]* ok=true ' "$D/typing.log")
    INPUT_OK=$(grep -c '^input step=[0-9]* .* ok=true$' "$D/typing.log")
    KEYS_GOT= MOUSE_GOT=
    for _ in $(seq 50); do
      KEYS_GOT=$(pane_bytes "$KEYS")
      MOUSE_GOT=$(pane_bytes "$MOUSE")
      [ "$KEYS_GOT" = "$KEYS_WANT" ] && [ "$MOUSE_GOT" = "$MOUSE_WANT" ] && break
      sleep 0.1
    done
    grep -q '^# steps done$' "$D/typing.log" || typing_fail "the script did not finish"
    [ "$ACTIONS_OK" = 8 ] || typing_fail "$ACTIONS_OK of 8 actions ok"
    [ "$INPUT_OK" = 9 ] || typing_fail "$INPUT_OK of 9 input steps ok"
    [ "$KEYS_GOT" = "$KEYS_WANT" ] || typing_fail "the keys pane received $KEYS_GOT, want $KEYS_WANT"
    [ "$MOUSE_GOT" = "$MOUSE_WANT" ] || typing_fail "the mouse pane received $MOUSE_GOT, want $MOUSE_WANT"
    [ "$(pane_field "$ACT" tab_title)" = "typed title" ] || typing_fail "tab $ACT_TAB was not renamed"
    [ "$(pane_field "$ACT" workspace)" = typing-renamed ] || typing_fail "workspace typing-act was not renamed"
    [ "$(pane_field "$ACT" is_active)" = 1 ] || typing_fail "pane $ACT is not active after show on desktop"
    [ -z "$(pane_field "$VICTIM" pane_id)" ] || typing_fail "pane $VICTIM was not killed"
    [ $TYPING_STATUS = 0 ] && TYPING_NOTE="$ACTIONS_OK actions and $INPUT_OK input steps ok; keys pane got $KEYS_GOT; mouse pane got $MOUSE_GOT"
  fi
  # A fixture that never became ready explains every other typing failure, so its note wins.
  [ $MOUSE_READY = yes ] || typing_fail "the mouse fixture (pane $MOUSE) never printed \"mouse ready\" within 10 s"
  [ $KEYS_READY = yes ] || typing_fail "the keys fixture (pane $KEYS) never printed \"keys ready\" within 10 s"
  grep -E '^(# step|# steps|# side|# waiting|input |action |# session|# stats)' "$D/typing.log" | tail -30
fi

echo "== PDU trace check (typing and actions, --expect)"
TYPING_TRACE_STATUS=1
if [ -s "$D/typing-trace.log" ]; then
  "$ROOT/scripts/pdu-trace-check.sh" --expect "$D/typing-expect.txt" "$D/typing-trace.log" | tee "$D/typing-trace-check.txt"
  TYPING_TRACE_STATUS=${PIPESTATUS[0]}
fi

echo "== harness: refused wheels with --trace-pdus"
WHEEL_STATUS=1 WHEEL_NOTE="not run"
if [ $BUILD_STATUS = 0 ] && [ "${MOUSE_READY:-no}" = yes ]; then
  PLAIN=$(wz spawn --new-window --workspace wheel)
  MOUSE_BEFORE=$(pane_bytes "$MOUSE")
  # Unarmed, armed but not grabbed (a plain shell), and one-shot: each must be refused.
  "$TARGET_DIR/debug/iwez-mux-host" --socket "$D/sock" --secs 6 --trace-pdus "$D/wheel-trace.log" \
    --watch "$MOUSE:full:10" --watch "$PLAIN:full:10" \
    --wheel "$MOUSE:up:1:1" --arm "$PLAIN" --wheel "$PLAIN:up:1:1" --once "$MOUSE:wheel:down:1:1" \
    >"$D/wheel.log" 2>&1
  WHEEL_EXIT=$?
  WHEEL_STATUS=0
  wheel_fail() { WHEEL_STATUS=1; WHEEL_NOTE=$1; }
  REFUSED=$(grep -c '^input step=[0-9]* .* ok=false$' "$D/wheel.log")
  sleep 0.5
  MOUSE_AFTER=$(pane_bytes "$MOUSE")
  [ $WHEEL_EXIT = 4 ] || wheel_fail "exit $WHEEL_EXIT, want 4 (steps refused)"
  grep -q '^# steps done$' "$D/wheel.log" || wheel_fail "the script did not finish"
  [ "$REFUSED" = 3 ] || wheel_fail "$REFUSED of 3 wheel steps refused"
  [ "$MOUSE_AFTER" = "$MOUSE_BEFORE" ] || wheel_fail "the mouse pane received ${MOUSE_AFTER#"$MOUSE_BEFORE"}"
  if [ -s "$D/wheel-trace.log" ]; then
    "$ROOT/scripts/pdu-trace-check.sh" "$D/wheel-trace.log" | tee "$D/wheel-trace-check.txt"
    [ "${PIPESTATUS[0]}" = 0 ] || wheel_fail "the trace has PDUs outside the §4.3 read set"
  else
    wheel_fail "no trace"
  fi
  [ $WHEEL_STATUS = 0 ] && WHEEL_NOTE="$REFUSED wheel steps refused; $(grep -h '^summary' "$D/wheel-trace-check.txt")"
  grep -E '^(# step|# steps|# waiting|input |# session|# stats)' "$D/wheel.log" | tail -12
fi

verdict() { [ "$1" = 0 ] && echo PASS || echo FAIL; }
echo
echo "== test-throwaway summary (throwaway $D; logs in $LOGS)"
echo "contract tests:       $(verdict $TEST_STATUS)  $(grep -h '^test result:' "$D/cargo-test.log" | tr '\n' ' ')"
grep -h ' \.\.\. FAILED$' "$D/cargo-test.log" | sed 's/^/  /'
echo "harness window:       $(verdict $HARNESS_STATUS)  $HARNESS_NOTE"
echo "pdu trace check:      $(verdict $TRACE_STATUS)  $(grep -h '^summary' "$D/trace-check.txt" 2>/dev/null)"
echo "typing window:        $(verdict $TYPING_STATUS)  $TYPING_NOTE"
echo "typing trace check:   $(verdict $TYPING_TRACE_STATUS)  $(grep -h '^summary' "$D/typing-trace-check.txt" 2>/dev/null)"
echo "refused wheels:       $(verdict $WHEEL_STATUS)  $WHEEL_NOTE"
if [ $TEST_STATUS = 0 ] && [ $HARNESS_STATUS = 0 ] && [ $TRACE_STATUS = 0 ] && [ $TYPING_STATUS = 0 ] && [ $TYPING_TRACE_STATUS = 0 ] && [ $WHEEL_STATUS = 0 ]; then
  echo "RESULT: PASS"
  exit 0
fi
echo "RESULT: FAIL"
exit 1
