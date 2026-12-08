#!/usr/bin/env bash
# Tests scripts/upgrade-wezterm.sh without touching a real host, mux or device.
#
# The script runs from a copy inside a fake repository, with /Applications/WezTerm.app
# and the remote host's /usr/bin/wezterm rewritten to fake bundles, a temporary HOME, and
# stand-ins on PATH for ssh, scp, sudo, osascript, launchctl, open, make, xcrun, xcodegen,
# ditto and ps. The ssh stand-in runs what it receives on a fake remote host: a directory with
# its own HOME and XDG_RUNTIME_DIR, and stand-ins for sudo, apt, apt-mark, dpkg-deb,
# systemctl, ss, setsid, tail and mktemp. Real-mode runs replace three functions: the
# preflight (it needs a terminal and the real hosts), the device choice and step 2 (they
# need a device); the stand-in step 2 records when it runs. Everything else, including
# the scripts sent to the remote host, runs as written.
#
# Usage: scripts/test-upgrade-wezterm.sh [SCRIPT]   (default: scripts/upgrade-wezterm.sh)
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=${1:-$HERE/upgrade-wezterm.sh}
[[ -f $SCRIPT ]] || { echo "no such script: $SCRIPT" >&2; exit 2; }
PIN=$(sed -n 's/^REV=//p' "$HERE/fetch-wezterm.sh")
[[ -n $PIN ]] || { echo "no REV= line in $HERE/fetch-wezterm.sh" >&2; exit 2; }

T=$(mktemp -d /tmp/iwez-upgrade-test.XXXXXX)
LISTENER=
stop_listener() {
	[[ -z $LISTENER ]] || { kill "$LISTENER" 2>/dev/null; wait "$LISTENER" 2>/dev/null; }
	LISTENER=
}
trap 'stop_listener; rm -rf "$T"' EXIT

MAC_APP=$T/mac/Applications/WezTerm.app
KEEP_DIR="$T/mac/home/Library/Application Support/iWez/wezterm"
S=$T/remote
EVENTS=$T/events
OLD=20260801-000000-0123abcd
NEW=20261001-120000-${PIN:0:8}
OFF_PIN=20261001-120000-deadbee1
DEB=$T/artifacts/wezterm-nightly.Ubuntu24.04.deb
NEW_APP=$T/artifacts/WezTerm.app
# The environment the script gets: the Linux host's ssh name and the Mac mux's LaunchAgent label.
TEST_SSH=remote-stand-in
LAUNCH_AGENT=test.iwez.wezterm-mux-server

PASS=0 FAIL=0
check() {
	local description=$1
	shift
	if "$@"; then
		PASS=$((PASS + 1))
		printf 'PASS %s\n' "$description"
	else
		FAIL=$((FAIL + 1))
		printf 'FAIL %s\n' "$description"
	fi
}
has() { grep -qF -- "$1" <<<"$2"; }
lacks() { ! grep -qF -- "$1" <<<"$2"; }
# Prints the line number of the first event matching extended regex $1 after line $2.
event_line() { awk -v from="${2:-0}" -v re="$1" 'NR > from && $0 ~ re { print NR; exit }' "$EVENTS"; }
bundle_version() { "$1/Contents/MacOS/wezterm" --version 2>/dev/null | awk '{print $2}'; }

# --- The fake repository: the script with its host paths rewritten, and a library
# copy without its final `main "$@"` line.
mkdir -p "$T/repo/scripts" "$T/repo/ios" "$T/mac/bin" "$S/bin" "$S/usr/bin" "$T/artifacts"
: >"$T/repo/Makefile"
: >"$T/repo/ios/project.yml"
printf 'REV=%s\n' "$PIN" >"$T/repo/scripts/fetch-wezterm.sh"
cp "$(dirname "$SCRIPT")/local-env.sh" "$T/repo/scripts/local-env.sh"
UPGRADE=$T/repo/scripts/upgrade-wezterm.sh
LIB=$T/repo/scripts/upgrade-wezterm-lib.sh
[[ $(tail -n 1 "$SCRIPT") == 'main "$@"' ]] || { echo "the script does not end in main \"\$@\"" >&2; exit 2; }
sed -e "s#^readonly MAC_APP=.*#readonly MAC_APP=$MAC_APP#" \
	-e "s#^readonly REMOTE_WEZTERM=.*#readonly REMOTE_WEZTERM=$S/usr/bin/wezterm#" "$SCRIPT" >"$UPGRADE"
