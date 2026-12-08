#!/bin/bash
# usage: scripts/pdu-trace-check.sh [--expect FILE] <trace-file>...
# DESIGN §4.3 safety proof over PDU traces (iwez-mux-host --trace-pdus, the app's pdu_trace_path):
#   every PDU line is "<unix_ms> serial=<n> pdu=<Name> class=<read|input|action>", with a fifth
#   field "session=side" on the lines of the short-lived SetFocusedPane session (§4.3), or
#   "zoomed=true|false" on SetPaneZoomed lines (resize to phone, §10.6). Lines starting with "#"
#   are comments; "# session start …" lines are counted as sessions. A header containing " side="
#   (the side session writes "side=show-on-desktop") opens the side session; any other header, and
#   the start of each file, opens a main session.
# Default mode (browse-only; the check for traces against real muxes): every PDU line must be
#   exactly "<unix_ms> serial=<n> pdu=<Name> class=read", with <Name> one of the seven §4.3 read PDUs
#   (GetCodecVersion ListPanes GetLines GetPaneRenderChanges GetPaneRenderableDimensions
#   GetImageCell Ping) and
#   <n> >= 100 (§4.3, A9). Any input or action line, and any session=side line, is a violation.
# --expect FILE (typing and action sessions on throwaway muxes): FILE lists the expected non-read
#   PDUs in order, one "pdu=<Name> class=<input|action>[ session=side| zoomed=true| zoomed=false]"
#   per line (blank lines and lines starting with "#" are ignored; a SetPaneZoomed entry carries its
#   zoomed= field). Read lines are checked as above (serial >= 100 applies to every line), and:
#   (b) the trace's non-read lines, in order, equal FILE's list exactly;
#   (c) input PDUs are only SetClientId SendKeyDown SendPaste WriteToPane SendMouseEvent (wheel-only,
#       §7.3), with class=input; action PDUs are only SpawnV2 SplitPane KillPane TabTitleChanged
#       RenameWorkspace SetFocusedPane SetPaneZoomed Resize, with class=action;
#   (d) in each main session SetClientId is sent at most once, and (d') it is required: the first
#       input or action PDU of a main session is SetClientId;
#   (e) SetFocusedPane is only sent on session=side lines, and session=side lines are only
#       GetCodecVersion (read) and SetFocusedPane (action), so never SetClientId, SetPaneZoomed or
#       Resize;
#   (f) resize to phone (§10.6): every SetPaneZoomed line has zoomed=true or zoomed=false, and no
#       other line has a zoomed= field; in each main session every Resize comes after a
#       "SetPaneZoomed … zoomed=true" line that authorises it: each zoomed=true line authorises at
#       most one Resize, and a Resize or a zoomed=false line after it withdraws it.
# Prints one "pdu <Name> count=<n>" line per PDU name, up to 20 violations, a summary line and
# PASS or FAIL. Exit 0 iff there is at least one PDU line and no violation; 1 otherwise; 2 on
# usage, an unreadable file or a malformed FILE line.
set -euo pipefail
usage() { echo "usage: $0 [--expect FILE] <trace-file>..." >&2; exit 2; }
expect=
if [ "${1:-}" = --expect ]; then
  [ $# -ge 2 ] || usage
  expect=$2
  shift 2
  [ -r "$expect" ] || { echo "pdu-trace-check: cannot read $expect" >&2; exit 2; }
fi
[ $# -ge 1 ] || usage
for f in "$@"; do [ -r "$f" ] || { echo "pdu-trace-check: cannot read $f" >&2; exit 2; }; done
awk -v expect="$expect" '
BEGIN {
  split("GetCodecVersion ListPanes GetLines GetPaneRenderChanges GetPaneRenderableDimensions GetImageCell Ping", r, " ")
  for (i in r) allowed[r[i]] = 1
  split("SetClientId SendKeyDown SendPaste WriteToPane SendMouseEvent", r, " ")
  for (i in r) input_pdu[r[i]] = 1
  split("SpawnV2 SplitPane KillPane TabTitleChanged RenameWorkspace SetFocusedPane SetPaneZoomed Resize", r, " ")
  for (i in r) action_pdu[r[i]] = 1
  min_serial = -1
  if (expect != "") {
    while ((status = (getline entry < expect)) > 0) {
      expect_line++
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", entry)
      if (entry == "" || entry ~ /^#/) continue
      if (entry !~ /^pdu=[A-Za-z0-9]+[[:space:]]+class=(input|action)([[:space:]]+(session=side|zoomed=(true|false)))?$/) {
        printf "pdu-trace-check: %s:%d: not \"pdu=<Name> class=<input|action>[ session=side| zoomed=true| zoomed=false]\": %s\n", expect, expect_line, entry > "/dev/stderr"
        fatal = 1
        exit 2
      }
      n = split(entry, f, /[[:space:]]+/)
      expected[++n_expected] = f[1] " " f[2] (n == 3 ? " " f[3] : "")
    }
    if (status < 0) { printf "pdu-trace-check: cannot read %s\n", expect > "/dev/stderr"; fatal = 1; exit 2 }
  }
}
FNR == 1 { open_main_session() }
/^#/ {
  if ($0 ~ /^# session start/) {
    sessions++
    if ($0 ~ /[[:space:]]side=/) side_sessions++
    else open_main_session()
  }
  next
}
/^[[:space:]]*$/ { next }
{
  lines++
  if ((NF != 4 && NF != 5) || $1 !~ /^[0-9]+$/ || $2 !~ /^serial=[0-9]+$/ || $3 !~ /^pdu=[A-Za-z0-9]+$/ ||
      $4 !~ /^class=[a-z]+$/ || (NF == 5 && $5 != "session=side" && $5 !~ /^zoomed=(true|false)$/)) {
    bad(here(), "malformed", $0); next
  }
  serial = substr($2, 8) + 0; name = substr($3, 5); class = substr($4, 7)
  side = (NF == 5 && $5 == "session=side"); zoomed = (NF == 5 && !side) ? substr($5, 8) : ""
  count[name]++
  if (min_serial < 0 || serial < min_serial) min_serial = serial
  if (zoomed != "" && name != "SetPaneZoomed") { bad(here(), "zoomed= on a PDU other than SetPaneZoomed", $0); next }
  if (expect == "") {
    if (side) bad(here(), "session=side", $0)
    else if (class != "read") bad(here(), "class=" class, $0)
    else if (!(name in allowed)) bad(here(), "not a §4.3 read PDU", $0)
    else if (serial < 100) bad(here(), "serial below 100", $0)
    next
  }
  if (serial < 100) bad(here(), "serial below 100", $0)
  if (class == "read") {
    if (!(name in allowed)) bad(here(), "not a §4.3 read PDU", $0)
    else if (side && name != "GetCodecVersion") bad(here(), "the side session sends only GetCodecVersion and SetFocusedPane", $0)
    next
  }
  actual[++n_actual] = "pdu=" name " class=" class (side ? " session=side" : "") (zoomed != "" ? " zoomed=" zoomed : "")
  actual_at[n_actual] = here()
  if (class == "input") { if (!(name in input_pdu)) bad(here(), "not a §4.3 input PDU", $0) }
  else if (class == "action") { if (!(name in action_pdu)) bad(here(), "not a §4.3 action PDU", $0) }
  else { bad(here(), "class=" class, $0); next }
  if (name == "SetPaneZoomed" && zoomed == "") bad(here(), "SetPaneZoomed without zoomed=true|false", $0)
  if (side) {
    if (name == "SetClientId") bad(here(), "SetClientId on the side session", $0)
    else if (name != "SetFocusedPane") bad(here(), "the side session sends only GetCodecVersion and SetFocusedPane", $0)
    next
  }
  if (name == "SetFocusedPane") { bad(here(), "SetFocusedPane on the main session", $0); next }
  if (name == "SetPaneZoomed") zoom_authorises_resize = (zoomed == "true")
  if (name == "Resize") {
    if (!zoom_authorises_resize) bad(here(), "Resize without its own SetPaneZoomed zoomed=true before it in this main session", $0)
    zoom_authorises_resize = 0
  }
  if (name == "SetClientId") {
    if (client_id_sent) bad(here(), "second SetClientId in this main session", $0)
    client_id_sent = 1
  } else if (!client_id_sent && !missing_client_id_reported) {
    bad(here(), "input or action before SetClientId in this main session", $0)
    missing_client_id_reported = 1
  }
}
function open_main_session() { client_id_sent = 0; missing_client_id_reported = 0; zoom_authorises_resize = 0 }
function here() { return FILENAME ":" FNR }
function bad(where, why, text) {
  violations++
  if (violations <= 20) printf "violation %s (%s): %s\n", where, why, text
}
END {
  if (fatal) exit 2
  if (expect != "") {
    last = n_actual > n_expected ? n_actual : n_expected
    for (i = 1; i <= last; i++) {
      if (actual[i] == expected[i]) continue
      bad(i <= n_actual ? actual_at[i] : "end of trace",
          "non-read PDU #" i " expected " (i <= n_expected ? "\"" expected[i] "\"" : "nothing"),
          i <= n_actual ? actual[i] : "(missing)")
    }
  }
  n = sort_keys(count, keys)
  for (i = 1; i <= n; i++) printf "pdu %s count=%d\n", keys[i], count[keys[i]]
  if (expect == "") {
    printf "summary files=%d sessions=%d pdu_lines=%d min_serial=%s violations=%d\n", ARGC - 1, sessions, lines, (min_serial < 0 ? "-" : min_serial), violations
    if (lines == 0) { print "FAIL: no PDU lines"; exit 1 }
    if (violations > 0) { print "FAIL: the trace has PDUs outside the §4.3 read allowlist or malformed lines"; exit 1 }
    print "PASS: only §4.3 read PDUs, every serial >= 100"
    exit 0
  }
  printf "summary files=%d sessions=%d side_sessions=%d pdu_lines=%d non_read=%d expected=%d min_serial=%s violations=%d\n", ARGC - 1, sessions, side_sessions, lines, n_actual, n_expected, (min_serial < 0 ? "-" : min_serial), violations
  if (lines == 0) { print "FAIL: no PDU lines"; exit 1 }
  if (violations > 0) { print "FAIL: the trace breaks the §4.3 allowlist, the expected PDU list or the session rules"; exit 1 }
  print "PASS: §4.3 read PDUs plus exactly the expected input/action PDUs in order, SetClientId first and once per main session, SetFocusedPane only on the side session, each Resize after its own SetPaneZoomed zoomed=true, every serial >= 100"
}
# Insertion sort of the array keys (BSD awk has no asorti).
function sort_keys(a, out,    k, n, i, j, t) {
  n = 0
  for (k in a) out[++n] = k
  for (i = 2; i <= n; i++) { t = out[i]; for (j = i - 1; j >= 1 && out[j] > t; j--) out[j + 1] = out[j]; out[j + 1] = t }
  return n
}
' "$@"
