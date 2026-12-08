#!/bin/bash
# usage: scripts/m2-fixtures.sh text|ui-text
#        scripts/m2-fixtures.sh split-script
#        scripts/m2-fixtures.sh spawn|m3-split --name NAME [--where mac|remote]
# The M2 and M3 exercises' fixture panes (DESIGN §10.5, §10.6, §12.1), for scripts/sim-session.sh
# --m2-only and --m3-only and scripts/device-session.sh m2 and m3, in a throwaway mux only:
#   text          prints the text pane's lines, one per line (UTF-8), in the order the pane shows
#                 them: a title, a row with the word the long-press selects alone between blanks,
#                 a 327-column logical line without blanks (an 80-column pane wraps it over five
#                 rows) and a line of wide characters and emoji. The app's M2ExercisePlan.textLines
#                 must equal this output (IWezUI's ExerciseTests checks it).
#   ui-text       the UI tests' text pane (ios/UITests/M2UITests.swift, M2Fixture): 30 rows of
#                 "m2word m2word m2word m2word m2word", then the same long line and wide line.
#   split-script  prints a /bin/sh script for `sh -c SCRIPT sh WEZTERM SOCKET CONFIG`: run as a
#                 pane's program it splits its own pane ($WEZTERM_PANE) right, splits the new pane
#                 down, through `WEZTERM --config-file CONFIG cli --no-auto-start` with
#                 WEZTERM_UNIX_SOCKET=SOCKET (only a /tmp/iwez-*/sock), and then idles: a three-pane
#                 tab whose panes print "m2 split a|b|c".
#   spawn         fills the running throwaway /tmp/iwez-NAME (on this Mac, scripts/throwaway.sh; or
#                 on the remote host, scripts/remote-throwaway.sh with REMOTE as its ssh host) with workspace
#                 "m2": a keys pane (`keys --workspace m2`, fixtures/keys.pl with bracketed paste on);
#                 in its window a tab running the split script and a tab running fixtures/mouse.pl
#                 after 120 lines of "m2 mouse <n>" (scrollback the wheel step scrolls locally);
#                 and a new 80x40 window with the text pane. Waits (at most 20 s) until the split
#                 tab has three panes, the mouse pane printed "mouse ready", and the text pane is 80
#                 columns and shows the word. Prints `M2_KEYS=<id>`, `M2_SPLIT=<id>` (the split
#                 tab's first pane), `M2_MOUSE=<id>` and `M2_TEXT=<id>`; exit 1 when a pane is
#                 missing or never got ready.
#   m3-split      the M3 exercise's fixture (resize to phone, DESIGN §10.6): in the same running
#                 throwaway, a new window in workspace "m3" whose pane Q runs a script that splits
#                 Q right (`split-pane --pane-id Q --right`, through the cli as split-script does),
#                 so the new right pane P is the tab's active pane; Q prints "m3 other pane", P
#                 "m3 phone pane", and both idle. Waits (at most 20 s) until Q's tab has exactly
#                 these two panes, P right of Q and active, and P shows its line. Prints
#                 `M3_PANE=<P>` and `M3_OTHER=<Q>`; exit 1 when a pane is missing or never got ready.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
usage() { sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die() { echo "m2-fixtures: $*" >&2; exit 1; }

LONG_LINE=m2-long:
for ((i = 1; i <= 80; i++)); do
  [ "$i" = 1 ] || LONG_LINE+=.
  LONG_LINE+=$(printf '%03d' "$i")
done
WIDE_LINE="m2-wide:漢字かなカナ😀🍣"

text_lines() {
  printf '%s\n' "m2 text fixture" "select m2word here" "$LONG_LINE" "$WIDE_LINE"
}

ui_text_lines() {
  local i
  for ((i = 0; i < 30; i++)); do echo "m2word m2word m2word m2word m2word"; done
  printf '%s\n' "$LONG_LINE" "$WIDE_LINE"
}

split_script() {
  cat <<'EOF'
w=$1 s=$2 c=$3
case $s in /tmp/iwez-?*/sock) ;; *) echo "m2 split: $s is not a throwaway socket" >&2; exec sleep 86400 ;; esac
cli() { WEZTERM_UNIX_SOCKET="$s" "$w" --config-file "$c" cli --no-auto-start "$@"; }
b=$(cli split-pane --pane-id "$WEZTERM_PANE" --right -- /bin/sh -c 'echo m2 split b; exec sleep 86400') &&
  cli split-pane --pane-id "$b" --bottom -- /bin/sh -c 'echo m2 split c; exec sleep 86400' >/dev/null
