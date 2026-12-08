#!/usr/bin/env bash
# Upgrade WezTerm on every iWez host together, and rebuild and reinstall the iWez
# app (DESIGN §9, §10.4, §8.1 step 5, §8.2 step 3).
#
# Maintainer tooling for one specific setup: a Linux host running WezTerm from the
# nightly deb under a systemd --user unit (called the remote host below, reached as ssh
# $IWEZ_REMOTE_SSH), and this Mac running the macOS WezTerm.app, whose mux may be
# supervised by a LaunchAgent (label $IWEZ_MAC_MUX_LAUNCH_AGENT). The full run needs
# both variables; --app-only and --help need neither. Both are read from the
# environment, or from local.env (scripts/local-env.sh, local.env.example),
# which fills only variables the environment leaves unset.
#
# Two modes:
#   full run (--deb, --mac): steps 1-4 below, in order.
#   --app-only: step 2 alone, for a new app build without a WezTerm upgrade. It
#     installs no WezTerm and restarts no mux, so it may run from any terminal.
#
# Run the full run on the Mac from Terminal.app, or from an ssh session into
# the Mac that does not itself run inside a WezTerm pane on either host. Never run
# it from a WezTerm pane: restarting the muxes kills every pane, including the one
# running this script.
#
# Order (DESIGN §9):
#   1. install the nightly on both hosts
#      (the remote host: apt-mark unhold -> apt install -y ./wezterm-nightly.Ubuntu24.04.deb -> apt-mark hold;
#       Mac: replace the hand-copied /Applications/WezTerm.app; never brew).
#      The replaced WezTerm stays on each host, for a rollback: the installed deb
#      under ~/.local/share/iwez/wezterm on the remote host, the previous app under
#      ~/Library/Application Support/iWez/wezterm on the Mac.
#   2. rebuild the iWez app for devices (make ios-device) and reinstall it on each
#      chosen device (xcrun devicectl), then check what each device runs
#   3. restart the remote host's mux
#   4. restart the Mac's mux last
#
# Step 2's `make ios-device` takes the shared build lock /tmp/iwez-build.lock
# itself (DESIGN §9.1), so never run this script under that lock. On a shared test
# device, run it under that device's lock (§9.1).
#
# The Mac's WezTerm is a hand-copied app bundle. Never `brew reinstall` or
# `brew upgrade --greedy` the wezterm cask: it installs 20240203 (codec 42).
#
# This script never starts a wezterm-mux-server itself (DESIGN §9): only the
# systemd --user unit on the remote host (§8.2 step 1), and the GUI or the LaunchAgent on
# the Mac (§8.1), start servers that use the real config.

set -euo pipefail

readonly NIGHTLY_URL=https://github.com/wezterm/wezterm/releases/download/nightly
readonly DEB_NAME=wezterm-nightly.Ubuntu24.04.deb
readonly MAC_APP=/Applications/WezTerm.app
readonly MAC_MUX_SOCKET=$HOME/.local/share/wezterm/sock
readonly MAC_MUX_PID_FILE=$HOME/.local/share/wezterm/pid
# One replaced WezTerm.app per version, outside /Applications so LaunchServices
# does not register a second WezTerm.
readonly MAC_KEEP_DIR="$HOME/Library/Application Support/iWez/wezterm"
readonly REMOTE_WEZTERM=/usr/bin/wezterm
readonly REMOTE_MUX_UNIT=wezterm-mux-server
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
readonly REPO_ROOT
readonly APP_BUNDLE_ID=dev.nickv.iwez
# shellcheck source=/dev/null
ROOT=$REPO_ROOT . "$REPO_ROOT/scripts/local-env.sh"
# The LaunchAgent label that supervises the Mac's mux; step 4 kickstarts it when it is loaded.
readonly MAC_MUX_LAUNCH_AGENT=${IWEZ_MAC_MUX_LAUNCH_AGENT:-}

IWEZ_REMOTE_SSH=${IWEZ_REMOTE_SSH:-}
DRY_RUN=0
DEB_PATH=
MAC_SOURCE=
WORK_DIR=
REMOTE_DEB_DIR=
# Set once the install on the remote host starts; from then on its staging directory
# belongs to the install (it removes it on success and keeps it, with the log,
# on failure).
REMOTE_INSTALL_STARTED=0
APP_ONLY=0
ASSUME_YES=0
APP_CONFIGURATION=Release
ALLOW_DOWNGRADES=0
# The --device values as given, then the chosen devices: UDIDs and display names.
DEVICE_ARGS=()
DEVICE_UDIDS=()
DEVICE_NAMES=()
# Set when step 2 fails on a device; its devicectl output then stays in $WORK_DIR/app.
APP_STEP_FAILED=0
# Set once this run stages the new Mac app at $MAC_APP.new; cleanup removes that
# copy unless step 1 moved it into place.
MAC_APP_STAGED=0

