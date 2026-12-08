#!/bin/bash
# usage: scripts/run-artifacts.sh root
#        scripts/run-artifacts.sh keep FROM TO
# Where session scripts put a run's output (sim-session.sh, device-session.sh; ui-tests.sh uses
# root only): every file goes to the run's artifacts directory, outside the repository, and only
# small evidence is copied into the run's directory under results/.
#   root  prints the artifacts root, $IWEZ_ARTIFACTS (default $IWEZ_RUN_DIR/m1-artifacts, with
#         IWEZ_RUN_DIR defaulting to ~/.local/state/iwez-run; callers set IWEZ_ARTIFACTS per
#         milestone; unset variables are filled from local.env, scripts/local-env.sh), after
#         creating it; each caller names its run's artifacts directory under it (sim-<stamp>,
#         device-<leg>-…-<stamp>, ui-tests-<mode>-<stamp>). Refuses (exit 2) a root inside this
#         repository.
#   keep  copies every regular file under FROM that is small evidence into TO, at the same path
#         relative to FROM, and prints how many it copied. Small evidence, by file name:
#           summary.txt *check*.txt *.check exercise-expected-*.txt keys-text.txt pdu-*.log
#         except files inside a pulled app container copy (a directory named *Documents), inside a
#         hidden directory, or inside a *.trace bundle (an Instruments recording). Everything else
#         (app and console logs, run.log, screenshots, mux samples, host-load samples, runningboard
#         logs, build/install/boot logs, devicectl output, JSON dumps) stays in FROM only.
# Exit 0 on success; 1 when a copy fails; 2 on usage or a refusal.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
# shellcheck source=/dev/null
. "$ROOT/scripts/local-env.sh"

usage() { sed -n '2,3p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# is_evidence REL: true when the file at path REL (relative to FROM) is small evidence.
is_evidence() {
  case /$1 in
    */.*/* | *Documents/* | *.trace/*) return 1 ;;
  esac
  case ${1##*/} in
    summary.txt | *check*.txt | *.check | exercise-expected-*.txt | keys-text.txt | pdu-*.log) return 0 ;;
  esac
  return 1
}

case ${1:-} in
  root)
    [ $# = 1 ] || usage
    dir=${IWEZ_ARTIFACTS:-${IWEZ_RUN_DIR:-$HOME/.local/state/iwez-run}/m1-artifacts}
    mkdir -p "$dir" || { echo "run-artifacts: cannot create $dir" >&2; exit 2; }
    dir=$(cd -P "$dir" && pwd)
    case $dir/ in "$ROOT"/*) echo "run-artifacts: REFUSED: the artifacts root $dir is inside the repository $ROOT" >&2; exit 2 ;; esac
    printf '%s\n' "$dir"
    ;;
  keep)
    [ $# = 3 ] || usage
    from=${2%/}
    to=${3%/}
    [ -d "$from" ] || { echo "run-artifacts: $from is not a directory" >&2; exit 2; }
    n=0
    while IFS= read -r -d '' f; do
      rel=${f#"$from"/}
      is_evidence "$rel" || continue
      mkdir -p "$to/$(dirname "$rel")"
      cp -p "$f" "$to/$rel"
      n=$((n + 1))
    done < <(find "$from" -type f -print0)
    echo "run-artifacts: kept $n evidence files of $from in $to"
    ;;
  *) usage ;;
esac