echo m2 split a
exec sleep 86400
EOF
}

# m3_split_script: the /bin/sh script m3-split runs as Q's program (`sh -c SCRIPT sh WEZTERM SOCKET
# CONFIG`): it splits its own pane right; the new pane P becomes the tab's active pane.
m3_split_script() {
  cat <<'EOF'
w=$1 s=$2 c=$3
case $s in /tmp/iwez-?*/sock) ;; *) echo "m3 split: $s is not a throwaway socket" >&2; exec sleep 86400 ;; esac
WEZTERM_UNIX_SOCKET="$s" "$w" --config-file "$c" cli --no-auto-start split-pane --pane-id "$WEZTERM_PANE" --right -- \
  /bin/sh -c 'echo m3 phone pane; exec sleep 86400' >/dev/null
echo m3 other pane
exec sleep 86400
EOF
}

CMD=${1:-}
[ $# -ge 1 ] && shift
case $CMD in
  text) [ $# = 0 ] || usage; text_lines; exit 0 ;;
  ui-text) [ $# = 0 ] || usage; ui_text_lines; exit 0 ;;
  split-script) [ $# = 0 ] || usage; split_script; exit 0 ;;
  spawn | m3-split) ;;
  *) usage ;;
esac

NAME= WHERE=mac
while [ $# -gt 0 ]; do
  case $1 in
    --name) [ $# -ge 2 ] || usage; NAME=$2; shift 2 ;;
    --where) [ $# -ge 2 ] || usage; WHERE=$2; shift 2 ;;
    *) usage ;;
  esac
done
[[ $NAME =~ ^[A-Za-z0-9_-]+$ ]] || usage
case $WHERE in mac | remote) ;; *) usage ;; esac
D=/tmp/iwez-$NAME

if [ "$WHERE" = mac ]; then
  WEZTERM=/opt/homebrew/bin/wezterm
  [ -S "$D/sock" ] || die "$D/sock is not a socket: start the throwaway first"
  # wz CONFIG ARGS…: `wezterm cli --no-auto-start` on the throwaway with CONFIG
  wz() {
    local cfg=$1
    shift
    env -u WEZTERM_UNIX_SOCKET -u WEZTERM_CONFIG_FILE WEZTERM_UNIX_SOCKET="$D/sock" HOME="$D/home" \
      XDG_RUNTIME_DIR="$D/runtime" "$WEZTERM" --config-file "$cfg" cli --no-auto-start "$@" </dev/null
  }
  keys() { "$ROOT/scripts/throwaway.sh" keys --name "$NAME" --workspace m2 | sed -n 's/^PANE_KEYS=//p'; }
  list() { wz "$D/wezterm.lua" list --format json; }
  text_of() { wz "$D/wezterm.lua" get-text --pane-id "$1"; }
  # spawn_pane [--size CxR] (--workspace WS | --window-id ID) -- PROG…: prints the new pane id
  spawn_pane() {
    local cfg=$D/wezterm.lua where=()
    if [ "$1" = --size ]; then
      cfg=$D/wezterm-$2.lua
      sed -e "s/^  initial_cols = [0-9]*,\$/  initial_cols = ${2%x*},/" -e "s/^  initial_rows = [0-9]*,\$/  initial_rows = ${2#*x},/" \
        "$D/wezterm.lua" >"$cfg"
      shift 2
    fi
    case $1 in --workspace) where=(--new-window --workspace "$2") ;; --window-id) where=(--window-id "$2") ;; esac
    shift 2
    [ "$1" = -- ] && shift
    wz "$cfg" spawn "${where[@]}" -- "$@"
  }
else
  WEZTERM=/usr/bin/wezterm
  ta() {
    local cmd=$1
    shift
    "$ROOT/scripts/remote-throwaway.sh" "$cmd" --name "$NAME" "$@"
  }
  keys() { ta keys --workspace m2 | sed -n 's/^PANE_KEYS=//p'; }
  list() { ta query list; }
  text_of() { ta get-text --pane "$1"; }
  spawn_pane() {
    local size=()
    if [ "$1" = --size ]; then size=(--cols "${2%x*}" --rows "${2#*x}"); shift 2; fi
    ta spawn ${size[@]+"${size[@]}"} "$@" | sed -n 's/^spawned pane=\([0-9]*\) .*/\1/p'
  }
