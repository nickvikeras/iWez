#!/usr/bin/env bash
# DESIGN §4.2: WezTerm at the servers' revision, plus patches/wezterm-ios.patch, in vendor/wezterm
# (gitignored). The workspace depends on its crates by path.
#
# Idempotent: when vendor/wezterm is already at $REV with exactly the patch applied, it does nothing.
#
# Source of the clone, first match wins:
#   WEZTERM_SEED=<path or URL>   explicit; a local checkout containing $REV is cloned plainly, so
#                                vendor/wezterm has its own object store and no alternates link
#   $FORK_URL                    nickvikeras/wezterm: upstream WezTerm plus the fork's fixes
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REV=b8f0d52ef96f864fa7cecb5071d65e1a55be7867
FORK_URL=https://github.com/nickvikeras/wezterm
DEST="$ROOT/vendor/wezterm"
PATCH="$ROOT/patches/wezterm-ios.patch"

patched() {
  [ "$(git -C "$DEST" rev-parse HEAD 2>/dev/null)" = "$REV" ] || return 1
  git -C "$DEST" apply --check --reverse "$PATCH" 2>/dev/null || return 1
  # Nothing but the patch: the working tree diff equals the patch's file list.
  [ "$(git -C "$DEST" diff --name-only | sort)" = "$(git apply --numstat "$PATCH" | awk '{print $3}' | sort)" ]
}

if patched; then
  exit 0
fi

if [ ! -d "$DEST/.git" ]; then
  SEED="${WEZTERM_SEED:-}"
  mkdir -p "$ROOT/vendor"
  if [ -n "$SEED" ] && [ -d "$SEED" ]; then
    echo "fetch-wezterm: cloning $SEED (local) at $REV" >&2
    git clone -q --no-checkout "$SEED" "$DEST"
  else
    SEED="${SEED:-$FORK_URL}"
    echo "fetch-wezterm: cloning $SEED at $REV" >&2
    git clone -q --filter=blob:none --no-checkout "$SEED" "$DEST"
  fi
fi

# A checkout at another revision or with other local changes is reset to the pinned state.
git -C "$DEST" cat-file -e "$REV^{commit}" 2>/dev/null || git -C "$DEST" fetch -q "$FORK_URL" "$REV"
git -C "$DEST" checkout -q --force --detach "$REV"
git -C "$DEST" reset -q --hard "$REV"
git -C "$DEST" apply "$PATCH"
patched || { echo "fetch-wezterm: $DEST is not at $REV with exactly the patch applied" >&2; exit 1; }
echo "fetch-wezterm: $DEST at $(git -C "$DEST" rev-parse --short HEAD) + $(basename "$PATCH")" >&2