sed '$d' "$UPGRADE" >"$LIB"
# Never run a copy that could still reach the real app or the remote host's real WezTerm.
if [[ $(grep -cxF "readonly MAC_APP=$MAC_APP" "$LIB") != 1 ||
	$(grep -cxF "readonly REMOTE_WEZTERM=$S/usr/bin/wezterm" "$LIB") != 1 ]] ||
	grep -vxF -e "readonly MAC_APP=$MAC_APP" -e "readonly REMOTE_WEZTERM=$S/usr/bin/wezterm" "$LIB" |
	grep -nE '^[^#]*(/Applications/WezTerm\.app|/usr/bin/wezterm([^-]|$))'; then
	echo "cannot rewrite the host paths in $SCRIPT safely; not running it" >&2
	exit 2
fi

# --- Mac stand-ins.
stand_in() {
	local path=$1
	shift
	printf '#!/bin/bash\n%s\n' "$@" >"$path"
	chmod +x "$path"
}
stand_in "$T/mac/bin/ssh" \
	'while [[ $1 == -* ]]; do if [[ $1 == -o ]]; then shift; fi; shift; done' \
	'host=$1; shift' \
	'if [[ -e $UPG_T/flags/ssh-down ]]; then echo "ssh: connect to host $host port 22: Connection refused" >&2; exit 255; fi' \
	'on_remote() { cd "$UPG_S/home" && env -i HOME="$UPG_S/home" XDG_RUNTIME_DIR="$UPG_S/run" PATH="$UPG_S/bin:/usr/bin:/bin" UPG_T="$UPG_T" UPG_S="$UPG_S" UPG_EVENTS="$UPG_EVENTS" "$@"; }' \
	'if [[ $* == "env -u BASH_ENV bash -euo pipefail -s" ]]; then' \
	'	script=$(cat)' \
	'	case $script in *"apt install"*) kind=install ;; *systemctl*) kind=restart ;; *" list"*) kind=list ;; *) kind=other ;; esac' \
	'	echo "remote-script $kind" >>"$UPG_EVENTS"' \
	'	if [[ -e $UPG_T/flags/ssh-drop-$kind ]]; then echo "Connection to $host closed by remote host." >&2; exit 255; fi' \
	'	printf "%s\n" "$script" | on_remote bash -euo pipefail -s' \
	'else' \
	'	echo "ssh $*" >>"$UPG_EVENTS"' \
	'	on_remote bash -c "$*"' \
	'fi'
# scp's destination is HOST:PATH; the stand-in copies to PATH on the fake remote host.
stand_in "$T/mac/bin/scp" 'echo "scp $*" >>"$UPG_EVENTS"' 'dest=${@: -1}' 'cp "${@: -2:1}" "${dest#*:}"'
stand_in "$T/mac/bin/ditto" \
	'echo "mac-ditto $*" >>"$UPG_EVENTS"' \
	'if [[ -e $UPG_T/flags/ditto-fail ]]; then echo "ditto: No space left on device" >&2; exit 1; fi' \
	'exec /usr/bin/ditto "$@"'