usage() {
	cat <<EOF
Usage: scripts/upgrade-wezterm.sh [--dry-run] --deb FILE --mac ZIP_OR_APP [APP OPTIONS]
       scripts/upgrade-wezterm.sh [--dry-run] --app-only [--yes] [APP OPTIONS]

Full run (--deb, --mac): installs the WezTerm nightly on the Linux host and the Mac (step 1),
rebuilds and reinstalls the iWez app (step 2), restarts the Linux host's mux (step 3) and the
Mac's mux last (step 4). It lists every pane and asks for confirmation first, and again
right before step 3. Run it from Terminal.app or an ssh session, never from a WezTerm pane.

--app-only: step 2 alone. It installs no WezTerm and restarts no mux, so it needs no
--deb or --mac, no ssh to the Linux host and may run from any terminal. It asks for
confirmation unless --yes.

  --deb FILE        the Ubuntu 24.04 nightly deb for the Linux host ($DEB_NAME)
  --mac PATH        the macOS nightly: WezTerm-macos-nightly.zip or an unpacked WezTerm.app
  --allow-downgrades
                    let apt on the remote host install an older nightly than the installed one (a
                    rollback)
  --app-only        rebuild and reinstall the iWez app only (step 2)
  -y, --yes         with --app-only: do not ask for confirmation (the full run always asks)
  -n, --dry-run     print every step without running anything (no ssh, no build, no installs,
                    no restarts)
  -h, --help        show this help

App options (step 2, both modes):
  --device UDID|NAME
                    install the app on this device; repeatable. A UDID or a name as shown by
                    "xcrun devicectl list devices"; the device must be connected. Without
                    --device the script lists the connected devices and asks which to use.
  --app-configuration Debug|Release
                    the Xcode configuration to build (default: Release, the daily-use build)

Step 2 builds with "make ios-device CONFIGURATION=<config>" (it takes the build lock
/tmp/iwez-build.lock itself; never run this script under that lock), installs
ios/build/DerivedData/Build/Products/<config>-iphoneos/iWez.app on each device with
"xcrun devicectl device install app", then checks with "xcrun devicectl device info apps"
that each device runs that build: the bundle version and build number of the built
Info.plist, at the location the install reported. It prints PASS or FAIL per device and
fails if any device fails; in the full run steps 3 and 4 then do not run.

Both WezTerm artifacts must be the same version: the hosts and the desktop GUI
must speak the same codec. Download them from the nightly release, for example:
  curl -fLO $NIGHTLY_URL/$DEB_NAME
  curl -fLO $NIGHTLY_URL/WezTerm-macos-nightly.zip

Each run keeps the WezTerm it replaced: on the Linux host the installed deb, as
~/.local/share/iwez/wezterm/wezterm-nightly_<version>.deb, and on the Mac the previous app,
as $MAC_KEEP_DIR/WezTerm-<version>.app.
To roll back, move the WezTerm pin (REV in scripts/fetch-wezterm.sh) back to that version,
then pass that app to --mac and that deb (copied back from the Linux host) to --deb, with
--allow-downgrades.

Environment (or local.env, see scripts/local-env.sh), for the full run:
  IWEZ_REMOTE_SSH                  the Linux host's ssh name (required)
  IWEZ_MAC_MUX_LAUNCH_AGENT   the label of the LaunchAgent that supervises the Mac's mux
                              (required; step 4 kickstarts it when it is loaded, otherwise
                              stops the GUI-started server)
EOF
}

say() { printf '==> %s\n' "$*"; }
die() { printf 'upgrade-wezterm: %s\n' "$*" >&2; exit 1; }

# Runs a command, or only prints it in dry-run mode.
run() {
	if ((DRY_RUN)); then
		printf '[dry-run] %s\n' "$*"
	else
		"$@"
	fi
}

# Runs a script on the remote host over ssh, or only prints it in dry-run mode. The script
# travels on the remote bash's stdin, so it runs as one brace group with stdin
# from /dev/null: bash parses the whole group before running any of it, and no
# command inside (apt, dpkg, sudo, systemctl) can swallow the rest of the script.
# BASH_ENV is removed so the remote bash, and everything it starts, does not
# source shell startup files written for interactive use (they fail under -u).
run_on_remote() {
	local description=$1 script=$2
	if ((DRY_RUN)); then
		printf '[dry-run] ssh %s: %s\n' "$IWEZ_REMOTE_SSH" "$description"
		printf '%s\n' "$script" | sed 's/^/[dry-run]     /'
	else
		printf '{\n%s\n} </dev/null\n' "$script" | ssh -o BatchMode=yes "$IWEZ_REMOTE_SSH" 'env -u BASH_ENV bash -euo pipefail -s'
	fi
}

# Prints the executable of process $1: the first word of its command line.
# (`ps -o comm=` prints the full path only as the last column and cuts it to 15
# characters elsewhere; WezTerm's install paths contain no spaces.)
mac_executable() {
	ps -ww -o command= -p "$1" 2>/dev/null | awk '{ print $1 }'
}

# Prints the pids of this user's processes whose executable is named $1.
mac_pids() {
	ps -axww -o pid=,uid=,command= | awk -v uid="$(id -u)" -v name="$1" '
		$2 == uid && ($3 == name || substr($3, length($3) - length(name)) == "/" name) { print $1 }'
}

# Prints why this process runs inside a WezTerm pane, or nothing if it does not.
wezterm_pane_reason() {
	if [[ -n ${WEZTERM_PANE:-} ]]; then
		echo "WEZTERM_PANE=$WEZTERM_PANE is set"
		return
	fi
	if [[ -n ${WEZTERM_UNIX_SOCKET:-} ]]; then
		echo "WEZTERM_UNIX_SOCKET=$WEZTERM_UNIX_SOCKET is set"
		return
	fi
	if [[ ${TERM_PROGRAM:-} == WezTerm ]]; then
		echo "TERM_PROGRAM=WezTerm"
		return
	fi
	local pid=$$ parent executable
	while ((pid > 1)); do
		parent=$(ps -o ppid= -p "$pid" | tr -d ' ') || break
		executable=$(mac_executable "$pid")
		case ${executable##*/} in
		wezterm-gui | wezterm-mux-server | wezterm)
			echo "ancestor process $pid is $executable"
			return
			;;
		esac
		[[ -n $parent ]] || break
		pid=$parent
	done
}

parse_args() {
	while (($#)); do
		case $1 in
		-n | --dry-run) DRY_RUN=1 ;;
		--deb)
			(($# >= 2)) || die "--deb needs a file"
			DEB_PATH=$2
			shift
			;;
		--mac)
			(($# >= 2)) || die "--mac needs a zip or an app bundle"
			MAC_SOURCE=$2
			shift
			;;
		--app-only) APP_ONLY=1 ;;
		-y | --yes) ASSUME_YES=1 ;;
		--allow-downgrades) ALLOW_DOWNGRADES=1 ;;
		--device)
			(($# >= 2)) || die "--device needs a UDID or a device name"
			DEVICE_ARGS+=("$2")
			shift
			;;
		--app-configuration)
			(($# >= 2)) || die "--app-configuration needs Debug or Release"
			APP_CONFIGURATION=$2
			shift
			;;
		-h | --help)
			usage
			exit 0
			;;
		*)
			usage >&2
			die "unknown argument: $1"
			;;
		esac
		shift
	done
	case $APP_CONFIGURATION in
	Debug | Release) ;;
	*) die "--app-configuration must be Debug or Release: $APP_CONFIGURATION" ;;
	esac
	if ((APP_ONLY)); then
		[[ -z $DEB_PATH && -z $MAC_SOURCE ]] ||
			die "--app-only installs no WezTerm; drop --deb and --mac"
		((!ALLOW_DOWNGRADES)) || die "--allow-downgrades applies to the full run only"
		return
	fi
	((!ASSUME_YES)) || die "--yes applies to --app-only only; the full run always asks for confirmation"
	[[ -n $DEB_PATH ]] || { usage >&2; die "--deb is required (or --app-only)"; }
	[[ -n $MAC_SOURCE ]] || { usage >&2; die "--mac is required (or --app-only)"; }
	[[ -f $DEB_PATH ]] || die "no such deb: $DEB_PATH"
	[[ -e $MAC_SOURCE ]] || die "no such macOS artifact: $MAC_SOURCE"
	[[ -n $IWEZ_REMOTE_SSH ]] || { usage >&2; die "the full run needs IWEZ_REMOTE_SSH, the Linux host's ssh name (or --app-only)"; }
	[[ -n $MAC_MUX_LAUNCH_AGENT ]] ||
		{ usage >&2; die "the full run needs IWEZ_MAC_MUX_LAUNCH_AGENT, the label of the LaunchAgent that supervises the Mac's mux (or --app-only)"; }
}

