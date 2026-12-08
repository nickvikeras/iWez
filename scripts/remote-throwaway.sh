#!/bin/bash
# Throwaway WezTerm mux and user sshd ON a remote Linux host, driven from this Mac over `ssh
# $REMOTE` (required: the host's ssh name; default $IWEZ_REMOTE_SSH, else $IWEZ_REMOTE_HOST, each also read
# from local.env (scripts/local-env.sh) when unset), for device runs that reach the
# throwaway over Tailscale (<host>.<tailnet>.ts.net:PORT) instead of the Mac's LAN (DESIGN §9
# "Throwaway-server safety", §10.2).
#
# usage: scripts/remote-throwaway.sh up       [--name NAME] [--port PORT] [--keys] [--workspace WS]
#        scripts/remote-throwaway.sh status   [--name NAME]
#        scripts/remote-throwaway.sh down     [--name NAME]
#        scripts/remote-throwaway.sh add-key  [--name NAME] '<authorized_keys line>'
#        scripts/remote-throwaway.sh signal   [--name NAME] STEP...
#        scripts/remote-throwaway.sh keys     [--name NAME] [--workspace WS]
#        scripts/remote-throwaway.sh spawn    [--name NAME] [--cols C --rows R] [--workspace WS | --window-id ID] [-- PROG ARGS...]
#        scripts/remote-throwaway.sh get-text [--name NAME] --pane P [--start-line N]
#        scripts/remote-throwaway.sh query    [--name NAME] list|clients|final|sample SECS
#
# Everything lives in the 0700 directory D=/tmp/iwez-NAME on that host (NAME defaults to m0dev).
#   up       copies fixtures/wezterm.lua and fixtures/*.pl to $D and starts
#              env -u WEZTERM_UNIX_SOCKET HOME=$D/home XDG_RUNTIME_DIR=$D/runtime \
#                /usr/bin/wezterm-mux-server --config-file $D/wezterm.lua      (socket $D/sock)
#            filled with the fixture workspaces of scripts/throwaway.sh plus a signals pane:
#              default   the server's first pane (idle bash)            PANE_DEFAULT
#              iWez      master: untitled, cwd $D/work/iWez/master       PANE_IWEZ_MASTER
#                        relay:  titled, split: agent | busy output      PANE_RELAY_AGENT, PANE_RELAY_BUSY
#                        status: titled, spinner-only title writer       PANE_STATUS_SPINNER
#                        signals: titled, signals.pl --inbox $D/signals  PANE_SIGNALS
#              notes     master: untitled, cwd $D/work/notes/master      PANE_NOTES_MASTER
#            and a user sshd on PORT (default 2253) on all addresses: its own ed25519 host key,
#            AuthorizedKeysFile $D/authorized_keys, streamlocal forwarding allowed,
#            ClientAlive 30/2, no PAM. Idempotent: a running mux and sshd are kept.
#            Output lines: `socket $D/sock`, `mux pid N`, `PANE_<X>=<id>` (also in $D/panes.env),
#            `sshd pid N port PORT`, `host-key SHA256:…`, `listening <addr>:PORT`.
#   status   the same lines for what is running (exit 1 if $D does not exist).
#   down     stops only processes proven to belong to this throwaway (pidfile plus /proc cmdline
#            and start time, the trees under them, and any leftover process of this user whose
#            environment has HOME=$D/home or whose cmdline names $D/), then removes $D.
#   add-key  appends one authorized_keys line to $D/authorized_keys (idempotent).
#   signal   makes the signals pane write STEPs, in order (fixtures/signals.pl syntax: bell,
#            osc9:TEXT, osc777:TITLE:BODY, progress:set:N, progress:error:N,
#            progress:indeterminate, progress:clear, line:TEXT, sleep:SECS). Prints
#            `signal pane <PANE_SIGNALS> step <STEP>` per step once the pane has consumed it.
#   keys     spawns a keys pane: a new window in workspace WS (default "keys") running
#            fixtures/keys.pl with bracketed paste on (DECSET 2004 is written before keys.pl
#            starts, so the mux wraps pastes in ESC[200~ … ESC[201~), once keys.pl prints "keys
#            ready". Prints `PANE_KEYS=<id>`. `up --keys` adds one (PANE_KEYS, also in
#            $D/panes.env) unless panes.env already has one.
#   spawn    `wezterm cli spawn` on the throwaway: `--new-window --workspace WS` (default
#            "default"), or `--window-id ID` (a new tab in that window). PROG ARGS go verbatim;
#            without them the pane runs the config's default_prog. With --cols/--rows the cli
#            reads a copy $D/wezterm-<C>x<R>.lua whose initial_cols/initial_rows are C and R (the
#            cli's config sizes a spawned window). Prints `spawned pane=<id> window=<id> tab=<id>`.
#   get-text `wezterm cli get-text --pane-id P` of the throwaway (from --start-line N when given;
#            -3500 reaches the whole scrollback).
#   query    read-only views of the throwaway: `list` and `clients` print `list --format json` and
#            `list-clients --format json`; `final` prints one line each, `final <unix_ms> list
#            <json>` and `final <unix_ms> clients <json>`; `sample SECS` prints such a pair,
#            tagged `sample`, every 0.5 s for SECS seconds (or until its output is closed).
# Every `wezterm cli` call uses --no-auto-start, --config-file $D/wezterm.lua (spawn --cols/--rows:
# its sized copy in $D) and WEZTERM_UNIX_SOCKET=$D/sock. Nothing here names or signals the real mux
# (/run/user/1000/wezterm/sock) or touches ~/.ssh on either host.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
FIX=$ROOT/fixtures
# shellcheck source=/dev/null
. "$ROOT/scripts/local-env.sh"
REMOTE=${REMOTE:-${IWEZ_REMOTE_SSH:-${IWEZ_REMOTE_HOST:-}}}

