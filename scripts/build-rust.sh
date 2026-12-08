#!/usr/bin/env bash
# Rust build pipeline (DESIGN §4.1, §9).
#   scripts/build-rust.sh ios    make core: both iOS slices, Swift bindings, IWezCore.xcframework
#   scripts/build-rust.sh host   macOS harness bins (iwez-mux-host, iwez-core-cli, iwez-golden)
#
# §4.1 build rules: the four workspace crates build in ONE cargo invocation per target (features
# unify once, so the WezTerm tree compiles once per target); uniffi-bindgen builds separately with
# its own CARGO_TARGET_DIR so `uniffi/cli` never unifies into the core.
#
# This script does not take the build lock; `make` wraps it in scripts/build-lock.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

JOBS="${BUILD_JOBS:-2}"
export CARGO_BUILD_JOBS="$JOBS" NUM_JOBS="$JOBS" MAKEFLAGS="-j$JOBS" CMAKE_BUILD_PARALLEL_LEVEL="$JOBS"
export IPHONEOS_DEPLOYMENT_TARGET=27.0

LIB=libiwez_core.a
FFI_MODULE=iwez_coreFFI
GEN="$ROOT/ios/IWezCoreSwift/Generated"
XCFRAMEWORK="$ROOT/ios/build/IWezCore.xcframework"
STAMP="$ROOT/ios/build/core.stamp"
IOS_TARGETS=(aarch64-apple-ios aarch64-apple-ios-sim)

step() { printf '==> %s\n' "$*" >&2; }

ios_slices() {
  for t in "${IOS_TARGETS[@]}"; do
    step "cargo build --release --target $t (iwez-proto, iwez-mux, iwez-core)"
    cargo build --release --locked --target "$t" --lib -p iwez-proto -p iwez-mux -p iwez-core
  done
}

bindings() {
  step "uniffi-bindgen (library mode, own target dir)"
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/iwez-bindgen.XXXXXX")"
  CARGO_TARGET_DIR="$ROOT/target-bindgen" cargo run --release --locked -p uniffi-bindgen -- \
    "$ROOT/target/aarch64-apple-ios-sim/release/$LIB" "$tmp" --swift-sources --headers
  rm -rf "$GEN"
  mkdir -p "$GEN/Sources" "$GEN/include"
  mv "$tmp"/*.swift "$GEN/Sources/"
  mv "$tmp"/*.h "$GEN/include/"
  rm -rf "$tmp"
  cat > "$GEN/include/module.modulemap" <<EOF
module $FFI_MODULE {
    header "$FFI_MODULE.h"
    export *
}
EOF
}

xcframework() {
  step "xcodebuild -create-xcframework"
  rm -rf "$XCFRAMEWORK"
  mkdir -p "$(dirname "$XCFRAMEWORK")"
  local args=()
  for t in "${IOS_TARGETS[@]}"; do
    args+=(-library "$ROOT/target/$t/release/$LIB" -headers "$GEN/include")
  done
  xcodebuild -create-xcframework "${args[@]}" -output "$XCFRAMEWORK" >/dev/null
}

case "${1:-}" in
  ios)
    # core.stamp gets the time this build started, so `make core-if-stale` rebuilds after a
    # source edit made while the build was running.
    mkdir -p "$(dirname "$STAMP")"
    touch "$STAMP.building"
    "$ROOT/scripts/fetch-wezterm.sh"
    ios_slices
    bindings
    xcframework
    mv "$STAMP.building" "$STAMP"
    step "IWezCore.xcframework and bindings ready"
    ;;
  host)
    "$ROOT/scripts/fetch-wezterm.sh"
    step "cargo build --release (host: iwez-proto, iwez-mux, iwez-core, iwez-mux-host)"
    cargo build --release --locked -p iwez-proto -p iwez-mux -p iwez-core -p iwez-mux-host
    ;;
  *)
    echo "usage: $0 ios|host" >&2
    exit 2
    ;;
esac