# Checks what the run needs before anything changes. --app-only keeps only step
# 2's needs: no remote sudo, no /Applications write check, and no WezTerm-pane
# refusal, since it restarts no mux.
preflight() {
	[[ $(uname -s) == Darwin ]] || die "run this on the Mac; it builds the app and drives the remote host over ssh"
	if ((!APP_ONLY)); then
		local reason
		reason=$(wezterm_pane_reason)
		if [[ -n $reason ]]; then
			if ((DRY_RUN)); then
				printf '[dry-run] a real run would refuse: this shell runs inside a WezTerm pane (%s)\n' "$reason"
			else
				die "refusing to run inside a WezTerm pane ($reason). Restarting the muxes would kill this script. Use Terminal.app or an ssh session."
			fi
		fi
	fi
	[[ -f $REPO_ROOT/Makefile && -f $REPO_ROOT/ios/project.yml ]] ||
		die "$REPO_ROOT is not the iWez repository root (no Makefile or ios/project.yml)"
	local tool
	for tool in make xcodegen xcrun plutil; do
		command -v "$tool" >/dev/null || die "step 2 needs $tool on PATH"
	done
	xcrun --find devicectl >/dev/null 2>&1 || die "step 2 needs xcrun devicectl (Xcode)"
	((!DRY_RUN)) || return 0
	if ((APP_ONLY)); then
		if ((!ASSUME_YES || ${#DEVICE_ARGS[@]} == 0)); then
			[[ -t 0 ]] || die "needs an interactive terminal to confirm or to choose devices (or --yes and --device)"
		fi
		return
	fi
	[[ -t 0 ]] || die "needs an interactive terminal to confirm"
	ssh -o BatchMode=yes "$IWEZ_REMOTE_SSH" 'sudo -n true' </dev/null ||
		die "cannot run passwordless sudo on $IWEZ_REMOTE_SSH"
	[[ -w $MAC_APP && -w $(dirname "$MAC_APP") ]] || die "$MAC_APP is not writable by $USER"
}

# Removes what this run staged and no longer needs, on every exit. Step 2's
# devicectl output stays in $WORK_DIR when a device failed, and so does a replaced
# Mac app whose version is already kept in $MAC_KEEP_DIR.
cleanup() {
	((!DRY_RUN)) || return 0
	if [[ -n $WORK_DIR ]]; then
		rm -rf "$WORK_DIR/mac"
		((APP_STEP_FAILED)) || rm -rf "$WORK_DIR/app"
		rmdir "$WORK_DIR" 2>/dev/null || true
	fi
	((!MAC_APP_STAGED)) || rm -rf "$MAC_APP.new"
	if [[ -n $REMOTE_DEB_DIR ]] && ((!REMOTE_INSTALL_STARTED)); then
		ssh -o BatchMode=yes "$IWEZ_REMOTE_SSH" "rm -rf $(printf '%q' "$REMOTE_DEB_DIR")" </dev/null || true
	fi
}

# Unpacks the macOS artifact if needed and sets NEW_MAC_APP to its WezTerm.app.
prepare_mac_app() {
	case $MAC_SOURCE in
	*.zip)
		if ((DRY_RUN)); then
			printf '[dry-run] unpack %s into a temporary directory\n' "$MAC_SOURCE"
			NEW_MAC_APP="<unpacked>/WezTerm.app"
			return
		fi
		ditto -x -k "$MAC_SOURCE" "$WORK_DIR/mac"
		NEW_MAC_APP=$(find "$WORK_DIR/mac" -maxdepth 2 -type d -name WezTerm.app -print -quit)
		[[ -n $NEW_MAC_APP ]] || die "no WezTerm.app inside $MAC_SOURCE"
		;;
	*.app)
		[[ -d $MAC_SOURCE ]] || die "$MAC_SOURCE is not an app bundle"
		NEW_MAC_APP=$MAC_SOURCE
		;;
	*) die "--mac must be a .zip or a .app: $MAC_SOURCE" ;;
	esac
}

# Copies the deb to a private directory on the remote host and sets REMOTE_DEB_DIR.
stage_deb_on_remote() {
	if ((DRY_RUN)); then
		printf '[dry-run] ssh %s mktemp -d; scp %s to <that dir>/%s\n' "$IWEZ_REMOTE_SSH" "$DEB_PATH" "$DEB_NAME"
		REMOTE_DEB_DIR="<staging dir>"
		return
	fi
	REMOTE_DEB_DIR=$(ssh -o BatchMode=yes "$IWEZ_REMOTE_SSH" 'mktemp -d /tmp/wezterm-upgrade.XXXXXX' </dev/null)
	scp -q "$DEB_PATH" "$IWEZ_REMOTE_SSH:$REMOTE_DEB_DIR/$DEB_NAME"
}

