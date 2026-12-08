#!/bin/bash
# usage: scripts/build-lock.sh CMD [ARGS…]
# Runs CMD under the shared build lock /tmp/iwez-build.lock (DESIGN §9.1), with IWEZ_BUILD_LOCKED=1
# in its environment. When this process already runs under the lock, CMD runs directly: lockf
# would otherwise wait on the lock its own ancestor holds. That is the case when
# IWEZ_BUILD_LOCKED=1 is set, or when an ancestor process is `lockf … /tmp/iwez-build.lock …`
# (the form the agent rules prescribe, e.g. `lockf -k -t 7200 /tmp/iwez-build.lock make core`,
# or the same around xcodebuild, whose pre-build phase runs `make core-if-stale`). Only a lockf
# ancestor counts: another process whose argv merely mentions the lock does not hold it.
# IWEZ_BUILD_LOCK_FILE replaces the lock's path, for scripts/test-build-lock.sh only.
set -u
BUILD_LOCK=${IWEZ_BUILD_LOCK_FILE:-/tmp/iwez-build.lock}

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

[ $# -gt 0 ] || { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
if [ "${IWEZ_BUILD_LOCKED:-}" = 1 ] || holds_lock "$BUILD_LOCK"; then
  exec env IWEZ_BUILD_LOCKED=1 "$@"
fi
exec lockf -k -t 7200 "$BUILD_LOCK" env IWEZ_BUILD_LOCKED=1 "$@"
