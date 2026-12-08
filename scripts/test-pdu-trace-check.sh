#!/bin/bash
# usage: scripts/test-pdu-trace-check.sh
# Self-test of scripts/pdu-trace-check.sh (DESIGN §4.3, §10.6, §12.1) on small fixture traces written
# to a private mktemp directory: the browse-only default mode, the --expect mode rules (b)-(f), and
# in both modes the read allowlist, serial >= 100, malformed PDU lines, a stray zoomed= field and a
# trace with no PDU lines.
# Prints one PASS/FAIL line per case and RESULT; exit 0 iff every case passed.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHECK=$ROOT/scripts/pdu-trace-check.sh
T=$(mktemp -d /tmp/pdu-trace-check-test.XXXXXX)
trap 'rm -rf "$T"' EXIT
failed=0

# case NAME WANT_EXIT WANT_TEXT CHECKER-ARGS…: WANT_TEXT, if not empty, must appear in the output.
case_() {
  local name=$1 want=$2 text=$3 out status
  shift 3
  out=$("$CHECK" "$@" 2>&1)
  status=$?
  if [ "$status" -ne "$want" ]; then
    echo "FAIL $name: exit $status, expected $want"
    printf '%s\n' "$out" | sed 's/^/    /'
    failed=1
  elif [ -n "$text" ] && ! printf '%s\n' "$out" | grep -qF -- "$text"; then
    echo "FAIL $name: output lacks \"$text\""
    printf '%s\n' "$out" | sed 's/^/    /'
    failed=1
  else
    echo "PASS $name"
  fi
}

cat >"$T/read-only.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=ListPanes class=read
1002 serial=102 pdu=GetPaneRenderChanges class=read
1003 serial=103 pdu=Ping class=read
EOF

cat >"$T/read-only-input.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=ListPanes class=read
1002 serial=102 pdu=SetClientId class=input
1003 serial=103 pdu=SendKeyDown class=input
EOF

cat >"$T/read-only-side.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=2 side=show-on-desktop
1001 serial=100 pdu=GetCodecVersion class=read session=side
EOF

# Two main sessions, each with its own SetClientId, and a side session interleaved with the first.
cat >"$T/typing.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=ListPanes class=read
1002 serial=102 pdu=SetClientId class=input
1003 serial=103 pdu=SendKeyDown class=input
1004 serial=104 pdu=SendPaste class=input
1005 serial=105 pdu=SpawnV2 class=action
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=2 side=show-on-desktop
1006 serial=100 pdu=GetCodecVersion class=read session=side
1007 serial=101 pdu=SetFocusedPane class=action session=side
1008 serial=106 pdu=ListPanes class=read
1009 serial=107 pdu=KillPane class=action
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=3
1010 serial=100 pdu=GetCodecVersion class=read
1011 serial=101 pdu=SetClientId class=input
1012 serial=102 pdu=WriteToPane class=input
1013 serial=103 pdu=SendMouseEvent class=input
EOF
cat >"$T/typing.expect" <<'EOF'
# the typing session's input and action PDUs, in order
pdu=SetClientId class=input
pdu=SendKeyDown class=input
pdu=SendPaste class=input
pdu=SpawnV2 class=action

pdu=SetFocusedPane class=action session=side
pdu=KillPane class=action
pdu=SetClientId class=input
pdu=WriteToPane class=input
pdu=SendMouseEvent class=input
EOF

cat >"$T/out-of-order.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SendPaste class=input
1003 serial=103 pdu=SendKeyDown class=input
EOF
cat >"$T/keys-then-paste.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SendKeyDown class=input
pdu=SendPaste class=input
EOF

# One more input PDU after the expected list ends.
cat >"$T/extra-pdu.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SendKeyDown class=input
1003 serial=103 pdu=SendPaste class=input
1004 serial=104 pdu=Ping class=read
1005 serial=105 pdu=SendKeyDown class=input
EOF

cat >"$T/no-client-id.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SendKeyDown class=input
EOF
cat >"$T/keys-only.expect" <<'EOF'
pdu=SendKeyDown class=input
EOF

# SetClientId in the first main session does not cover the second.
cat >"$T/second-session-no-client-id.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SendKeyDown class=input
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=2
1003 serial=100 pdu=GetCodecVersion class=read
1004 serial=101 pdu=SendKeyDown class=input
EOF
cat >"$T/second-session-no-client-id.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SendKeyDown class=input
pdu=SendKeyDown class=input
EOF

