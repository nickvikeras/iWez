#!/bin/bash
# Throwaway WezTerm mux (and optional user sshd) on this Mac, for development and the
# iwez-mux-host contract tests (DESIGN §9 "Throwaway-server safety", §12.1).
#
# usage: scripts/throwaway.sh up          [--name NAME] [--sshd PORT] [--lan] [--keys]
#        scripts/throwaway.sh down        [--name NAME]
#        scripts/throwaway.sh status      [--name NAME]
#        scripts/throwaway.sh restart-mux [--name NAME] [--keys]
#        scripts/throwaway.sh add-key     [--name NAME] '<authorized_keys line>'
#        scripts/throwaway.sh fake-codec  [--name NAME] [--codec N]
#        scripts/throwaway.sh keys        [--name NAME] [--workspace WS]
#        scripts/throwaway.sh get-text    [--name NAME] --pane P [--start-line N]
#        scripts/throwaway.sh query       [--name NAME] final|sample SECS
#
# Everything lives in the 0700 directory D=/tmp/iwez-NAME (NAME defaults to m0; [A-Za-z0-9_-]).
#   up           starts wezterm-mux-server exactly as
#                  env -u WEZTERM_UNIX_SOCKET HOME=$D/home XDG_RUNTIME_DIR=$D/runtime \
#                    /opt/homebrew/bin/wezterm-mux-server --config-file $D/wezterm.lua
#                (config: fixtures/wezterm.lua; socket $D/sock) and fills it with fixture
#                workspaces. It refuses a wezterm-mux-server whose --version does not end in
#                the pinned revision (the first 8 hex digits of REV in scripts/fetch-wezterm.sh).
#                The fixture programs run from copies in $D/fixtures, so every fixture process
#                names $D in its argv. The pane ids go to $D/panes.env:
#                  default   the server's first pane (idle bash)            PANE_DEFAULT
#                  iWez      master: untitled, cwd $D/work/iWez/master       PANE_IWEZ_MASTER
#                            relay:  titled, split: agent | busy output      PANE_RELAY_AGENT, PANE_RELAY_BUSY
#                            status: titled, spinner-only title writer       PANE_STATUS_SPINNER
#                  notes     master: untitled, cwd $D/work/notes/master      PANE_NOTES_MASTER
#                With --sshd PORT it also starts a user sshd on 127.0.0.1:PORT (and the en0 address
#                with --lan): its own ed25519 host key, AuthorizedKeysFile $D/authorized_keys,
#                streamlocal forwarding allowed, ClientAlive 30/2, no PAM.
#                Prints the socket path, the sshd listeners and the host-key fingerprint.
#   down         stops only processes proven to belong to this throwaway (pidfile + argv, and the
#                process trees under them), then removes $D.
#   restart-mux  stops the mux (as down does) and starts and fills a fresh one in the same $D, so
#                a client sees the mux restart (pane ids start again from 0).
#   add-key      appends one authorized_keys line to $D/authorized_keys (idempotent).
#   fake-codec   starts `iwez-mux-host --serve-fake-codec N --socket $D/fake-codec.sock` in the
#                background (N defaults to 46; pidfile $D/fake-codec.pid, log $D/fake-codec.log):
#                a fake mux that answers GetCodecVersion with codec N, for the §4.3 codec gate.
#                Clients reach it like the mux, e.g. by streamlocal through the throwaway sshd.
#                The binary is $IWEZ_MUX_HOST, default <cargo target dir>/debug/iwez-mux-host
#                (build it first: cargo build -p iwez-mux-host). `down` stops it.
#   keys         spawns a keys pane: a new window in workspace WS (default "keys") running
#                fixtures/keys.pl with bracketed paste on (DECSET 2004 is written before keys.pl
#                starts, so the mux wraps pastes in ESC[200~ … ESC[201~), once keys.pl prints
#                "keys ready". Prints `PANE_KEYS=<id>`. `up --keys` and `restart-mux --keys` add
#                one to the fixtures (PANE_KEYS in panes.env, workspace "keys") unless panes.env
#                already has one.
#   get-text     `wezterm cli get-text --pane-id P` (from --start-line N when given; -3500
#                reaches the whole scrollback).
#   query        read-only views: `final` prints `final <unix_ms> list <json>` and `final
#                <unix_ms> clients <json>` (list and list-clients --format json on one line each,
#                "null" when the cli fails); `sample SECS` prints such a pair, tagged `sample`,
#                every 0.5 s for SECS seconds.
# Every `wezterm cli` call uses --no-auto-start, WEZTERM_UNIX_SOCKET=$D/sock and --config-file
# $D/wezterm.lua (so spawned windows get the fixture geometry, 149x61).
# Never touches ~/.ssh, the user's config, the user's muxes or processes.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
FIX=$ROOT/fixtures
WEZTERM=/opt/homebrew/bin/wezterm
MUX_SERVER=/opt/homebrew/bin/wezterm-mux-server
PERL=/usr/bin/perl