# Reads both artifacts' versions and refuses a pair that differs, or a nightly
# whose commit is not the WezTerm revision iWez is built from: step 2 builds the
# app at REV in scripts/fetch-wezterm.sh whatever the hosts run (DESIGN §4.2, §14).
check_versions() {
	local pinned
	pinned=$(sed -n 's/^REV=//p' "$REPO_ROOT/scripts/fetch-wezterm.sh")
	[[ -n $pinned ]] || die "no REV= line in $REPO_ROOT/scripts/fetch-wezterm.sh"
	if ((DRY_RUN)); then
		printf '[dry-run] read the deb version on %s (dpkg-deb -f Version) and %s/Contents/MacOS/wezterm --version; refuse unless they match and end in commit %s (REV in scripts/fetch-wezterm.sh)\n' \
			"$IWEZ_REMOTE_SSH" "$NEW_MAC_APP" "${pinned:0:9}"
		TARGET_VERSION="<version>"
		return
	fi
	local deb_version mac_version current_remote current_mac
	deb_version=$(ssh -o BatchMode=yes "$IWEZ_REMOTE_SSH" "dpkg-deb -f $(printf '%q' "$REMOTE_DEB_DIR/$DEB_NAME") Version" </dev/null)
	mac_version=$("$NEW_MAC_APP/Contents/MacOS/wezterm" --version | awk '{print $2}')
	current_remote=$(ssh -o BatchMode=yes "$IWEZ_REMOTE_SSH" "$REMOTE_WEZTERM --version" </dev/null | awk '{print $2}')
	current_mac=$("$MAC_APP/Contents/MacOS/wezterm" --version | awk '{print $2}')
	say "installed: remote $current_remote, Mac $current_mac"
	say "new:       remote $deb_version, Mac $mac_version (iWez is built from WezTerm ${pinned:0:9})"
	[[ $deb_version == "$mac_version" ]] ||
		die "the deb ($deb_version) and the Mac app ($mac_version) differ; upgrade both hosts to the same nightly"
	TARGET_VERSION=$deb_version
	# Nightly versions end in their commit: 20260917-114457-b09b56c2.
	local commit=${TARGET_VERSION##*-}
	[[ $commit =~ ^[0-9a-f]{7,40}$ && $pinned == "$commit"* ]] ||
		die "WezTerm $TARGET_VERSION is not commit ${pinned:0:9}, the WezTerm iWez is built from (REV in scripts/fetch-wezterm.sh, DESIGN §4.2): step 2 would reinstall an app built for the old servers. Move the pin to this nightly first (REV, the patch and Cargo.lock), or install the nightly at ${pinned:0:9}. Nothing was changed."
}

# Prints the script that lists the panes of the remote host's mux for list_panes. It exits
# 3 when no server listens on the socket (a socket file alone proves nothing:
# wezterm-mux-server leaves it behind when it stops), and 4 when `ss` itself fails,
# so a failed check is never read as "no mux".
remote_list_panes_script() {
	cat <<EOF
sock=\${XDG_RUNTIME_DIR:?}/wezterm/sock
listening=\$(ss -xlnH) || { echo "ss -xlnH failed: cannot tell whether a mux listens on \$sock" >&2; exit 4; }
if ! printf '%s\n' "\$listening" | awk -v sock="\$sock" '\$5 == sock { found = 1 } END { exit !found }'; then
	exit 3
fi
env -u SSH_AUTH_SOCK WEZTERM_UNIX_SOCKET="\$sock" $REMOTE_WEZTERM cli --prefer-mux --no-auto-start list
EOF
}

# Succeeds when a server accepts connections on unix socket $1.
mac_socket_listens() {
	[[ -S $1 ]] && /usr/bin/perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Peer => $ARGV[0]) or exit 1' "$1"
}

# Lists every pane that steps 3 and 4 kill. On the Mac that is the desktop GUI's
# built-in mux (the Mac's mux before the §8.1 move) and the mux server behind
# $MAC_MUX_SOCKET (after it); both are listed when they run. "No mux" is said
# only when none runs; any other failure says the panes could not be listed.
list_panes() {
	if ((DRY_RUN)); then
		printf '[dry-run] list the panes on %s and on the Mac: the GUI and %s (wezterm cli --no-auto-start list)\n' "$IWEZ_REMOTE_SSH" "$MAC_MUX_SOCKET"
		return
	fi
	say "panes on $IWEZ_REMOTE_SSH (all of them die when its mux restarts):"
	local status=0
	run_on_remote "list the panes" "$(remote_list_panes_script)" || status=$?
	case $status in
	0) ;;
	3) say "(no mux running on $IWEZ_REMOTE_SSH)" ;;
	*) say "could not list the panes on $IWEZ_REMOTE_SSH (exit $status, error above): if its mux runs, step 3 still kills every pane in it" ;;
	esac
	local wezterm=$MAC_APP/Contents/MacOS/wezterm
	if [[ -n $(mac_pids wezterm-gui) ]]; then
		say "panes in the Mac's WezTerm GUI (all of them die when it restarts):"
		env -u WEZTERM_UNIX_SOCKET -u SSH_AUTH_SOCK "$wezterm" cli --no-auto-start list ||
			say "could not list the panes in the Mac's WezTerm GUI (error above): step 4 still kills every pane in it"
	else
		say "(no WezTerm GUI running on the Mac)"
	fi
	if mac_socket_listens "$MAC_MUX_SOCKET"; then
		say "panes in the Mac's mux server at $MAC_MUX_SOCKET (all of them die when it restarts):"
		env -u WEZTERM_UNIX_SOCKET -u SSH_AUTH_SOCK "$wezterm" cli --prefer-mux --no-auto-start list ||
			say "could not list the panes of the mux server at $MAC_MUX_SOCKET (error above): step 4 still kills every pane in it"
	else
		say "(no mux server listening on $MAC_MUX_SOCKET)"
	fi
}