cat >"$T/duplicate-client-id.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SendKeyDown class=input
1003 serial=103 pdu=SetClientId class=input
EOF
cat >"$T/duplicate-client-id.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SendKeyDown class=input
pdu=SetClientId class=input
EOF

cat >"$T/focus-on-main.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SetFocusedPane class=action
EOF
cat >"$T/focus-on-main.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SetFocusedPane class=action
EOF

cat >"$T/side-extra.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=2 side=show-on-desktop
1001 serial=100 pdu=GetCodecVersion class=read session=side
1002 serial=101 pdu=ListPanes class=read session=side
1003 serial=102 pdu=SetFocusedPane class=action session=side
EOF
cat >"$T/focus-only.expect" <<'EOF'
pdu=SetFocusedPane class=action session=side
EOF

cat >"$T/side-client-id.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=2 side=show-on-desktop
1001 serial=100 pdu=GetCodecVersion class=read session=side
1002 serial=101 pdu=SetClientId class=input session=side
1003 serial=102 pdu=SetFocusedPane class=action session=side
EOF
cat >"$T/side-client-id.expect" <<'EOF'
pdu=SetClientId class=input session=side
pdu=SetFocusedPane class=action session=side
EOF

cat >"$T/wrong-class.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SendKeyDown class=action
EOF
cat >"$T/wrong-class.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SendKeyDown class=action
EOF

cat >"$T/read-only-wheel.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SendMouseEvent class=input
EOF

cat >"$T/wheel-as-action.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SendMouseEvent class=action
EOF
cat >"$T/wheel-as-action.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SendMouseEvent class=action
EOF

# A PDU the allowlist cannot express, even when the expect file lists it.
cat >"$T/resize.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=Resize class=input
EOF
cat >"$T/resize.expect" <<'EOF'
pdu=SetClientId class=input
pdu=Resize class=input
EOF

printf 'SetClientId class=input\n' >"$T/malformed.expect"

# Resize to phone (§10.6, rule (f)): zoom, Resize, unzoom in one main session, then a second
# resize to phone in the same session.
cat >"$T/phone.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=ListPanes class=read
1002 serial=102 pdu=SetClientId class=input
1003 serial=103 pdu=SetPaneZoomed class=action zoomed=true
1004 serial=104 pdu=Resize class=action
1005 serial=105 pdu=ListPanes class=read
1006 serial=106 pdu=SetPaneZoomed class=action zoomed=false
1007 serial=107 pdu=SetPaneZoomed class=action zoomed=true
1008 serial=108 pdu=Resize class=action
EOF
cat >"$T/phone.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SetPaneZoomed class=action zoomed=true
pdu=Resize class=action
pdu=SetPaneZoomed class=action zoomed=false
pdu=SetPaneZoomed class=action zoomed=true
pdu=Resize class=action
EOF

# Restore alone: an unzoom needs no Resize.
cat >"$T/unzoom.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SetPaneZoomed class=action zoomed=false
EOF
cat >"$T/unzoom.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SetPaneZoomed class=action zoomed=false
EOF

cat >"$T/resize-alone.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=Resize class=action
EOF
cat >"$T/resize-alone.expect" <<'EOF'
pdu=SetClientId class=input
pdu=Resize class=action
EOF

cat >"$T/two-resizes.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SetPaneZoomed class=action zoomed=true
1003 serial=103 pdu=Resize class=action
1004 serial=104 pdu=Resize class=action
EOF
cat >"$T/two-resizes.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SetPaneZoomed class=action zoomed=true
pdu=Resize class=action
pdu=Resize class=action
EOF

# An unzoom between the zoom and the Resize withdraws the zoom's authorisation.
cat >"$T/resize-after-unzoom.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SetPaneZoomed class=action zoomed=true
1003 serial=103 pdu=SetPaneZoomed class=action zoomed=false
1004 serial=104 pdu=Resize class=action
EOF
cat >"$T/resize-after-unzoom.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SetPaneZoomed class=action zoomed=true
pdu=SetPaneZoomed class=action zoomed=false
pdu=Resize class=action
EOF

# A zoom in one main session does not authorise a Resize in the next.
cat >"$T/resize-next-session.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SetPaneZoomed class=action zoomed=true
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=2
1003 serial=100 pdu=GetCodecVersion class=read
1004 serial=101 pdu=SetClientId class=input
1005 serial=102 pdu=Resize class=action
EOF
cat >"$T/resize-next-session.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SetPaneZoomed class=action zoomed=true
pdu=SetClientId class=input
pdu=Resize class=action
EOF