die() { echo "throwaway.sh: $*" >&2; exit 1; }
usage() { sed -n '4,13p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

[ $# -ge 1 ] || usage
CMD=$1; shift
NAME=m0 SSHD_PORT= LAN=0 KEY_LINE= FAKE_CODEC=46 KEYS=0 WORKSPACE=keys PANE= START_LINE= QUERY= QUERY_SECS=0
while [ $# -gt 0 ]; do
  case $1 in
    --name) [ $# -ge 2 ] || usage; NAME=$2; shift 2 ;;
    --sshd) [ $# -ge 2 ] || usage; SSHD_PORT=$2; shift 2 ;;
    --lan) LAN=1; shift ;;
    --codec) [ $# -ge 2 ] || usage; FAKE_CODEC=$2; shift 2 ;;
    --keys) [ "$CMD" = up ] || [ "$CMD" = restart-mux ] || usage; KEYS=1; shift ;;
    --workspace) [ "$CMD" = keys ] && [ $# -ge 2 ] || usage; WORKSPACE=$2; shift 2 ;;
    --pane) [ "$CMD" = get-text ] && [ $# -ge 2 ] || usage; PANE=$2; shift 2 ;;
    --start-line) [ "$CMD" = get-text ] && [ $# -ge 2 ] || usage; START_LINE=$2; shift 2 ;;
    -*) usage ;;
    *)
      if [ "$CMD" = add-key ] && [ -z "$KEY_LINE" ]; then KEY_LINE=$1; shift
      elif [ "$CMD" = query ] && [ -z "$QUERY" ]; then QUERY=$1; shift
      elif [ "$CMD" = query ] && [ "$QUERY" = sample ] && [ "$QUERY_SECS" = 0 ]; then QUERY_SECS=$1; shift
      else usage
      fi
      ;;
  esac
done
[[ $NAME =~ ^[A-Za-z0-9_-]+$ ]] || die "bad --name '$NAME' (want [A-Za-z0-9_-]+)"
[ -z "$SSHD_PORT" ] || [[ $SSHD_PORT =~ ^[0-9]+$ && $SSHD_PORT -ge 1024 && $SSHD_PORT -le 65535 ]] \
  || die "bad --sshd port '$SSHD_PORT' (want 1024-65535)"
[[ $FAKE_CODEC =~ ^[0-9]{1,9}$ ]] || die "bad --codec '$FAKE_CODEC' (want a number)"
[[ $WORKSPACE =~ ^[A-Za-z0-9_.-]+$ ]] || die "bad --workspace '$WORKSPACE' (want [A-Za-z0-9_.-]+)"
[ "$CMD" != get-text ] || [[ $PANE =~ ^[0-9]+$ ]] || usage
[ -z "$START_LINE" ] || [[ $START_LINE =~ ^-?[0-9]+$ ]] || die "bad --start-line '$START_LINE'"
if [ "$CMD" = query ]; then
  case $QUERY in
    final) [ "$QUERY_SECS" = 0 ] || usage ;;
    sample) [[ $QUERY_SECS =~ ^[0-9]{1,4}$ ]] && [ "$QUERY_SECS" -gt 0 ] || usage ;;
    *) usage ;;
  esac
fi

D=/tmp/iwez-$NAME
TMP_REAL=$(cd -P /tmp && pwd)

# check_dir: $D must be a real directory (not a symlink) owned by this user, and must resolve to
# <real /tmp>/iwez-NAME. Exits otherwise.
check_dir() {
  [ ! -L "$D" ] || die "$D is a symlink; refusing"
  [ -d "$D" ] || die "$D does not exist"
  [ -O "$D" ] || die "$D is not owned by $(id -un); refusing"
  [ "$(cd -P "$D" && pwd)" = "$TMP_REAL/iwez-$NAME" ] || die "$D does not resolve to $TMP_REAL/iwez-$NAME; refusing"
}