stand_in "$T/mac/bin/osascript" 'echo "mac-osascript $*" >>"$UPG_EVENTS"' ': >"$UPG_T/mac/ps-table"'
stand_in "$T/mac/bin/launchctl" 'echo "mac-launchctl $*" >>"$UPG_EVENTS"' 'if [[ $1 == print ]]; then exit 113; fi' 'exit 97'
stand_in "$T/mac/bin/open" 'echo "mac-open $*" >>"$UPG_EVENTS"'
stand_in "$T/mac/bin/sudo" 'echo "mac-sudo $*" >>"$UPG_EVENTS"' 'exit 97'
stand_in "$T/mac/bin/make" 'echo "mac-make $*" >>"$UPG_EVENTS"' 'exit 97'
stand_in "$T/mac/bin/xcodegen" 'exit 0'
stand_in "$T/mac/bin/xcrun" 'if [[ $1 == --find ]]; then echo "/stand-in/$2"; exit 0; fi' 'echo "mac-xcrun $*" >>"$UPG_EVENTS"' 'exit 97'
# ps reads $UPG_T/mac/ps-table ("pid uid command" lines); no process has a WezTerm parent.
stand_in "$T/mac/bin/ps" \
	'table=$UPG_T/mac/ps-table' \
	'case "$*" in' \
	'*pid=,uid=,command=*) cat "$table" ;;' \
	'*ppid=*) echo 1 ;;' \
	'*command=*) awk -v pid="${*: -1}" '"'"'$1 == pid { $1 = ""; $2 = ""; sub(/^ +/, ""); print }'"'"' "$table" ;;' \
	'esac'

# A fake WezTerm.app at $1 reporting version $2. Its `cli list` answers for the GUI
# (plain) when ps-table holds a wezterm-gui, and for the mux server (--prefer-mux) when
# flags/mac-mux-listening exists; flags/mac-cli-fail makes it fail like a codec mismatch.
make_bundle() {
	mkdir -p "$1/Contents/MacOS"
	stand_in "$1/Contents/MacOS/wezterm" \
		"if [[ \$1 == --version ]]; then echo 'wezterm $2'; exit 0; fi" \
		'if [[ $* == *--prefer-mux* ]]; then which=mux; else which=gui; fi' \
		'echo "mac-cli-list $which" >>"$UPG_EVENTS"' \
		'if [[ -e $UPG_T/flags/mac-cli-fail ]]; then echo "Error: codec version mismatch" >&2; exit 1; fi' \
		'if [[ $which == gui ]] && ! grep -q wezterm-gui "$UPG_T/mac/ps-table"; then echo "Error: no GUI running" >&2; exit 1; fi' \
		'if [[ $which == mux && ! -e $UPG_T/flags/mac-mux-listening ]]; then echo "Error: failed to connect to the mux" >&2; exit 1; fi' \
		'echo "WINID TABID PANEID"' \
		'echo "    0     0      1 $which-pane"'
}

# --- Fake remote-host stand-ins; its state lives in $S/state.
stand_in "$S/bin/sudo" 'if [[ $1 == -n ]]; then shift; fi' 'exec "$@"'
stand_in "$S/bin/apt-mark" \
	'echo "apt-mark $*" >>"$UPG_EVENTS"' \
	'case $1 in hold) touch "$UPG_S/state/held" ;; unhold) rm -f "$UPG_S/state/held" ;; showhold) if [[ -e $UPG_S/state/held ]]; then echo wezterm-nightly; fi ;; esac'
stand_in "$S/bin/apt" \
	'echo "apt $*" >>"$UPG_EVENTS"' \
	'if [[ -e $UPG_T/flags/apt-fail ]]; then echo "E: stand-in failure" >&2; exit 100; fi' \
	'cp "$UPG_S/state/deb-version" "$UPG_S/state/version"'
stand_in "$S/bin/dpkg-deb" 'cat "$UPG_S/state/deb-version"'
stand_in "$S/bin/setsid" 'exec "$@"'
stand_in "$S/bin/systemctl" 'echo "systemctl $*" >>"$UPG_EVENTS"'
stand_in "$S/bin/ss" \
	'if [[ -e $UPG_T/flags/ss-fail ]]; then echo "Cannot open netlink socket: Operation not permitted" >&2; exit 1; fi' \
	'if [[ -e $UPG_S/state/mux-listening ]]; then echo "u_str LISTEN 0 4096 $XDG_RUNTIME_DIR/wezterm/sock 30565 * 0"; fi'