# The main session zooms; the side session sends the Resize.
cat >"$T/resize-side.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SetPaneZoomed class=action zoomed=true
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=2 side=show-on-desktop
1003 serial=100 pdu=GetCodecVersion class=read session=side
1004 serial=101 pdu=Resize class=action session=side
EOF
cat >"$T/resize-side.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SetPaneZoomed class=action zoomed=true
pdu=Resize class=action session=side
EOF

cat >"$T/zoom-no-field.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=SetPaneZoomed class=action
EOF
cat >"$T/zoom-no-field.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SetPaneZoomed class=action
EOF

cat >"$T/zoomed-on-resize.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=SetClientId class=input
1002 serial=102 pdu=Resize class=action zoomed=true
EOF
cat >"$T/zoomed-on-resize.expect" <<'EOF'
pdu=SetClientId class=input
pdu=Resize class=action zoomed=true
EOF
cat >"$T/zoom-only.expect" <<'EOF'
pdu=SetClientId class=input
pdu=SetPaneZoomed class=action zoomed=true
EOF

case_ "read-only: read PDUs pass" 0 "PASS: only §4.3 read PDUs" "$T/read-only.log"
case_ "read-only: an input line fails" 1 "(class=input)" "$T/read-only-input.log"
case_ "read-only: a SendMouseEvent line fails" 1 "read-only-wheel.log:4 (class=input)" "$T/read-only-wheel.log"
case_ "read-only: a session=side line fails" 1 "(session=side)" "$T/read-only-side.log"
case_ "read-only: a typing trace fails without --expect" 1 "FAIL" "$T/typing.log"
case_ "expect: typing, actions and the side session pass" 0 "PASS: §4.3 read PDUs plus exactly" --expect "$T/typing.expect" "$T/typing.log"
case_ "expect: a read-only trace misses the expected PDUs" 1 "expected \"pdu=SetClientId class=input\"): (missing)" --expect "$T/typing.expect" "$T/read-only.log"
case_ "expect: out-of-order PDUs fail" 1 "non-read PDU #2 expected \"pdu=SendKeyDown class=input\"): pdu=SendPaste class=input" --expect "$T/keys-then-paste.expect" "$T/out-of-order.log"
case_ "expect: a non-read PDU beyond the expected list fails" 1 "extra-pdu.log:7 (non-read PDU #4 expected nothing): pdu=SendKeyDown class=input" --expect "$T/keys-then-paste.expect" "$T/extra-pdu.log"
case_ "expect: input before SetClientId fails" 1 "input or action before SetClientId" --expect "$T/keys-only.expect" "$T/no-client-id.log"
case_ "expect: each main session needs its own SetClientId" 1 "second-session-no-client-id.log:7 (input or action before SetClientId" --expect "$T/second-session-no-client-id.expect" "$T/second-session-no-client-id.log"
case_ "expect: a second SetClientId fails" 1 "second SetClientId in this main session" --expect "$T/duplicate-client-id.expect" "$T/duplicate-client-id.log"
case_ "expect: SetFocusedPane on the main session fails" 1 "SetFocusedPane on the main session" --expect "$T/focus-on-main.expect" "$T/focus-on-main.log"
case_ "expect: an extra PDU on the side session fails" 1 "side-extra.log:5 (the side session sends only GetCodecVersion and SetFocusedPane)" --expect "$T/focus-only.expect" "$T/side-extra.log"
case_ "expect: SetClientId on the side session fails" 1 "SetClientId on the side session" --expect "$T/side-client-id.expect" "$T/side-client-id.log"
case_ "expect: an input PDU with class=action fails" 1 "not a §4.3 action PDU" --expect "$T/wrong-class.expect" "$T/wrong-class.log"
case_ "expect: SendMouseEvent with class=action fails" 1 "wheel-as-action.log:4 (not a §4.3 action PDU)" --expect "$T/wheel-as-action.expect" "$T/wheel-as-action.log"
case_ "expect: an input PDU outside the allowlist fails even when expected" 1 "resize.log:4 (not a §4.3 input PDU)" --expect "$T/resize.expect" "$T/resize.log"
case_ "expect: zoom, Resize, unzoom, zoom, Resize pass" 0 "each Resize after its own SetPaneZoomed zoomed=true" --expect "$T/phone.expect" "$T/phone.log"
case_ "expect: an unzoom alone passes" 0 "PASS" --expect "$T/unzoom.expect" "$T/unzoom.log"
case_ "expect: the expected zoomed= value must match" 1 "unzoom.log:4 (non-read PDU #2 expected \"pdu=SetPaneZoomed class=action zoomed=true\"): pdu=SetPaneZoomed class=action zoomed=false" --expect "$T/zoom-only.expect" "$T/unzoom.log"
case_ "expect: a Resize without a zoom fails" 1 "resize-alone.log:4 (Resize without its own SetPaneZoomed zoomed=true" --expect "$T/resize-alone.expect" "$T/resize-alone.log"
case_ "expect: one zoom authorises one Resize" 1 "two-resizes.log:6 (Resize without its own SetPaneZoomed zoomed=true" --expect "$T/two-resizes.expect" "$T/two-resizes.log"
case_ "expect: a Resize after an unzoom fails" 1 "resize-after-unzoom.log:6 (Resize without its own SetPaneZoomed zoomed=true" --expect "$T/resize-after-unzoom.expect" "$T/resize-after-unzoom.log"
case_ "expect: a zoom does not carry into the next main session" 1 "resize-next-session.log:8 (Resize without its own SetPaneZoomed zoomed=true" --expect "$T/resize-next-session.expect" "$T/resize-next-session.log"
case_ "expect: a Resize on the side session fails" 1 "resize-side.log:7 (the side session sends only GetCodecVersion and SetFocusedPane)" --expect "$T/resize-side.expect" "$T/resize-side.log"
case_ "expect: SetPaneZoomed without zoomed= fails" 1 "zoom-no-field.log:4 (SetPaneZoomed without zoomed=true|false)" --expect "$T/zoom-no-field.expect" "$T/zoom-no-field.log"
case_ "expect: zoomed= on another PDU fails" 1 "zoomed-on-resize.log:4 (zoomed= on a PDU other than SetPaneZoomed)" --expect "$T/zoomed-on-resize.expect" "$T/zoomed-on-resize.log"
case_ "read-only: a resize-to-phone trace fails without --expect" 1 "phone.log:5 (class=action)" "$T/phone.log"
case_ "expect: a malformed FILE line is a usage error" 2 "malformed.expect:1" --expect "$T/malformed.expect" "$T/typing.log"