# Prints the connected physical iOS and iPadOS devices in devicectl's JSON device
# list $1, one "<udid>\t<name>\t<model>" line each.
connected_devices() {
	/usr/bin/perl -MJSON::PP -e '
		local $/;
		my $j = decode_json(<STDIN>);
		binmode STDOUT, ":encoding(UTF-8)";
		for my $d (@{$j->{result}{devices} // die "no device list\n"}) {
			my $p = $d->{properties} // {};
			next unless ($p->{hardware}{reality} // "") eq "physical"
				&& ($p->{hardware}{platform} // "") eq "iOS"
				&& ($p->{connection}{state} // "") eq "connected";
			printf "%s\t%s\t%s\n", $p->{hardware}{udid} // $d->{identifier},
				$p->{state}{name} // "?", $p->{hardware}{marketingName} // "?";
		}' <"$1"
}

# Adds device $1 (UDID) named $2 to the chosen devices, once.
choose_device() {
	local i
	for ((i = 0; i < ${#DEVICE_UDIDS[@]}; i++)); do
		[[ ${DEVICE_UDIDS[i]} != "$1" ]] || return 0
	done
	DEVICE_UDIDS+=("$1")
	DEVICE_NAMES+=("$2")
}

# Prints the chosen devices as "name (udid), …".
device_list() {
	local i list=
	for ((i = 0; i < ${#DEVICE_UDIDS[@]}; i++)); do
		list+=${list:+, }$(device_label "${DEVICE_UDIDS[i]}" "${DEVICE_NAMES[i]}")
	done
	printf '%s\n' "$list"
}

device_label() {
	if [[ $1 == "$2" ]]; then printf '%s\n' "$1"; else printf '%s (%s)\n' "$2" "$1"; fi
}

# Chooses the devices step 2 installs on and sets DEVICE_UDIDS and DEVICE_NAMES.
# Each --device must name a connected device (by UDID or name); without --device
# the connected devices are listed and the user picks: never silently.
select_devices() {
	local i
	if ((DRY_RUN)); then
		if ((${#DEVICE_ARGS[@]} == 0)); then
			printf '[dry-run] list the connected devices (xcrun devicectl list devices) and ask which to install iWez on\n'
			choose_device "<chosen device>" "<chosen device>"
		else
			printf '[dry-run] check that every --device is connected (xcrun devicectl list devices)\n'
			for ((i = 0; i < ${#DEVICE_ARGS[@]}; i++)); do
				choose_device "${DEVICE_ARGS[i]}" "${DEVICE_ARGS[i]}"
			done
		fi
		return
	fi
	mkdir -p "$WORK_DIR/app"
	local json=$WORK_DIR/app/devices.json connected udid name model
	local udids=() names=() models=()
	xcrun devicectl list devices --timeout 60 --json-output "$json" -q ||
		die "xcrun devicectl list devices failed"
	connected=$(connected_devices "$json") || die "cannot read the device list in $json"
	[[ -n $connected ]] || die "no iOS device is connected (xcrun devicectl list devices)"
	while IFS=$'\t' read -r udid name model; do
		udids+=("$udid")
		names+=("$name")
		models+=("$model")
	done <<<"$connected"
	if ((${#DEVICE_ARGS[@]})); then
		local arg match
		for arg in "${DEVICE_ARGS[@]}"; do
			match=-1
			for ((i = 0; i < ${#udids[@]}; i++)); do
				[[ $arg == "${udids[i]}" || $arg == "${names[i]}" ]] || continue
				((match < 0)) || die "more than one connected device is named $arg; use its UDID"
				match=$i
			done
			((match >= 0)) || die "no connected device $arg (xcrun devicectl list devices)"
			choose_device "${udids[match]}" "${names[match]}"
		done
		return
	fi
	printf '\nConnected devices:\n'
	for ((i = 0; i < ${#udids[@]}; i++)); do
		printf '  %d. %s, %s (%s)\n' $((i + 1)) "${names[i]}" "${models[i]}" "${udids[i]}"
	done
	local picks=() pick
	printf 'Install iWez on which devices? Numbers, separated by spaces: '
	read -r -a picks
	((${#picks[@]})) || die "no device chosen; nothing was changed"
	for pick in "${picks[@]}"; do
		[[ $pick =~ ^[1-9][0-9]*$ ]] && ((pick <= ${#udids[@]})) ||
			die "not a device number: $pick; nothing was changed"
		choose_device "${udids[pick - 1]}" "${names[pick - 1]}"
	done
}

confirm() {
	if ((DRY_RUN)); then
		printf '[dry-run] ask for confirmation: type "upgrade" to continue\n'
		return
	fi
	local answer
	printf '\nThis installs WezTerm %s on %s and the Mac, rebuilds and reinstalls iWez (%s) on %s,\n' \
		"$TARGET_VERSION" "$IWEZ_REMOTE_SSH" "$APP_CONFIGURATION" "$(device_list)"
	printf 'then restarts both muxes. Every pane listed above will be killed; the panes are listed again, and you\n'
	printf 'confirm once more, right before the restarts. Type "upgrade" to continue: '
	read -r answer
	[[ $answer == upgrade ]] || die "aborted; nothing was changed"
}

# Asks again right before steps 3 and 4, under a fresh pane listing: step 2 can
# wait up to 2 h for the build lock, and panes started meanwhile die too (§9).
confirm_restart() {
	if ((DRY_RUN)); then
		printf '[dry-run] ask for confirmation again: type "restart" to continue\n'
		return
	fi
	local answer=
	printf '\nWezTerm %s is installed on %s and the Mac, and iWez on %s.\n' "$TARGET_VERSION" "$IWEZ_REMOTE_SSH" "$(device_list)"
	printf 'Steps 3 and 4 restart both muxes. Every pane listed above will be killed. Type "restart" to continue: '
	read -r answer || true
	[[ $answer == restart ]] ||
		die "aborted. Steps 3 and 4 did not run: both muxes keep running the WezTerm they started with; rerun the upgrade to restart them."
}

# The --app-only confirmation; --yes skips it.
confirm_app_only() {
	local plan
	plan="rebuild and reinstall iWez ($APP_CONFIGURATION) on $(device_list)"
	if ((ASSUME_YES)); then
		say "$plan (--yes: no confirmation)"
		return
	fi
	if ((DRY_RUN)); then
		printf '[dry-run] ask for confirmation: %s; type "reinstall" to continue\n' "$plan"
		return
	fi
	local answer
	printf '\nThis will %s. Type "reinstall" to continue: ' "$plan"
	read -r answer
	[[ $answer == reinstall ]] || die "aborted; nothing was changed"
}

# Prints the script that runs on the remote host for step 1: unhold -> apt install -> hold
# (DESIGN §8.2 step 3). The three commands run in their own session (setsid,
# nohup, stdio in files), so a dropped ssh connection cannot stop them between
# unhold and hold; an EXIT trap re-holds the package when apt fails or the job is
# terminated. The ssh session only follows the log and reports the result. On
# success it keeps the deb, named after $TARGET_VERSION, for a rollback.
remote_install_script() {
	local dir version downgrade=
	dir=$(printf '%q' "$1")
	version=$(printf '%q' "$TARGET_VERSION")
	if ((ALLOW_DOWNGRADES)); then downgrade=' --allow-downgrades'; fi
	cat <<EOF
dir=$dir
cat >"\$dir/install.sh" <<'INSTALL'
set -u
hold() { sudo -n apt-mark hold wezterm-nightly || echo "upgrade-wezterm: apt-mark hold FAILED" >&2; }
trap hold EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
cd "\$(dirname "\$0")"
sudo -n apt-mark unhold wezterm-nightly
sudo -n apt install -y$downgrade ./$DEB_NAME
INSTALL
: >"\$dir/install.log"
setsid nohup bash "\$dir/install.sh" >"\$dir/install.log" 2>&1 </dev/null &
pid=\$!
tail -n +1 -f --pid="\$pid" "\$dir/install.log"
status=0
wait "\$pid" || status=\$?
if ! apt-mark showhold | grep -x wezterm-nightly >/dev/null; then
	echo "upgrade-wezterm: wezterm-nightly is NOT on hold; run: sudo apt-mark hold wezterm-nightly" >&2
	exit 1
fi
if [ "\$status" -ne 0 ]; then
	echo "upgrade-wezterm: apt install failed (\$status); log kept in \$dir/install.log" >&2
	exit "\$status"
fi
keep=\$HOME/.local/share/iwez/wezterm/wezterm-nightly_$version.deb
mkdir -p "\$(dirname "\$keep")"
cp "\$dir/$DEB_NAME" "\$keep"
echo "installed deb kept as \$keep"
rm -rf "\$dir"
EOF
}

# Step 1a (DESIGN §8.2 step 3).
install_on_remote() {
	say "step 1: install $DEB_NAME on $IWEZ_REMOTE_SSH"
	REMOTE_INSTALL_STARTED=1
	local status=0
	run_on_remote "unhold, install, hold (detached from this ssh session)" "$(remote_install_script "$REMOTE_DEB_DIR")" || status=$?
	if ((status == 255)); then
		die "the ssh connection to $IWEZ_REMOTE_SSH failed during step 1. If the install had started, it keeps running there, detached from ssh; its log is $REMOTE_DEB_DIR/install.log. The Mac and both muxes are unchanged. Rerun the upgrade once that install has ended."
	elif ((status)); then
		die "step 1 failed on $IWEZ_REMOTE_SSH (exit $status, see above). The Mac and both muxes are unchanged."
	fi
	if ((!DRY_RUN)); then
		local installed
		installed=$(ssh -o BatchMode=yes "$IWEZ_REMOTE_SSH" "$REMOTE_WEZTERM --version" </dev/null | awk '{print $2}')
		[[ $installed == "$TARGET_VERSION" ]] || die "$IWEZ_REMOTE_SSH reports $installed after the install, expected $TARGET_VERSION"
	fi
}

# Copies the new app next to the installed one as $MAC_APP.new and checks its
# version, before anything changes on the remote host: a full disk or a bad bundle then
# stops the run with both hosts untouched. A $MAC_APP.new left by an interrupted
# run is removed first, because ditto merges into an existing directory.
stage_mac_app() {
	say "stage $NEW_MAC_APP as $MAC_APP.new"
	MAC_APP_STAGED=1
	run rm -rf "$MAC_APP.new"
	run ditto "$NEW_MAC_APP" "$MAC_APP.new"
	if ((!DRY_RUN)); then
		local staged
		staged=$("$MAC_APP.new/Contents/MacOS/wezterm" --version | awk '{print $2}')
		[[ $staged == "$TARGET_VERSION" ]] || die "$MAC_APP.new reports $staged after the copy, expected $TARGET_VERSION"
	fi
}

# Step 1b (DESIGN §8.1 step 5): replace the hand-copied bundle with the one
# stage_mac_app staged; the running GUI keeps its old binaries mapped until step
# 4 restarts it.
install_on_mac() {
	say "step 1: install $NEW_MAC_APP as $MAC_APP"
	local previous="<installed version>" backup
	if ((!DRY_RUN)); then
		previous=$("$MAC_APP/Contents/MacOS/wezterm" --version | awk '{print $2}')
	fi
	backup=$MAC_KEEP_DIR/WezTerm-$previous.app
	# With this version already kept (a rerun), the replaced copy adds nothing.
	[[ ! -e $backup ]] || backup=$WORK_DIR/WezTerm-$previous.app
	run mkdir -p "$MAC_KEEP_DIR"
	run mv "$MAC_APP" "$backup"
	if ! run mv "$MAC_APP.new" "$MAC_APP"; then
		mv "$backup" "$MAC_APP" ||
			die "could not move $MAC_APP.new into place, nor the previous app back: move $backup to $MAC_APP yourself. $IWEZ_REMOTE_SSH already has WezTerm $TARGET_VERSION; steps 2-4 did not run."
		die "could not move $MAC_APP.new into place; the previous app is back at $MAC_APP. $IWEZ_REMOTE_SSH already has WezTerm $TARGET_VERSION, the Mac keeps its old one; steps 2-4 did not run. Fix the cause and rerun the upgrade."
	fi
	if ((!DRY_RUN)); then
		local installed
		installed=$("$MAC_APP/Contents/MacOS/wezterm" --version | awk '{print $2}')
		[[ $installed == "$TARGET_VERSION" ]] || die "$MAC_APP reports $installed after the install, expected $TARGET_VERSION"
		if [[ $backup == "$MAC_KEEP_DIR"/* ]]; then
			say "previous app (WezTerm $previous) kept at $backup"
		else
			say "WezTerm $previous is already kept in $MAC_KEEP_DIR; the replaced copy stays at $backup until this Mac's temporary files are cleaned"
		fi
	fi
}

# Prints key $2 of the Info.plist of app bundle $1.
plist_value() {
	plutil -extract "$2" raw -o - "$1/Info.plist"
}

# Compares the iWez that `devicectl device info apps` lists in JSON file $2 with
# the build: version $3, build number $4, and the installationURL that
# `devicectl device install app` reported in JSON file $1 (every install gets a
# fresh location, so a match proves the listed app is the one just installed).
# devicectl writes a URL either as a string or as {"relative": <string>}.
# Prints "<version> (<build>) at <url>" and succeeds, or prints why not and fails.
installed_app_verdict() {
	BUNDLE_ID=$APP_BUNDLE_ID BUILT_VERSION=$3 BUILT_BUILD=$4 /usr/bin/perl -MJSON::PP -e '
		sub load { open my $f, "<", $_[0] or die "cannot read $_[0]\n"; local $/; decode_json(<$f>) }
		sub url_string {
			my ($url) = @_;
			return ref $url eq "HASH" ? $url->{relative} : ref $url ? undef : $url;
		}
		# The first value of key $key anywhere in $node, depth first.
		sub find_key {
			my ($node, $key) = @_;
			if (ref $node eq "HASH") {
				return $node->{$key} if defined $node->{$key};
				for (values %$node) { my $v = find_key($_, $key); return $v if defined $v }
			} elsif (ref $node eq "ARRAY") {
				for (@$node) { my $v = find_key($_, $key); return $v if defined $v }
			}
			return undef;
		}
		my $installed_at = url_string(find_key(load($ARGV[0]), "installationURL"))
			// die "the install output names no installationURL ($ARGV[0])\n";
		my @apps = grep { ($_->{bundleIdentifier} // "") eq $ENV{BUNDLE_ID} } @{load($ARGV[1])->{result}{apps} // []};
		die "$ENV{BUNDLE_ID} is not installed\n" unless @apps;
		die scalar(@apps) . " apps are $ENV{BUNDLE_ID}\n" if @apps > 1;
		my $app = $apps[0];
		my ($version, $build, $url) = map { $_ // "(none)" } $app->{version}, $app->{bundleVersion}, url_string($app->{url});
		my @differences;
		push @differences, "version $version, built $ENV{BUILT_VERSION}" if $version ne $ENV{BUILT_VERSION};
		push @differences, "build $build, built $ENV{BUILT_BUILD}" if $build ne $ENV{BUILT_BUILD};
		push @differences, "installed at $url, the install went to $installed_at" if $url ne $installed_at;
		die join("; ", @differences) . "\n" if @differences;
		print "$version ($build) at $url\n";
	' "$1" "$2" 2>&1
}

# Installs app $3 on device $1 (named $2), then checks that the device runs it:
# version $4 and build $5, at the location the install reported. Keeps devicectl's
# JSON output in directory $6. Prints PASS or FAIL for the device.
install_and_verify_app() {
	local udid=$1 label app=$3 version=$4 build=$5 out=$6 verdict
	label=$(device_label "$1" "$2")
	local install_json=$out/install-$udid.json apps_json=$out/apps-$udid.json
	if ! run xcrun devicectl device install app --device "$udid" "$app" --timeout 600 --json-output "$install_json"; then
		printf 'FAIL %s: xcrun devicectl device install app failed\n' "$label"
		return 1
	fi
	if ! run xcrun devicectl device info apps --device "$udid" --bundle-id "$APP_BUNDLE_ID" --timeout 60 --json-output "$apps_json" -q; then
		printf 'FAIL %s: xcrun devicectl device info apps failed\n' "$label"
		return 1
	fi
	if ((DRY_RUN)); then
		printf '[dry-run] check that %s lists %s version %s build %s at the installationURL in %s; print PASS or FAIL\n' \
			"$label" "$APP_BUNDLE_ID" "$version" "$build" "$install_json"
		return 0
	fi
	if verdict=$(installed_app_verdict "$install_json" "$apps_json" "$version" "$build"); then
		printf 'PASS %s: iWez %s\n' "$label" "$verdict"
	else
		printf 'FAIL %s: %s\n' "$label" "$verdict"
		return 1
	fi
}

# Stops the run after step 2 failed.
app_step_failed() {
	APP_STEP_FAILED=1
	if ((APP_ONLY)); then
		die "$1"
	fi
	die "$1. Steps 3 and 4 did not run: both muxes keep running the WezTerm they started with; rerun the upgrade once the app installs."
}

# Step 2 (DESIGN §9, §10.4): builds the signed device app (make ios-device, which
# takes the build lock and rebuilds the Rust core when it is stale), installs it
# on each chosen device, and checks that each device runs it.
rebuild_and_reinstall_app() {
	local app=$REPO_ROOT/ios/build/DerivedData/Build/Products/$APP_CONFIGURATION-iphoneos/iWez.app
	local out=${WORK_DIR:-<work dir>}/app version build identifier
	say "step 2: rebuild iWez ($APP_CONFIGURATION) and reinstall it on $(device_list)"
	run make -C "$REPO_ROOT" ios-device CONFIGURATION="$APP_CONFIGURATION" ||
		app_step_failed "the app build failed (make ios-device CONFIGURATION=$APP_CONFIGURATION)"
	if ((DRY_RUN)); then
		printf '[dry-run] read CFBundleIdentifier, CFBundleShortVersionString and CFBundleVersion from %s/Info.plist\n' "$app"
		version="<version>"
		build="<build>"
	else
		[[ -d $app ]] || app_step_failed "the build produced no $app"
		identifier=$(plist_value "$app" CFBundleIdentifier) || app_step_failed "cannot read $app/Info.plist"
		[[ $identifier == "$APP_BUNDLE_ID" ]] || app_step_failed "$app is $identifier, not $APP_BUNDLE_ID"
		version=$(plist_value "$app" CFBundleShortVersionString) || app_step_failed "$app/Info.plist has no CFBundleShortVersionString"
		build=$(plist_value "$app" CFBundleVersion) || app_step_failed "$app/Info.plist has no CFBundleVersion"
		mkdir -p "$out"
		say "built iWez $version ($build): $app"
	fi
	local i failed=
	for ((i = 0; i < ${#DEVICE_UDIDS[@]}; i++)); do
		install_and_verify_app "${DEVICE_UDIDS[i]}" "${DEVICE_NAMES[i]}" "$app" "$version" "$build" "$out" ||
			failed+=${failed:+, }$(device_label "${DEVICE_UDIDS[i]}" "${DEVICE_NAMES[i]}")
	done
	[[ -z $failed ]] || app_step_failed "step 2 failed on $failed (devicectl output kept in $out)"
}

# Prints the script that runs on the remote host for step 3 (DESIGN §8.2 step 1, §9).
# Only the server behind the real socket is touched: the systemd --user unit, if
# installed, owns it; otherwise the daemonized server named in
# $XDG_RUNTIME_DIR/wezterm/pid is stopped (throwaway servers have their own pid
# files). Without the unit no server is started: the remote host's mux starts again when
# the Mac GUI next connects to its domain for the remote host (§8.2 step 1).
remote_restart_script() {
	cat <<EOF
unit=$REMOTE_MUX_UNIT
pid_file=\${XDG_RUNTIME_DIR:?}/wezterm/pid
restarted=0
if systemctl --user is-active --quiet "\$unit"; then
	systemctl --user restart "\$unit"
	restarted=1
else
	pid=\$(cat "\$pid_file" 2>/dev/null || true)
	executable=\$(readlink "/proc/\$pid/exe" 2>/dev/null || true)
	# After the install the running server's binary shows as "... (deleted)".
	if [ -n "\$pid" ] && [ "\${executable% (deleted)}" = /usr/bin/wezterm-mux-server ]; then
		kill "\$pid"
		for _ in \$(seq 50); do
			[ -e "/proc/\$pid" ] || break
			sleep 0.2
		done
		if [ -e "/proc/\$pid" ]; then
			echo "upgrade-wezterm: wezterm-mux-server \$pid did not exit within 10 s" >&2
			exit 1
		fi
		echo "stopped wezterm-mux-server \$pid"
	else
		echo "no wezterm-mux-server behind \$pid_file"
	fi
	if systemctl --user is-enabled --quiet "\$unit" 2>/dev/null; then
		systemctl --user start "\$unit"
		restarted=1
	else
		echo "no systemd --user unit \$unit: the remote host's mux starts again when the Mac GUI next connects to its domain for the remote host."
		echo "Install the DESIGN §8.2 step 1 unit to make this step a restart."
	fi
fi
if [ "\$restarted" -eq 1 ]; then
	for _ in \$(seq 25); do
		env -u SSH_AUTH_SOCK -u WEZTERM_UNIX_SOCKET $REMOTE_WEZTERM cli --prefer-mux --no-auto-start list >/dev/null 2>&1 && break
		sleep 0.2
	done
	env -u SSH_AUTH_SOCK -u WEZTERM_UNIX_SOCKET $REMOTE_WEZTERM cli --prefer-mux --no-auto-start list >/dev/null
	echo "mux on \$(hostname) is up"
fi
EOF
}

# Step 3.
restart_remote_mux() {
	say "step 3: restart the mux on $IWEZ_REMOTE_SSH (kills its panes)"
	run_on_remote "stop wezterm-mux-server; restart it through its systemd --user unit, if installed" "$(remote_restart_script)"
}

# Waits up to $2 seconds for every process named $1 to exit.
wait_for_mac_exit() {
	local name=$1 seconds=$2 i
	for ((i = 0; i < seconds * 5; i++)); do
		[[ -z $(mac_pids "$name") ]] && return 0
		sleep 0.2
	done
	return 1
}

# Waits up to $2 seconds for process $1 to exit.
wait_for_pid_exit() {
	local pid=$1 seconds=$2 i
	for ((i = 0; i < seconds * 5; i++)); do
		kill -0 "$pid" 2>/dev/null || return 0
		sleep 0.2
	done
	return 1
}

# Stops the daemonized wezterm-mux-server named in pid file $1, if it runs, and
# waits until it has exited.
stop_mac_mux_server() {
	local pid_file=$1 pid
	pid=$(cat "$pid_file" 2>/dev/null || true)
	[[ -n $pid ]] || return 0
	[[ $(mac_executable "$pid") == */wezterm-mux-server ]] || return 0
	kill "$pid"
	wait_for_pid_exit "$pid" 10 || die "wezterm-mux-server $pid did not exit within 10 s"
	say "stopped wezterm-mux-server $pid"
}

# Step 4 (DESIGN §9, §8.1): last, because it can kill the terminal that started
# this script if the pane check above was bypassed. Before §8.1 the Mac's mux is
# the GUI itself; after it, a unix-domain wezterm-mux-server that the GUI starts
# (or a LaunchAgent supervises).
restart_mac_mux() {
	say "step 4: restart the Mac's WezTerm GUI and mux (kills its local panes)"
	if ((DRY_RUN)); then
		printf "[dry-run] osascript -e 'quit app \"WezTerm\"' and wait for wezterm-gui to exit\n"
		printf '[dry-run] if LaunchAgent %s is loaded: launchctl kickstart -k gui/%s/%s\n' \
			"$MAC_MUX_LAUNCH_AGENT" "$(id -u)" "$MAC_MUX_LAUNCH_AGENT"
		printf '[dry-run] otherwise stop the wezterm-mux-server named in %s (if any) and wait for it to exit\n' "$MAC_MUX_PID_FILE"
		printf '[dry-run] open -a %s\n' "$MAC_APP"
		return
	fi
	if [[ -n $(mac_pids wezterm-gui) ]]; then
		osascript -e 'quit app "WezTerm"' || true
		until wait_for_mac_exit wezterm-gui 30; do
			printf 'WezTerm is still running (answer its quit prompt, or quit it yourself). Press Return to keep waiting: '
			read -r _
		done
	fi
	if launchctl print "gui/$(id -u)/$MAC_MUX_LAUNCH_AGENT" >/dev/null 2>&1; then
		launchctl kickstart -k "gui/$(id -u)/$MAC_MUX_LAUNCH_AGENT"
	else
		# A daemonized server behind the real socket, started by the GUI's
		# `connect unix`; the relaunched GUI starts the new one.
		stop_mac_mux_server "$MAC_MUX_PID_FILE"
	fi
	open -a "$MAC_APP" || die "could not launch $MAC_APP; start WezTerm yourself"
	say "WezTerm $TARGET_VERSION relaunched on the Mac"
}

main() {
	parse_args "$@"
	preflight
	trap cleanup EXIT
	if ((DRY_RUN)); then
		say "dry run: nothing below is executed"
	else
		WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/wezterm-upgrade.XXXXXX")
	fi
	select_devices
	if ((APP_ONLY)); then
		confirm_app_only
		rebuild_and_reinstall_app
		say "done: iWez ($APP_CONFIGURATION) on $(device_list)"
		return
	fi
	prepare_mac_app
	stage_deb_on_remote
	check_versions
	stage_mac_app
	list_panes
	confirm
	install_on_remote
	install_on_mac
	rebuild_and_reinstall_app
	list_panes
	confirm_restart
	restart_remote_mux
	restart_mac_mux
	say "done: WezTerm $TARGET_VERSION on $IWEZ_REMOTE_SSH and the Mac; iWez ($APP_CONFIGURATION) on $(device_list)"
}

main "$@"