# GNU tail -f --pid=PID FILE: print FILE once PID has exited.
stand_in "$S/bin/tail" \
	'for a; do case $a in --pid=*) pid=${a#--pid=} ;; esac; done' \
	'while kill -0 "$pid" 2>/dev/null; do sleep 0.05; done' \
	'cat "${*: -1}"'
# mktemp under $UPG_S/tmp instead of /tmp.
stand_in "$S/bin/mktemp" 'args=(); for a; do args+=("${a/#\/tmp\//$UPG_S/tmp/}"); done' 'exec /usr/bin/mktemp "${args[@]}"'
stand_in "$S/usr/bin/wezterm" \
	'if [[ $1 == --version ]]; then echo "wezterm $(cat "$UPG_S/state/version")"; exit 0; fi' \
	'echo "remote-cli $*" >>"$UPG_EVENTS"' \
	'if [[ -e $UPG_T/flags/remote-cli-fail ]]; then echo "Error: codec version mismatch" >&2; exit 1; fi' \
	'if [[ ! -e $UPG_S/state/mux-listening ]]; then echo "Error: failed to connect" >&2; exit 1; fi' \
	'echo "WINID TABID PANEID"' \
	'echo "    0     0      1 remote-pane"'

# The functions that need a terminal, the real hosts or a device.
cat >"$T/drive.sh" <<'EOF'
source "$UPG_LIB"
preflight() { :; }
select_devices() { DEVICE_UDIDS=(00000000-0000000000TEST); DEVICE_NAMES=("Test iPad"); }
rebuild_and_reinstall_app() {
	say "step 2 (stand-in)"
	echo step2 >>"$UPG_EVENTS"
	if [[ -e $UPG_T/flags/step2-fail ]]; then app_step_failed "the stand-in step 2 failed"; fi
}
code=$1
shift
eval "$code"
EOF

# Resets both fake hosts: WezTerm $OLD installed and held on both, the remote host's mux up,
# the Mac GUI running, the nightly artifacts at version ${1:-$NEW}.
reset_world() {
	stop_listener
	rm -rf "$T/mac/Applications" "$T/mac/home" "$T/mac/tmp" "$S/home" "$S/run" "$S/tmp" "$S/state" "$T/flags" "$NEW_APP"
	mkdir -p "$T/mac/Applications" "$T/mac/home/.local/share/wezterm" "$T/mac/tmp" "$S/home" "$S/run/wezterm" "$S/tmp" "$S/state" "$T/flags"
	make_bundle "$MAC_APP" "$OLD"
	make_bundle "$NEW_APP" "${1:-$NEW}"
	echo deb >"$DEB"
	echo "$OLD" >"$S/state/version"
	echo "${1:-$NEW}" >"$S/state/deb-version"
	touch "$S/state/held" "$S/state/mux-listening"
	echo "4242 $(id -u) /Applications/WezTerm.app/Contents/MacOS/wezterm-gui" >"$T/mac/ps-table"
	: >"$EVENTS"
}
flag() { touch "$T/flags/$1"; }

