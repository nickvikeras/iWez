#!/usr/bin/env bash
# Tests scripts/build-lock.sh (DESIGN §9.1: one heavy build at a time) on a private lock file,
# never the shared /tmp/iwez-build.lock: IWEZ_BUILD_LOCK_FILE points the script at it.
#
# The command build-lock.sh runs probes the lock itself (`lockf -t 0`: exit 75 while another
# process holds it), so each case shows whether the lock was held while the command ran:
#   - run plainly, the script takes the lock;
#   - under a real `lockf … LOCK …` ancestor, it runs the command directly (no wait on its own
#     ancestor's lock) and the lock stays held;
#   - under a shell whose argv only mentions lockf and the lock (a command line that ran lockf
#     earlier), it still takes the lock: only an ancestor whose argv[0] is lockf holds it.
#
# Usage: scripts/test-build-lock.sh [SCRIPT]   (default: scripts/build-lock.sh)
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=${1:-$HERE/build-lock.sh}
[[ -f $SCRIPT ]] || { echo "no such script: $SCRIPT" >&2; exit 2; }

T=$(mktemp -d /tmp/iwez-build-lock-test.XXXXXX)
trap 'rm -rf "$T"' EXIT
LOCK=$T/build.lock
export IWEZ_BUILD_LOCK_FILE=$LOCK
unset IWEZ_BUILD_LOCKED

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

# The command build-lock.sh runs: "held" when another process holds LOCK, else "free"; plus
# what IWEZ_BUILD_LOCKED says.
PROBE=$T/probe.sh
cat >"$PROBE" <<EOF
#!/bin/sh
if lockf -k -t 0 "$LOCK" true 2>/dev/null; then state=free; else state=held; fi
echo "\$state locked_env=\${IWEZ_BUILD_LOCKED:-unset}"
EOF
chmod +x "$PROBE"

# Runs "$@" for at most 20 s (a script waiting on its own ancestor's lock would hang).
bounded() {
	perl -e 'alarm shift; exec @ARGV or exit 127' 20 "$@"
}

out=$(bounded "$SCRIPT" "$PROBE")
check "plain run takes the lock (got: $out)" [ "$out" = "held locked_env=1" ]

out=$(bounded lockf -k -t 5 "$LOCK" /bin/bash -c '"$0" "$1"' "$SCRIPT" "$PROBE")
check "under a lockf ancestor holding it, runs directly without waiting (got: $out)" [ "$out" = "held locked_env=1" ]

# A shell whose argv names /usr/bin/lockf and the lock, but which holds nothing: the lockf in
# its command line has already exited when build-lock.sh starts.
out=$(bounded /bin/bash -c "/usr/bin/lockf -k -t 5 $LOCK true; \"\$0\" \"\$1\"; :" "$SCRIPT" "$PROBE")
check "an ancestor that only mentions lockf and the lock does not count (got: $out)" [ "$out" = "held locked_env=1" ]

# A process named lockf-wrapper whose argv carries the lock (the trailing `:` keeps it alive as
# the script's parent).
WRAPPED='exec -a lockf-wrapper /bin/bash -c "\"\$0\" \"\$1\"; :" "$0" "$1" "$2" end'
out=$(bounded /bin/bash -c "$WRAPPED" "$SCRIPT" "$PROBE" "$LOCK")
check "an ancestor named lockf-something does not count (got: $out)" [ "$out" = "held locked_env=1" ]

out=$(IWEZ_BUILD_LOCKED=1 bounded "$SCRIPT" "$PROBE")
check "IWEZ_BUILD_LOCKED=1 runs directly (got: $out)" [ "$out" = "free locked_env=1" ]

bounded "$SCRIPT" >/dev/null 2>&1
check "no command: usage, exit 2" [ $? -eq 2 ]

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