wz() {
  env -u WEZTERM_UNIX_SOCKET -u WEZTERM_CONFIG_FILE WEZTERM_UNIX_SOCKET="$D/sock" HOME="$D/home" \
    "$WEZTERM" --config-file "$D/wezterm.lua" cli --no-auto-start "$@"
}

# args_of PID: its argv (as `ps` shows it), or nothing if it is gone.
args_of() { /bin/ps -o args= -p "$1" 2>/dev/null || true; }
# identity_of PID: start time and executable of PID, or nothing if it is gone. Unlike argv it
# does not change when a process rewrites its title (sshd does), and a reused pid gets a new one.
identity_of() { /bin/ps -o lstart=,comm= -p "$1" 2>/dev/null || true; }

# descendants PID: every process below PID (children first found breadth-first), one per line.
descendants() {
  local table queue=("$1") pid child
  table=$(/bin/ps -axo pid=,ppid=)
  while [ ${#queue[@]} -gt 0 ]; do
    pid=${queue[0]}; queue=("${queue[@]:1}")
    for child in $(awk -v p="$pid" '$2 == p { print $1 }' <<<"$table"); do
      echo "$child"; queue+=("$child")
    done
  done
}

# kill_proven PID IDENTITY: TERM, then KILL after 2 s, but only while PID still has IDENTITY.
kill_proven() {
  local pid=$1 want=$2
  [ -n "$want" ] && [ "$(identity_of "$pid")" = "$want" ] || return 0
  kill "$pid" 2>/dev/null || return 0
  for _ in $(seq 20); do [ "$(identity_of "$pid")" = "$want" ] || return 0; sleep 0.1; done
  kill -9 "$pid" 2>/dev/null || true
}

# stop_tree PIDFILE PATTERN: stops the pidfile's process if its argv matches PATTERN (a `case`
# glob), together with every process that was below it when it was found. Removes the pidfile.
stop_tree() {
  local file=$1 pattern=$2 pid args identity kids=() kid_ids=() k i
  pid=$(cat "$file" 2>/dev/null) || return 0
  [[ $pid =~ ^[0-9]+$ ]] || { rm -f "$file"; return 0; }
  identity=$(identity_of "$pid")
  args=$(args_of "$pid")
  # shellcheck disable=SC2254
  case $args in
    $pattern) ;;
    *) [ -z "$args" ] || echo "throwaway.sh: $file names pid $pid ($args), not this throwaway; leaving it alone" >&2
       rm -f "$file"; return 0 ;;
  esac
  while read -r k; do
    [ -n "$k" ] || continue
    kids+=("$k"); kid_ids+=("$(identity_of "$k")")
  done < <(descendants "$pid")
  kill_proven "$pid" "$identity"
  for i in "${!kids[@]}"; do kill_proven "${kids[$i]}" "${kid_ids[$i]}"; done
  rm -f "$file"
}

# sweep: stops any remaining process of this user whose argv names a path inside $D
# (fixture programs started with --go $D/…, harness runs against $D/sock).
sweep() {
  local pid args
  while read -r pid args; do
    [ "$pid" = $$ ] && continue
    [ "$pid" = "$PPID" ] && continue
    case $args in *"$D/"*) kill_proven "$pid" "$(identity_of "$pid")" ;; esac
  done < <(/bin/ps -U "$(id -u)" -o pid=,args=)
}

MUX_PATTERN="$MUX_SERVER --config-file $D/wezterm.lua"
SSHD_PATTERN="*/usr/sbin/sshd -D -e -f /dev/null * -h $D/hostkey *"
FAKE_CODEC_PATTERN="*/iwez-mux-host --serve-fake-codec [0-9]* --socket $D/fake-codec.sock"

mux_running() {
  [ "$(args_of "$(cat "$D/mux.pid" 2>/dev/null || echo 0)")" = "$MUX_PATTERN" ] && [ -S "$D/sock" ] && wz list >/dev/null 2>&1
}

# check_mux_revision: refuses a wezterm-mux-server that is not at the revision the build pins
# (REV in scripts/fetch-wezterm.sh; DESIGN §12.1). WezTerm's version string ends in the first
# 8 hex digits of its commit, e.g. "wezterm-mux-server 20260917-114457-b09b56c2".
check_mux_revision() {
  local rev version
  rev=$(sed -n 's/^REV=\([0-9a-f]\{8,\}\)$/\1/p' "$ROOT/scripts/fetch-wezterm.sh")
  [ -n "$rev" ] || die "no REV= line in $ROOT/scripts/fetch-wezterm.sh"
  version=$("$MUX_SERVER" --version 2>/dev/null) || die "$MUX_SERVER --version failed"
  case $version in
    *-"${rev:0:8}") ;;
    *) die "$MUX_SERVER reports '$version', not the pinned revision ${rev:0:8} (REV in scripts/fetch-wezterm.sh)" ;;
  esac
}