# Runs shell code $1 (with arguments $3…) against the library in real mode, answering
# the prompts with lines $2. Sets OUT (stdout and stderr) and RC.
real_run() {
	local code=$1 answers=$2
	shift 2
	OUT=$(printf '%b' "$answers" | env -i PATH="$T/mac/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$T/mac/home" \
		TMPDIR="$T/mac/tmp" USER="${USER:-tester}" TERM=dumb IWEZ_REMOTE_SSH="$TEST_SSH" IWEZ_MAC_MUX_LAUNCH_AGENT="$LAUNCH_AGENT" \
		UPG_LIB="$LIB" UPG_T="$T" UPG_S="$S" UPG_EVENTS="$EVENTS" "$BASH" "$T/drive.sh" "$code" "$@" 2>&1)
	RC=$?
}
full_run() {
	local answers=$1
	shift
	real_run 'main "$@"' "$answers" --deb "$DEB" --mac "$NEW_APP" "$@"
}
# Runs the rewritten script itself, with the stand-ins on PATH.
script_run() {
	OUT=$(env -i PATH="$T/mac/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$T/mac/home" TMPDIR="$T/mac/tmp" \
		USER="${USER:-tester}" TERM=dumb IWEZ_REMOTE_SSH="$TEST_SSH" IWEZ_MAC_MUX_LAUNCH_AGENT="$LAUNCH_AGENT" \
		UPG_T="$T" UPG_S="$S" UPG_EVENTS="$EVENTS" \
		"$BASH" "$UPGRADE" "$@" 2>&1 </dev/null)
	RC=$?
}
# Starts a server listening on unix socket $1 (a stand-in for a mux server).
start_listener() {
	/usr/bin/perl -MIO::Socket::UNIX -e 'my $server = IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 1) or die; sleep 60' "$1" &
	LISTENER=$!
	local i
	for ((i = 0; i < 50; i++)); do [[ -S $1 ]] && return; sleep 0.1; done
}
# Leaves a socket file at $1 that nothing listens on, as a stopped wezterm-mux-server does.
stale_socket() {
	/usr/bin/perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 1) or die' "$1"
}

echo "=== baseline"
check "bash -n" bash -n "$SCRIPT"
check "/bin/bash -n (bash 3.2)" /bin/bash -n "$SCRIPT"
reset_world
script_run --help
check "--help exits 0 and prints the usage" test "$RC" -eq 0 -a -n "$(grep '^Usage:' <<<"$OUT")"
script_run --dry-run --app-only --device 00000000-0000000000TEST --yes
check "--app-only --dry-run --device … --yes exits 0 and calls nothing (rc $RC)" \
	test "$RC" -eq 0 -a ! -s "$EVENTS"
script_run --dry-run --deb "$DEB" --mac "$NEW_APP"
check "full --dry-run exits 0 and calls nothing (rc $RC)" test "$RC" -eq 0 -a ! -s "$EVENTS"
steps=$(grep -oE '^==> step [0-9]' <<<"$OUT" | awk '{print $3}' | tr -d '\n')
check "full --dry-run prints steps 1, 1, 2, 3, 4 in order (got $steps)" test "$steps" = 11234
TEST_SSH= LAUNCH_AGENT= script_run --dry-run --app-only --device 00000000-0000000000TEST --yes
check "--app-only needs neither IWEZ_REMOTE_SSH nor IWEZ_MAC_MUX_LAUNCH_AGENT (rc $RC)" test "$RC" -eq 0 -a ! -s "$EVENTS"
TEST_SSH= script_run --dry-run --deb "$DEB" --mac "$NEW_APP"
check "a full run without IWEZ_REMOTE_SSH stops, naming it, and calls nothing (rc $RC)" \
	test "$RC" -ne 0 -a -n "$(grep -F 'needs IWEZ_REMOTE_SSH' <<<"$OUT")" -a ! -s "$EVENTS"
LAUNCH_AGENT= script_run --dry-run --deb "$DEB" --mac "$NEW_APP"
check "a full run without IWEZ_MAC_MUX_LAUNCH_AGENT stops, naming it, and calls nothing (rc $RC)" \
	test "$RC" -ne 0 -a -n "$(grep -F 'needs IWEZ_MAC_MUX_LAUNCH_AGENT' <<<"$OUT")" -a ! -s "$EVENTS"

reset_world
full_run 'upgrade\nrestart\n'
printf '%s\n' "$OUT" | sed 's/^/    | /'
check "full run with stand-ins succeeds (rc $RC)" test "$RC" -eq 0
check "the remote host: $NEW installed, package held again" \
	test "$(cat "$S/state/version")" = "$NEW" -a -e "$S/state/held"