die() { echo "remote-throwaway: $*" >&2; exit 1; }
usage() { sed -n '/^# usage:/,/^#$/p' "$0" | sed -e '/^#$/d' -e 's/^# \{0,1\}//' >&2; exit 2; }

[ $# -ge 1 ] || usage
CMD=$1; shift
NAME=m0dev PORT=2253 ARGS=() KEYS=0 WORKSPACE= COLS= ROWS= WINDOW_ID= PANE= START_LINE= PROG=()
while [ $# -gt 0 ]; do
  case $1 in
    --name) [ $# -ge 2 ] || usage; NAME=$2; shift 2 ;;
    --port) [ $# -ge 2 ] || usage; PORT=$2; shift 2 ;;
    --keys) [ "$CMD" = up ] || usage; KEYS=1; shift ;;
    --workspace) [ $# -ge 2 ] || usage; WORKSPACE=$2; shift 2 ;;
    --cols) [ "$CMD" = spawn ] && [ $# -ge 2 ] || usage; COLS=$2; shift 2 ;;
    --rows) [ "$CMD" = spawn ] && [ $# -ge 2 ] || usage; ROWS=$2; shift 2 ;;
    --window-id) [ "$CMD" = spawn ] && [ $# -ge 2 ] || usage; WINDOW_ID=$2; shift 2 ;;
    --pane) [ "$CMD" = get-text ] && [ $# -ge 2 ] || usage; PANE=$2; shift 2 ;;
    --start-line) [ "$CMD" = get-text ] && [ $# -ge 2 ] || usage; START_LINE=$2; shift 2 ;;
    --) shift; if [ "$CMD" = spawn ]; then PROG=("$@"); else ARGS+=("$@"); fi; break ;;
    -*) usage ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
[[ $NAME =~ ^[A-Za-z0-9_-]+$ ]] || die "bad --name '$NAME' (want [A-Za-z0-9_-]+)"
[[ $PORT =~ ^[0-9]+$ && $PORT -ge 1024 && $PORT -le 65535 ]] || die "bad --port '$PORT' (want 1024-65535)"
[ -z "$WORKSPACE" ] || [[ $WORKSPACE =~ ^[A-Za-z0-9_.-]+$ ]] || die "bad --workspace '$WORKSPACE' (want [A-Za-z0-9_.-]+)"
[ -z "$COLS$ROWS" ] || [[ $COLS =~ ^[0-9]{1,3}$ && $ROWS =~ ^[0-9]{1,3}$ && $COLS -ge 2 && $ROWS -ge 2 ]] ||
  die "--cols and --rows go together, each 2-999 (got '$COLS' x '$ROWS')"