# start_mux: copies the config and the fixture programs into $D (so every fixture pane's argv
# names $D) and starts the mux. If it does not come up, or reports a config error (it would then
# run on built-in defaults with a socket elsewhere), the process it started is stopped again.
start_mux() {
  check_mux_revision
  rm -f "$D/sock"
  cp "$FIX/wezterm.lua" "$D/wezterm.lua"
  mkdir -p "$D/fixtures"
  cp "$FIX"/*.pl "$D/fixtures/"
  : >"$D/mux.log"
  env -u WEZTERM_UNIX_SOCKET HOME="$D/home" XDG_RUNTIME_DIR="$D/runtime" \
    nohup "$MUX_SERVER" --config-file "$D/wezterm.lua" >>"$D/mux.log" 2>&1 </dev/null &
  echo $! >"$D/mux.pid"
  for _ in $(seq 100); do
    [ -S "$D/sock" ] && wz list >/dev/null 2>&1 && break
    grep -qi 'configuration' "$D/mux.log" && break
    sleep 0.1
  done
  if ! mux_running || grep -qi 'configuration' "$D/mux.log"; then
    stop_tree "$D/mux.pid" "$MUX_PATTERN"
    tail -5 "$D/mux.log" >&2
    die "the mux did not come up with $D/wezterm.lua (log: $D/mux.log); stopped it"
  fi
  populate
}

# populate: the fixture workspaces (see the header). The server's first pane is `default`.
populate() {
  local first p_master p_relay p_busy p_status p_notes
  mkdir -p "$D/work/iWez/master" "$D/work/iWez/worktrees/relay" "$D/work/notes/master"
  for _ in $(seq 50); do
    first=$(wz list --format json | "$PERL" -MJSON::PP -e 'my $l = decode_json(join "", <STDIN>); print $l->[0]{pane_id} // ""')
    [ -n "$first" ] && break; sleep 0.1
  done
  [ -n "$first" ] || die "the mux has no initial pane"
  p_master=$(wz spawn --new-window --workspace iWez --cwd "$D/work/iWez/master")
  p_relay=$(wz spawn --pane-id "$p_master" --cwd "$D/work/iWez/worktrees/relay" -- \
    "$PERL" "$D/fixtures/agent.pl" "Refactor the session core" 12 6 0)
  wz set-tab-title --pane-id "$p_relay" relay
  p_busy=$(wz split-pane --pane-id "$p_relay" --right --percent 50 --cwd "$D/work/iWez/worktrees/relay" -- \
    "$PERL" "$D/fixtures/busy.pl" 20 100)
  p_status=$(wz spawn --pane-id "$p_master" -- "$PERL" "$D/fixtures/spinner-title.pl" 0.08 "Indexing")
  wz set-tab-title --pane-id "$p_status" status
  p_notes=$(wz spawn --new-window --workspace notes --cwd "$D/work/notes/master")
  cat >"$D/panes.env" <<EOF
PANE_DEFAULT=$first
PANE_IWEZ_MASTER=$p_master
PANE_RELAY_AGENT=$p_relay
PANE_RELAY_BUSY=$p_busy
PANE_STATUS_SPINNER=$p_status
PANE_NOTES_MASTER=$p_notes
EOF
}

# spawn_keys WS: a keys pane in a new window of workspace WS: fixtures/keys.pl behind a DECSET 2004
# (bracketed paste on); prints its pane id once keys.pl has printed "keys ready"
spawn_keys() {
  local pane
  pane=$(wz spawn --new-window --workspace "$1" -- /bin/sh -c 'printf "\033[?2004h"; exec "$0" "$@"' "$PERL" "$D/fixtures/keys.pl")
  [[ $pane =~ ^[0-9]+$ ]] || die "spawning the keys pane failed"
  for _ in $(seq 100); do
    case $(wz get-text --pane-id "$pane" 2>/dev/null) in *"keys ready"*) echo "$pane"; return 0 ;; esac
    sleep 0.1
  done
  die "the keys pane $pane never printed 'keys ready'"
}
# ensure_keys: with --keys, a keys pane in workspace "keys" recorded as PANE_KEYS in panes.env
ensure_keys() {
  local pane
  [ "$KEYS" = 1 ] || return 0
  grep -q '^PANE_KEYS=' "$D/panes.env" 2>/dev/null && return 0
  pane=$(spawn_keys keys)
  echo "PANE_KEYS=$pane" >>"$D/panes.env"
  echo "PANE_KEYS=$pane"
}
# query_pair TAG: one `TAG <unix_ms> list <json>` and one `TAG <unix_ms> clients <json>` line
query_pair() {
  local ms list clients oneline='local $/; print JSON::PP->new->canonical->encode(decode_json(<STDIN>))'
  ms=$("$PERL" -MTime::HiRes=time -e 'printf "%d", time * 1000')
  list=$(wz list --format json 2>/dev/null | "$PERL" -MJSON::PP -e "$oneline" 2>/dev/null) || list=null
  clients=$(wz list-clients --format json 2>/dev/null | "$PERL" -MJSON::PP -e "$oneline" 2>/dev/null) || clients=null
  printf '%s %s list %s\n%s %s clients %s\n' "$1" "$ms" "$list" "$1" "$ms" "$clients"
}

sshd_running() { case $(args_of "$(cat "$D/sshd.pid" 2>/dev/null || echo 0)") in $SSHD_PATTERN) return 0 ;; esac; return 1; }

start_sshd() {
  local listen=(-o "ListenAddress=127.0.0.1:$SSHD_PORT") lan_addr=
  if [ "$LAN" = 1 ]; then
    lan_addr=$(ipconfig getifaddr en0 || true)
    [ -n "$lan_addr" ] || die "--lan: en0 has no address"
    listen+=(-o "ListenAddress=$lan_addr:$SSHD_PORT")
  fi
  [ -f "$D/hostkey" ] || ssh-keygen -q -t ed25519 -N '' -C "iwez-$NAME-host" -f "$D/hostkey"
  touch "$D/authorized_keys"; chmod 600 "$D/authorized_keys"
  if sshd_running; then
    echo "throwaway.sh: sshd already running (pid $(cat "$D/sshd.pid")); leaving its listeners as they are"
  else
    rm -f "$D/sshd.pid"
    nohup /usr/sbin/sshd -D -e -f /dev/null "${listen[@]}" -h "$D/hostkey" \
      -o PidFile="$D/sshd.pid" -o UsePAM=no -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
      -o StrictModes=no -o AuthorizedKeysFile="$D/authorized_keys" -o AllowStreamLocalForwarding=yes \
      -o ClientAliveInterval=30 -o ClientAliveCountMax=2 -o LogLevel=DEBUG1 >"$D/sshd.log" 2>&1 </dev/null &
    for _ in $(seq 50); do sshd_running && break; sleep 0.1; done
    sshd_running || { tail -5 "$D/sshd.log" >&2; die "sshd did not start (log: $D/sshd.log)"; }
  fi
  echo "sshd pid $(cat "$D/sshd.pid"): 127.0.0.1:$SSHD_PORT${lan_addr:+ $lan_addr:$SSHD_PORT}"
  echo "host-key $(ssh-keygen -lf "$D/hostkey.pub" | awk '{print $2}')"
}

stop_all() {
  stop_tree "$D/sshd.pid" "$SSHD_PATTERN"
  stop_tree "$D/mux.pid" "$MUX_PATTERN"
  stop_tree "$D/fake-codec.pid" "$FAKE_CODEC_PATTERN"
  sweep
}

case $CMD in
  up)
    if [ -e "$D" ] || [ -L "$D" ]; then check_dir; else mkdir -m 700 "$D"; check_dir; fi
    chmod 700 "$D"
    mkdir -p "$D/home" "$D/runtime"
    chmod 700 "$D/home" "$D/runtime"
    if mux_running; then echo "throwaway.sh: mux already running (pid $(cat "$D/mux.pid"))"; else start_mux; fi
    echo "socket $D/sock"
    echo "mux pid $(cat "$D/mux.pid")"
    [ -z "$SSHD_PORT" ] || start_sshd
    ensure_keys
    wz list
    ;;
  restart-mux)
    check_dir
    stop_tree "$D/mux.pid" "$MUX_PATTERN"
    start_mux
    echo "socket $D/sock"
    echo "mux pid $(cat "$D/mux.pid")"
    ensure_keys
    ;;
  down)
    if [ ! -e "$D" ] && [ ! -L "$D" ]; then echo "throwaway.sh: $D does not exist"; exit 0; fi
    check_dir
    stop_all
    rm -rf "$D"
    echo "throwaway.sh: $D stopped and removed"
    ;;
  status)
    if [ ! -e "$D" ] && [ ! -L "$D" ]; then echo "throwaway.sh: $D does not exist"; exit 1; fi
    check_dir
    if mux_running; then echo "mux pid $(cat "$D/mux.pid") socket $D/sock"; wz list; else echo "mux: not running"; fi
    if sshd_running; then
      echo "sshd pid $(cat "$D/sshd.pid") host-key $(ssh-keygen -lf "$D/hostkey.pub" | awk '{print $2}')"
      /bin/ps -o args= -p "$(cat "$D/sshd.pid")" | tr ' ' '\n' | awk '/^ListenAddress=/ { sub(/^ListenAddress=/, ""); print "sshd listen " $0 }'
    else
      echo "sshd: not running"
    fi
    case $(args_of "$(cat "$D/fake-codec.pid" 2>/dev/null || echo 0)") in
      $FAKE_CODEC_PATTERN) echo "fake-codec pid $(cat "$D/fake-codec.pid") socket $D/fake-codec.sock" ;;
      *) echo "fake-codec: not running" ;;
    esac
    ;;
  add-key)
    check_dir
    LINE=$(printf '%s' "$KEY_LINE" | tr -d '\r\n')
    case $LINE in ssh-*|ecdsa-sha2-*|sk-*) ;; *) die "not an authorized_keys line: '${LINE:0:40}'" ;; esac
    BLOB=$(awk '{print $2}' <<<"$LINE")
    [ -n "$BLOB" ] || die "the key line has no key blob"
    touch "$D/authorized_keys"; chmod 600 "$D/authorized_keys"
    if awk -v b="$BLOB" '$2 == b { f = 1 } END { exit !f }' "$D/authorized_keys"; then
      echo "throwaway.sh: already authorized: ${LINE:0:40}…"
    else
      printf '%s\n' "$LINE" >>"$D/authorized_keys"
      echo "throwaway.sh: authorized: ${LINE:0:40}…"
    fi
    ;;
  fake-codec)
    check_dir
    BIN=${IWEZ_MUX_HOST:-${CARGO_TARGET_DIR:-$ROOT/target}/debug/iwez-mux-host}
    case $BIN in /*) ;; *) die "IWEZ_MUX_HOST must be an absolute path" ;; esac
    [ -x "$BIN" ] || die "$BIN is missing; build it first: lockf -k -t 7200 /tmp/iwez-build.lock env CARGO_BUILD_JOBS=2 NUM_JOBS=2 MAKEFLAGS=-j2 cargo build -p iwez-mux-host"
    stop_tree "$D/fake-codec.pid" "$FAKE_CODEC_PATTERN"
    nohup "$BIN" --serve-fake-codec "$FAKE_CODEC" --socket "$D/fake-codec.sock" >>"$D/fake-codec.log" 2>&1 </dev/null &
    echo $! >"$D/fake-codec.pid"
    for _ in $(seq 50); do [ -S "$D/fake-codec.sock" ] && break; sleep 0.1; done
    # shellcheck disable=SC2254
    case $(args_of "$(cat "$D/fake-codec.pid")") in
      $FAKE_CODEC_PATTERN) [ -S "$D/fake-codec.sock" ] || { stop_tree "$D/fake-codec.pid" "$FAKE_CODEC_PATTERN"; die "no socket (log: $D/fake-codec.log)"; } ;;
      *) tail -3 "$D/fake-codec.log" >&2; rm -f "$D/fake-codec.pid"; die "the fake codec server did not start (log: $D/fake-codec.log)" ;;
    esac
    echo "fake-codec socket $D/fake-codec.sock codec $FAKE_CODEC pid $(cat "$D/fake-codec.pid")"
    ;;
  keys)
    check_dir
    mux_running || die "the mux is not running"
    P_KEYS=$(spawn_keys "$WORKSPACE")
    echo "PANE_KEYS=$P_KEYS"
    ;;
  get-text)
    check_dir
    if [ -n "$START_LINE" ]; then wz get-text --pane-id "$PANE" --start-line "$START_LINE"; else wz get-text --pane-id "$PANE"; fi
    ;;
  query)
    check_dir
    if [ "$QUERY" = final ]; then
      query_pair final
    else
      END=$((SECONDS + QUERY_SECS))
      while [ $SECONDS -lt $END ]; do query_pair sample; sleep 0.5; done
    fi
    ;;
  *) usage ;;
esac