check "Mac: $MAC_APP is $NEW" test "$(bundle_version "$MAC_APP")" = "$NEW"
check "steps 3 and 4 ran: the remote host's unit restarted, the Mac GUI quit and relaunched" \
	test -n "$(event_line '^systemctl --user restart')" -a -n "$(event_line '^mac-osascript')" -a -n "$(event_line '^mac-open')"
check "apt install gets no downgrade flag by default" \
	test -n "$(event_line '^apt install')" -a -z "$(event_line '^apt install.*--allow-downgrades')"
check "step 4 asks launchd for the LaunchAgent named by IWEZ_MAC_MUX_LAUNCH_AGENT" \
	grep -qxF "mac-launchctl print gui/$(id -u)/$LAUNCH_AGENT" "$EVENTS"

reset_world
full_run 'no\n'
check "a declined first confirmation stops before any change (rc $RC)" \
	test "$RC" -ne 0 -a -z "$(event_line 'remote-script install')" -a "$(bundle_version "$MAC_APP")" = "$OLD"

reset_world
real_run 'DRY_RUN=0; list_panes' ''
check "list_panes: the remote host's mux up, its panes listed" has remote-pane "$OUT"
rm "$S/state/mux-listening"
real_run 'DRY_RUN=0; list_panes' ''
check "list_panes: no server on the remote host's socket reads as no mux" has "(no mux running on remote-stand-in)" "$OUT"

echo "=== M-1R-1: refuse a nightly the app is not pinned to"
reset_world "$OFF_PIN"
full_run 'upgrade\nrestart\n'
sed -n '/upgrade-wezterm:/p' <<<"$OUT"
check "[M-1R-1] a nightly at another commit than REV is refused before anything is installed (rc $RC)" \
	test "$RC" -ne 0 -a -z "$(event_line 'remote-script install')" -a "$(bundle_version "$MAC_APP")" = "$OLD" \
	-a "$(cat "$S/state/version")" = "$OLD"
check "[M-1R-1] the refusal names the pin in scripts/fetch-wezterm.sh" has "scripts/fetch-wezterm.sh" "$OUT"

echo "=== M-1R-2: confirm again right before steps 3-4"
reset_world
full_run 'upgrade\nno\n'
sed -n '/upgrade-wezterm:/p' <<<"$OUT"
check "[M-1R-2] declining the second question stops before steps 3-4 (rc $RC)" \
	test "$RC" -ne 0 -a -n "$(event_line '^step2')" -a -z "$(event_line '^systemctl')" -a -z "$(event_line '^mac-osascript')"
check "[M-1R-2] … and says that steps 3 and 4 did not run" has "Steps 3 and 4 did not run" "$OUT"
reset_world
full_run 'upgrade\nrestart\n'
after_step2=$(event_line '^step2')
relist=$(event_line 'remote-script list|cli .*list' "$after_step2")
restart=$(event_line '^systemctl --user restart')
check "[M-1R-2] the panes are listed again after step 2 ($after_step2) and before step 3 ($restart), at $relist" \
	test -n "$after_step2" -a -n "$relist" -a -n "$restart" -a "${relist:-0}" -lt "${restart:-0}"

echo "=== M-1R-3: list both Mac muxes; a listing failure is not 'no mux'"
reset_world
stale_socket "$T/mac/home/.local/share/wezterm/sock"
real_run 'DRY_RUN=0; list_panes' ''
check "[M-1R-3] with a leftover socket file, the running GUI's panes are still listed" \
	test -S "$T/mac/home/.local/share/wezterm/sock" -a -n "$(grep -F gui-pane <<<"$OUT")"
reset_world
start_listener "$T/mac/home/.local/share/wezterm/sock"
flag mac-mux-listening
real_run 'DRY_RUN=0; list_panes' ''
stop_listener
check "[M-1R-3] with a mux server listening, both the GUI's and the server's panes are listed" \
	test -n "$(grep -F gui-pane <<<"$OUT")" -a -n "$(grep -F mux-pane <<<"$OUT")"