fi

if [ "$CMD" = m3-split ]; then
  OTHER=$(spawn_pane --workspace m3 -- /bin/sh -c "$(m3_split_script)" sh "$WEZTERM" "$D/sock" "$D/wezterm.lua")
  [[ $OTHER =~ ^[0-9]+$ ]] || die "spawning the m3 window failed: '$OTHER'"
  # m3_pane: P, once Q's tab has exactly two panes and the other one is right of Q and active
  m3_pane() {
    list | OTHER=$OTHER /usr/bin/perl -MJSON::PP -e '
      my @l = @{ decode_json(join "", <STDIN>) };
      my ($q) = grep { $_->{pane_id} == $ENV{OTHER} } @l or exit 1;
      my @tab = grep { $_->{tab_id} == $q->{tab_id} } @l;
      my ($p) = grep { $_->{pane_id} != $q->{pane_id} } @tab;
      exit 1 unless @tab == 2 && $p->{is_active} && !$q->{is_active} && $p->{left_col} > $q->{left_col};
      print $p->{pane_id}'
  }
  for ((i = 0; i < 40; i++)); do
    if PANE=$(m3_pane 2>/dev/null) && [[ $(text_of "$PANE" 2>/dev/null) == *'m3 phone pane'* ]]; then
      printf 'M3_PANE=%s\nM3_OTHER=%s\n' "$PANE" "$OTHER"
      exit 0
    fi
    sleep 0.5
  done
  die "the m3 split never got ready (other $OTHER, pane ${PANE:-none}): want two panes in its tab, the right one active"
fi

KEYS=$(keys) || die "the keys pane did not come up"
[[ $KEYS =~ ^[0-9]+$ ]] || die "no keys pane id"
WINDOW=$(list | PANE=$KEYS /usr/bin/perl -MJSON::PP -e '
  for (@{ decode_json(join "", <STDIN>) }) { if ($_->{pane_id} == $ENV{PANE}) { print $_->{window_id}; exit 0 } }')
[[ $WINDOW =~ ^[0-9]+$ ]] || die "the keys pane $KEYS is not in the list"
SPLIT=$(spawn_pane --window-id "$WINDOW" -- /bin/sh -c "$(split_script)" sh "$WEZTERM" "$D/sock" "$D/wezterm.lua")
MOUSE=$(spawn_pane --window-id "$WINDOW" -- /bin/sh -c \
  'i=1; while [ "$i" -le 120 ]; do echo "m2 mouse $i"; i=$((i + 1)); done; exec /usr/bin/perl "$1"' sh "$D/fixtures/mouse.pl")
LINES=()
while IFS= read -r line; do LINES+=("$line"); done < <(text_lines)
TEXT=$(spawn_pane --size 80x40 --workspace m2 -- /bin/sh -c 'printf "%s\n" "$@"; exec sleep 86400' sh "${LINES[@]}")
[[ $SPLIT =~ ^[0-9]+$ && $MOUSE =~ ^[0-9]+$ && $TEXT =~ ^[0-9]+$ ]] ||
  die "spawning failed: split='$SPLIT' mouse='$MOUSE' text='$TEXT'"

# ready: three panes in the split tab, the text pane 80 columns wide and showing the word, and the
# mouse pane's modes on
ready() {
  list | SPLIT=$SPLIT TEXT=$TEXT /usr/bin/perl -MJSON::PP -e '
    my (%n, $tab, $cols);
    for (@{ decode_json(join "", <STDIN>) }) {
      $n{$_->{tab_id}}++;
      $tab = $_->{tab_id} if $_->{pane_id} == $ENV{SPLIT};
      $cols = $_->{size}{cols} if $_->{pane_id} == $ENV{TEXT};
    }
    exit !(defined $tab && $n{$tab} == 3 && defined $cols && $cols == 80)' || return 1
  [[ $(text_of "$MOUSE") == *'mouse ready'* ]] && [[ $(text_of "$TEXT") == *'select m2word here'* ]]
}
for ((i = 0; i < 40; i++)); do
  if ready 2>/dev/null; then
    printf 'M2_KEYS=%s\nM2_SPLIT=%s\nM2_MOUSE=%s\nM2_TEXT=%s\n' "$KEYS" "$SPLIT" "$MOUSE" "$TEXT"
    exit 0
  fi
  sleep 0.5
done
die "the m2 panes never got ready (keys $KEYS, split $SPLIT, mouse $MOUSE, text $TEXT)"