# The rules both modes share: the seven §4.3 read PDUs, serial >= 100 (A9), well-formed PDU lines,
# and at least one PDU line.
cat >"$T/not-allowlisted-read.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=Resize class=read
EOF
cat >"$T/low-serial.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=99 pdu=GetCodecVersion class=read
1001 serial=100 pdu=ListPanes class=read
EOF
cat >"$T/malformed-line.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=ListPanes
EOF
cat >"$T/header-only.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
EOF
cat >"$T/zoomed-on-read.log" <<'EOF'
# session start host=127.0.0.1:22 transport=streamlocal socket=/tmp/iwez-t/sock t=1
1000 serial=100 pdu=GetCodecVersion class=read
1001 serial=101 pdu=ListPanes class=read zoomed=true
EOF
printf '# no non-read PDUs\n' >"$T/none.expect"
for mode in read-only expect; do
  args=()
  [ $mode = expect ] && args=(--expect "$T/none.expect")
  case_ "$mode: a PDU outside the seven read PDUs fails even with class=read" 1 \
    "not-allowlisted-read.log:3 (not a §4.3 read PDU): 1001 serial=101 pdu=Resize class=read" ${args[@]+"${args[@]}"} "$T/not-allowlisted-read.log"
  case_ "$mode: a serial below 100 fails" 1 \
    "low-serial.log:2 (serial below 100): 1000 serial=99 pdu=GetCodecVersion class=read" ${args[@]+"${args[@]}"} "$T/low-serial.log"
  case_ "$mode: a malformed PDU line fails" 1 \
    "malformed-line.log:3 (malformed): 1001 serial=101 pdu=ListPanes" ${args[@]+"${args[@]}"} "$T/malformed-line.log"
  case_ "$mode: a zoomed= field on a read PDU fails" 1 \
    "zoomed-on-read.log:3 (zoomed= on a PDU other than SetPaneZoomed): 1001 serial=101 pdu=ListPanes class=read zoomed=true" ${args[@]+"${args[@]}"} "$T/zoomed-on-read.log"
  case_ "$mode: a trace with no PDU lines fails" 1 "FAIL: no PDU lines" ${args[@]+"${args[@]}"} "$T/header-only.log"
done

if [ $failed = 0 ]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; fi
exit $failed