reset_world
flag ssh-down
real_run 'DRY_RUN=0; list_panes' ''
check "[M-1R-3] an ssh failure is reported as such, not as 'no mux running'" \
	test -n "$(grep -F 'could not list the panes on remote-stand-in' <<<"$OUT")" -a -z "$(grep -F '(no mux running' <<<"$OUT")"
reset_world
flag mac-cli-fail
real_run 'DRY_RUN=0; list_panes' ''
check "[M-1R-3] a failing wezterm cli with the GUI running is not reported as 'no WezTerm GUI'" \
	test -n "$(grep -F "could not list the panes in the Mac's WezTerm GUI" <<<"$OUT")" -a -z "$(grep -F '(no WezTerm GUI' <<<"$OUT")"
reset_world
flag ss-fail
real_run 'DRY_RUN=0; list_panes' ''
check "an ss failure on the remote host is reported as 'could not list', not as 'no mux running'" \
	test -n "$(grep -F 'could not list the panes on remote-stand-in' <<<"$OUT")" -a -z "$(grep -F '(no mux running' <<<"$OUT")"

echo "=== M-1R-4: stage and check the Mac app before the remote host changes; start from a clean .new"
reset_world
mkdir -p "$MAC_APP.new/Contents"
echo leftover >"$MAC_APP.new/Contents/leftover-from-an-interrupted-run"
full_run 'upgrade\nrestart\n'
check "[M-1R-4] a leftover $MAC_APP.new is replaced, not merged into (rc $RC)" \
	test "$RC" -eq 0 -a ! -e "$MAC_APP/Contents/leftover-from-an-interrupted-run" -a "$(bundle_version "$MAC_APP")" = "$NEW"
reset_world
flag ditto-fail
full_run 'upgrade\nrestart\n'
sed -n '/upgrade-wezterm:/p' <<<"$OUT"
check "[M-1R-4] a failed copy of the Mac app stops the run before the remote host changes (rc $RC)" \
	test "$RC" -ne 0 -a -z "$(event_line 'remote-script install')" -a "$(cat "$S/state/version")" = "$OLD" \
	-a "$(bundle_version "$MAC_APP")" = "$OLD" -a ! -e "$MAC_APP.new"

echo "=== M-1R-5: keep the replaced WezTerm on both hosts; --allow-downgrades"
reset_world
full_run 'upgrade\nrestart\n'
check "[M-1R-5] the Mac keeps the replaced app as $KEEP_DIR/WezTerm-$OLD.app (rc $RC)" \
	test "$(bundle_version "$KEEP_DIR/WezTerm-$OLD.app")" = "$OLD"
check "[M-1R-5] the remote host keeps the installed deb as ~/.local/share/iwez/wezterm/wezterm-nightly_$NEW.deb" \
	test -s "$S/home/.local/share/iwez/wezterm/wezterm-nightly_$NEW.deb"
reset_world
full_run 'upgrade\nrestart\n' --allow-downgrades
check "[M-1R-5] --allow-downgrades reaches apt install inside the unhold/hold job (rc $RC)" \
	test "$RC" -eq 0 -a -n "$(event_line '^apt install -y --allow-downgrades ')" -a -e "$S/state/held"

echo "=== M-1R-6: say what happened when step 1's ssh session drops"
reset_world
flag ssh-drop-install
full_run 'upgrade\nrestart\n'
sed -n '/upgrade-wezterm:/p' <<<"$OUT"
check "[M-1R-6] a dropped ssh session names the install log on the remote host (rc $RC)" \
	test "$RC" -ne 0 -a -n "$(grep -E 'keeps running .*/install\.log' <<<"$OUT")"
check "[M-1R-6] … says the Mac and both muxes are unchanged, and they are" \
	test -n "$(grep -F 'The Mac and both muxes are unchanged' <<<"$OUT")" -a "$(bundle_version "$MAC_APP")" = "$OLD" \
	-a -z "$(event_line '^systemctl')" -a -z "$(event_line '^mac-osascript')"

echo "RESULT: $PASS passed, $FAIL failed"
((FAIL == 0))