[ -z "$WINDOW_ID" ] || { [[ $WINDOW_ID =~ ^[0-9]+$ ]] && [ -z "$WORKSPACE" ]; } ||
  die "--window-id wants a window id and no --workspace (got '$WINDOW_ID')"
[ -z "$START_LINE" ] || [[ $START_LINE =~ ^-?[0-9]+$ ]] || die "bad --start-line '$START_LINE'"
QUERY= QUERY_SECS=0
case $CMD in
  up|status|down|keys|spawn) [ ${#ARGS[@]} -eq 0 ] || usage ;;
  add-key) [ ${#ARGS[@]} -eq 1 ] || usage ;;
  signal) [ ${#ARGS[@]} -ge 1 ] || usage ;;
  get-text) [ ${#ARGS[@]} -eq 0 ] && [[ $PANE =~ ^[0-9]+$ ]] || usage ;;
  query)
    case "${ARGS[*]:-}" in
      list | clients | final) QUERY=${ARGS[0]} ;;
      "sample "*) [ ${#ARGS[@]} -eq 2 ] && [[ ${ARGS[1]} =~ ^[0-9]{1,4}$ ]] || usage; QUERY=sample QUERY_SECS=${ARGS[1]} ;;
      *) usage ;;
    esac
    ;;
  *) usage ;;
esac
[ -n "$REMOTE" ] || die "set REMOTE (or IWEZ_REMOTE_SSH) to the ssh host of the remote throwaway machine (e.g. REMOTE=devhost)"

remote() { ssh -o BatchMode=yes -o ConnectTimeout=15 "$REMOTE" 'env -u BASH_ENV bash -s'; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
# embed NAME FILE: a remote command that recreates local FILE as $D/fixtures/NAME.
embed() { printf "printf '%%s' '%s' | base64 -d >\"\$D/fixtures/%s\"\n" "$(base64 <"$2" | tr -d '\n')" "$1"; }

# Remote prelude: paths, checks, process identity, the throwaway-only wezterm cli wrapper.
prelude() {
  printf 'NAME=%s\nPORT=%s\nKEYS=%s\nWORKSPACE=%s\n' "$NAME" "$PORT" "$KEYS" "$WORKSPACE"
  cat <<'EOF'
set -euo pipefail
D=/tmp/iwez-$NAME
WEZTERM=/usr/bin/wezterm
MUX=/usr/bin/wezterm-mux-server
PERL=/usr/bin/perl
die() { echo "remote-throwaway: $*" >&2; exit 1; }
exists() { [ -e "$D" ] || [ -L "$D" ]; }
# check_dir: $D is a real 0700 directory owned by this user.
check_dir() {
  [ ! -L "$D" ] && [ -d "$D" ] && [ -O "$D" ] && [ "$(stat -c %a "$D")" = 700 ] \
    || die "$D is not a 0700 directory owned by $(id -un) (or is a symlink); refusing"
}
wz() {
  env -u WEZTERM_UNIX_SOCKET -u XDG_CONFIG_HOME -u WEZTERM_CONFIG_FILE \
    WEZTERM_UNIX_SOCKET="$D/sock" HOME="$D/home" XDG_RUNTIME_DIR="$D/runtime" \
    "$WEZTERM" --config-file "$D/wezterm.lua" cli --no-auto-start "$@" </dev/null
}
cmdline() { tr '\0' ' ' </proc/"$1"/cmdline 2>/dev/null || true; }
# identity PID: its start time (clock ticks since boot), or nothing if it is gone.
identity() {
  local s
  s=$(cat /proc/"$1"/stat 2>/dev/null) || return 0
  s=${s##*) }
  # shellcheck disable=SC2086
  set -- $s
  echo "${20}"
}
# stop_pid PID IDENTITY: TERM, then KILL after 5 s, only while PID still has IDENTITY.
stop_pid() {
  local pid=$1 want=$2
  [ -n "$want" ] && [ "$(identity "$pid")" = "$want" ] || return 0
  kill "$pid" 2>/dev/null || return 0
  for _ in $(seq 50); do [ "$(identity "$pid")" = "$want" ] || return 0; sleep 0.1; done
  kill -9 "$pid" 2>/dev/null || true
}
descendants() {
  local table queue=("$1") pid child
  table=$(ps -eo pid=,ppid=)
  while [ ${#queue[@]} -gt 0 ]; do
    pid=${queue[0]}; queue=("${queue[@]:1}")
    for child in $(awk -v p="$pid" '$2 == p { print $1 }' <<<"$table"); do echo "$child"; queue+=("$child"); done
  done
}
# stop_tree PID: stops PID and every process that was below it.
stop_tree() {
  local pid=$1 kids=() ids=() k i
  while read -r k; do [ -n "$k" ] && { kids+=("$k"); ids+=("$(identity "$k")"); }; done < <(descendants "$pid")
  stop_pid "$pid" "$(identity "$pid")"
  for i in "${!kids[@]}"; do stop_pid "${kids[$i]}" "${ids[$i]}"; done
}
# mux_pid: the pid in mux.pid iff it is /usr/bin/wezterm-mux-server with the throwaway config.
mux_pid() {
  local p
  p=$(cat "$D/mux.pid" 2>/dev/null) || return 1
  [[ $p =~ ^[0-9]+$ ]] || return 1
  case "$(cmdline "$p")" in "$MUX --config-file $D/wezterm.lua "*) echo "$p" ;; *) return 1 ;; esac
}
# sshd_pid: the listener in sshd.pid iff its proctitle is this throwaway's sshd; prints "PID PORT".
sshd_pid() {
  local p c
  p=$(cat "$D/sshd.pid" 2>/dev/null) || return 1
  [[ $p =~ ^[0-9]+$ ]] || return 1
  c=$(cmdline "$p")
  [[ $c =~ /usr/sbin/sshd\ -D\ -e\ -f\ /dev/null\ -p\ ([0-9]+)\ -h\ $D/hostkey\  ]] || return 1
  echo "$p ${BASH_REMATCH[1]}"
}
report() {
  local s
  if p=$(mux_pid); then echo "socket $D/sock"; echo "mux pid $p"; else echo "mux: not running"; fi
  [ -f "$D/panes.env" ] && cat "$D/panes.env"
  if s=$(sshd_pid); then
    set -- $s
    echo "sshd pid $1 port $2"
    ss -ltnH 2>/dev/null | awk -v p=":$2" 'substr($4, length($4) - length(p) + 1) == p { print "listening " $4 }'
  else
    echo "sshd: not running"
  fi
  [ -f "$D/hostkey.pub" ] && echo "host-key $(ssh-keygen -lf "$D/hostkey.pub" | awk '{print $2}')"
  return 0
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
EOF
}

up_prepare() {
  cat <<'EOF'
if exists; then check_dir; else mkdir -m 700 "$D"; check_dir; fi
mkdir -p "$D/home" "$D/runtime" "$D/fixtures" "$D/signals"
chmod 700 "$D/home" "$D/runtime"
EOF
}

up_main() {
  cat <<'EOF'
populate() {
  local first p_master p_relay p_busy p_status p_signals p_notes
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
  p_signals=$(wz spawn --pane-id "$p_master" -- "$PERL" "$D/fixtures/signals.pl" --inbox "$D/signals")
  wz set-tab-title --pane-id "$p_signals" signals
  p_notes=$(wz spawn --new-window --workspace notes --cwd "$D/work/notes/master")
  cat >"$D/panes.env" <<PANES
PANE_DEFAULT=$first
PANE_IWEZ_MASTER=$p_master
PANE_RELAY_AGENT=$p_relay
PANE_RELAY_BUSY=$p_busy
PANE_STATUS_SPINNER=$p_status
PANE_SIGNALS=$p_signals
PANE_NOTES_MASTER=$p_notes
PANES
}

# --- mux
if ! { mux_pid >/dev/null && wz list >/dev/null 2>&1; }; then
  if p=$(mux_pid); then stop_tree "$p"; fi
  rm -f "$D/sock" "$D/panes.env"
  cp "$D/fixtures/wezterm.lua" "$D/wezterm.lua"
  : >"$D/mux.log"
  env -u WEZTERM_UNIX_SOCKET -u XDG_CONFIG_HOME -u WEZTERM_CONFIG_FILE HOME="$D/home" XDG_RUNTIME_DIR="$D/runtime" \
    setsid nohup "$MUX" --config-file "$D/wezterm.lua" >>"$D/mux.log" 2>&1 </dev/null &
  echo $! >"$D/mux.pid"
  for _ in $(seq 100); do
    [ -S "$D/sock" ] && wz list >/dev/null 2>&1 && break
    grep -qi configuration "$D/mux.log" && break
    sleep 0.1
  done
  if ! { mux_pid >/dev/null && wz list >/dev/null 2>&1; } || grep -qi configuration "$D/mux.log"; then
    if p=$(mux_pid); then stop_tree "$p"; fi
    tail -5 "$D/mux.log" >&2
    die "the mux did not come up with $D/wezterm.lua (log: $D/mux.log); stopped it"
  fi
  populate
fi
if [ "$KEYS" = 1 ] && ! grep -q '^PANE_KEYS=' "$D/panes.env" 2>/dev/null; then
  p_keys=$(spawn_keys "${WORKSPACE:-keys}")
  echo "PANE_KEYS=$p_keys" >>"$D/panes.env"
fi

# --- sshd
[ -f "$D/hostkey" ] || ssh-keygen -q -t ed25519 -N '' -C "iwez-$NAME-remote-host" -f "$D/hostkey" </dev/null
touch "$D/authorized_keys" && chmod 600 "$D/authorized_keys"
if s=$(sshd_pid); then
  set -- $s
  if [ "$2" != "$PORT" ]; then stop_tree "$1"; rm -f "$D/sshd.pid"; fi
fi
if ! sshd_pid >/dev/null; then
  rm -f "$D/sshd.pid"
  setsid nohup /usr/sbin/sshd -D -e -f /dev/null -p "$PORT" -h "$D/hostkey" \
    -o PidFile="$D/sshd.pid" -o UsePAM=no -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
    -o StrictModes=no -o AuthorizedKeysFile="$D/authorized_keys" -o AllowStreamLocalForwarding=yes \
    -o ClientAliveInterval=30 -o ClientAliveCountMax=2 -o LogLevel=VERBOSE >"$D/sshd.log" 2>&1 </dev/null &
  for _ in $(seq 50); do sshd_pid >/dev/null && break; sleep 0.1; done
  sshd_pid >/dev/null || { tail -5 "$D/sshd.log" >&2; die "sshd did not start (log: $D/sshd.log)"; }
fi
report
wz list
EOF
}

status_main() {
  cat <<'EOF'
exists || { echo "remote-throwaway: $D does not exist"; exit 1; }
check_dir
report
wz list 2>/dev/null || echo "mux: $D/sock does not answer"
EOF
}

down_main() {
  cat <<'EOF'
exists || { echo "remote-throwaway: $D does not exist"; exit 0; }
check_dir
if s=$(sshd_pid); then set -- $s; stop_tree "$1"; echo "stopped sshd pid $1"; fi
if p=$(mux_pid); then stop_tree "$p"; echo "stopped mux pid $p"; fi
# Leftovers: this user's processes that carry the throwaway HOME or name a path inside $D.
for proc in /proc/[0-9]*; do
  p=${proc#/proc/}
  [ "$p" = $$ ] || [ "$p" = "$PPID" ] || [ "$p" = "$BASHPID" ] && continue
  [ -O "$proc" ] || continue
  if grep -qzx "HOME=$D/home" "$proc/environ" 2>/dev/null || [[ "$(cmdline "$p")" == *"$D/"* ]]; then
    echo "stopped leftover pid $p: $(cmdline "$p")"
    stop_pid "$p" "$(identity "$p")"
  fi
done
rm -rf "$D"
echo "remote-throwaway: $D stopped and removed"
EOF
}

add_key_main() {
  cat <<'EOF'
exists || die "$D does not exist; run up first"
check_dir
LINE=$(printf '%s' "$KEY_B64" | base64 -d)
BLOB=$(awk '{print $2}' <<<"$LINE")
touch "$D/authorized_keys" && chmod 600 "$D/authorized_keys"
if awk -v b="$BLOB" '$2 == b { f = 1 } END { exit !f }' "$D/authorized_keys"; then
  echo "remote-throwaway: already authorized: ${LINE:0:40}…"
else
  printf '%s\n' "$LINE" >>"$D/authorized_keys"
  echo "remote-throwaway: authorized: ${LINE:0:40}…"
fi
EOF
}

signal_main() {
  cat <<'EOF'
exists || die "$D does not exist; run up first"
check_dir
PANE_SIGNALS=$(awk -F= '$1 == "PANE_SIGNALS" { print $2 }' "$D/panes.env" 2>/dev/null)
[ -n "$PANE_SIGNALS" ] || die "no PANE_SIGNALS in $D/panes.env"
running=0
for proc in /proc/[0-9]*; do
  [ -O "$proc" ] || continue
  [[ "$(cmdline "${proc#/proc/}")" == *"$D/fixtures/signals.pl --inbox $D/signals "* ]] && { running=1; break; }
done
[ $running = 1 ] || die "the signals pane is not running (restart with down + up)"
seq=0
for b64 in $STEPS_B64; do
  step=$(printf '%s' "$b64" | base64 -d)
  seq=$((seq + 1))
  name=$(date +%s%N)-$seq
  printf '%s\n' "$step" >"$D/signals/.$name"
  mv "$D/signals/.$name" "$D/signals/$name"
  for _ in $(seq 100); do [ -e "$D/signals/$name" ] || break; sleep 0.05; done
  [ ! -e "$D/signals/$name.rejected" ] || die "the signals pane rejected step: $step"
  [ ! -e "$D/signals/$name" ] || die "the signals pane did not take step within 5 s: $step"
  echo "signal pane $PANE_SIGNALS step $step"
done
EOF
}

keys_main() {
  cat <<'EOF'
exists || die "$D does not exist; run up first"
check_dir
mux_pid >/dev/null || die "the mux is not running"
p_keys=$(spawn_keys "${WORKSPACE:-keys}")
echo "PANE_KEYS=$p_keys"
EOF
}

spawn_main() {
  cat <<'EOF'
exists || die "$D does not exist; run up first"
check_dir
mux_pid >/dev/null || die "the mux is not running"
cfg=$D/wezterm.lua
if [ -n "$COLS" ]; then
  cfg=$D/wezterm-${COLS}x${ROWS}.lua
  sed -e "s/^  initial_cols = [0-9]*,\$/  initial_cols = $COLS,/" -e "s/^  initial_rows = [0-9]*,\$/  initial_rows = $ROWS,/" \
    "$D/wezterm.lua" >"$cfg"
  grep -qx "  initial_cols = $COLS," "$cfg" && grep -qx "  initial_rows = $ROWS," "$cfg" ||
    die "$cfg does not set initial_cols $COLS and initial_rows $ROWS"
fi
wz_cfg() {
  env -u WEZTERM_UNIX_SOCKET -u XDG_CONFIG_HOME -u WEZTERM_CONFIG_FILE \
    WEZTERM_UNIX_SOCKET="$D/sock" HOME="$D/home" XDG_RUNTIME_DIR="$D/runtime" \
    "$WEZTERM" --config-file "$cfg" cli --no-auto-start "$@" </dev/null
}
prog=()
for b in $PROG_B64; do
  a=$(printf '%s' "$b" | base64 -d; echo .)
  a=${a%.}
  prog+=("${a#x}")
done
if [ -n "$WINDOW_ID" ]; then where=(--window-id "$WINDOW_ID"); else where=(--new-window --workspace "${WORKSPACE:-default}"); fi
if [ ${#prog[@]} -gt 0 ]; then pane=$(wz_cfg spawn "${where[@]}" -- "${prog[@]}"); else pane=$(wz_cfg spawn "${where[@]}"); fi
[[ $pane =~ ^[0-9]+$ ]] || die "wezterm cli spawn printed no pane id"
wz list --format json | PANE=$pane "$PERL" -MJSON::PP -e '
  my $l = decode_json(join "", <STDIN>);
  for (@$l) { if ($_->{pane_id} == $ENV{PANE}) { print "spawned pane=$_->{pane_id} window=$_->{window_id} tab=$_->{tab_id}\n"; exit 0 } }
  die "pane $ENV{PANE} is not in wezterm cli list\n"'
EOF
}

get_text_main() {
  cat <<'EOF'
exists || die "$D does not exist; run up first"
check_dir
if [ -n "$START_LINE" ]; then wz get-text --pane-id "$PANE" --start-line "$START_LINE"; else wz get-text --pane-id "$PANE"; fi
EOF
}

query_main() {
  cat <<'EOF'
exists || die "$D does not exist; run up first"
check_dir
oneline() { "$PERL" -MJSON::PP -e 'local $/; print JSON::PP->new->canonical->encode(decode_json(<STDIN>))'; }
# pair TAG: one `TAG <unix_ms> list <json>` and one `TAG <unix_ms> clients <json>` line ("null"
# when the cli fails)
pair() {
  local ms list clients
  ms=$(date +%s%3N)
  list=$(wz list --format json 2>/dev/null | oneline 2>/dev/null) || list=null
  clients=$(wz list-clients --format json 2>/dev/null | oneline 2>/dev/null) || clients=null
  printf '%s %s list %s\n%s %s clients %s\n' "$1" "$ms" "$list" "$1" "$ms" "$clients"
}
case $QUERY in
  list) wz list --format json ;;
  clients) wz list-clients --format json ;;
  final) pair final ;;
  sample)
    end=$((SECONDS + QUERY_SECS))
    while [ $SECONDS -lt $end ]; do pair sample; sleep 0.5; done
    ;;
esac
EOF
}

STEP_RE='^(bell|progress:(set|error):[0-9]{1,3}|progress:(indeterminate|clear)|osc9:[^[:cntrl:]]*|osc777:[^:[:cntrl:]]*:[^[:cntrl:]]*|line:[^[:cntrl:]]*|sleep:[0-9]+(\.[0-9]+)?)$'

case $CMD in
  up)
    {
      prelude
      up_prepare
      embed wezterm.lua "$FIX/wezterm.lua"
      for f in "$FIX"/*.pl; do embed "$(basename "$f")" "$f"; done
      up_main
    } | remote
    ;;
  status) { prelude; status_main; } | remote ;;
  down) { prelude; down_main; } | remote ;;
  add-key)
    LINE=$(printf '%s' "${ARGS[0]}" | tr -d '\r\n')
    case $LINE in ssh-*|ecdsa-sha2-*|sk-*) ;; *) die "not an authorized_keys line: '${LINE:0:40}'" ;; esac
    [ -n "$(awk '{print $2}' <<<"$LINE")" ] || die "the key line has no key blob"
    { prelude; printf "KEY_B64='%s'\n" "$(b64 "$LINE")"; add_key_main; } | remote
    ;;
  signal)
    STEPS_B64=
    for step in "${ARGS[@]}"; do
      [[ $step =~ $STEP_RE ]] || die "bad step '$step' (see fixtures/signals.pl)"
      STEPS_B64+=" $(b64 "$step")"
    done
    { prelude; printf "STEPS_B64='%s'\n" "$STEPS_B64"; signal_main; } | remote
    ;;
  keys) { prelude; keys_main; } | remote ;;
  spawn)
    PROG_B64=
    for a in ${PROG[@]+"${PROG[@]}"}; do PROG_B64+=" $(b64 "x$a")"; done
    {
      prelude
      printf "COLS='%s'\nROWS='%s'\nWINDOW_ID='%s'\nPROG_B64='%s'\n" "$COLS" "$ROWS" "$WINDOW_ID" "$PROG_B64"
      spawn_main
    } | remote
    ;;
  get-text) { prelude; printf "PANE='%s'\nSTART_LINE='%s'\n" "$PANE" "$START_LINE"; get_text_main; } | remote ;;
  query) { prelude; printf "QUERY='%s'\nQUERY_SECS='%s'\n" "$QUERY" "$QUERY_SECS"; query_main; } | remote ;;
esac
