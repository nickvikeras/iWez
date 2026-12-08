#!/bin/bash
# Lists every file that records a session with a mux outside the throwaway namespace: any
# `socket=<path>` whose path does not start with /tmp/iwez- (or /private/tmp/iwez-). App logs
# (`IWEZ config … socket=`) and PDU traces (`# session start … socket=`) carry that field, so a
# log or trace of the user's real mux is always caught. The rules keep such artifacts out of git.
#
#   scripts/real-mux-guard.sh FILE|DIR…     prints offending files, one per line; exit 1 if any
#
# scripts/device-session.sh writes real socket paths in its repository summaries as
# `socket=<real-mux>`, which passes; there is no other exception.
set -uo pipefail
[ $# -gt 0 ] || { echo "usage: $0 FILE|DIR…" >&2; exit 2; }
found=0
while IFS= read -r -d '' f; do
  if perl -ne 'while (/socket=(\S+)/g) { $bad = 1 if $1 !~ m{^((/private)?/tmp/iwez-|<real-mux>)} } END { exit($bad ? 0 : 1) }' "$f" 2>/dev/null
  then
    echo "$f"
    found=1
  fi
done < <(find "$@" -type f -print0)
exit $found
