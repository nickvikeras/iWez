# iWez build entry points (DESIGN §9, §9.1).
#
# Heavy builds take the shared build lock through scripts/build-lock.sh, which runs the command
# directly when it already runs under that lock (IWEZ_BUILD_LOCKED=1, or an ancestor
# `lockf … /tmp/iwez-build.lock`), so `lockf -k -t 7200 /tmp/iwez-build.lock make …` and nested
# targets (Xcode's pre-build `make core-if-stale`) do not wait on their own lock.
SHELL := /bin/bash
export CARGO_BUILD_JOBS ?= 2
export NUM_JOBS ?= 2

LOCK := $(CURDIR)/scripts/build-lock.sh

XCODEPROJ := ios/iWez.xcodeproj
DERIVED := ios/build/DerivedData
XCB := xcodebuild -project $(XCODEPROJ) -scheme iWez -derivedDataPath $(DERIVED) -jobs 2
CONFIGURATION ?= Debug

.PHONY: core core-if-stale host project ios ios-device run-sim golden test-throwaway test-swift ingest-probe

## Rust core for iOS: both slices, bindings, IWezCore.xcframework (scripts/build-rust.sh).
core:
	$(LOCK) scripts/build-rust.sh ios

## Xcode pre-build phase: `make core` only when Rust sources changed since the last core build
## started (build-rust.sh stamps its start time).
core-if-stale:
	@if [ ! -f ios/build/core.stamp ] || [ ! -d ios/build/IWezCore.xcframework ] || \
	   [ -n "$$(find Cargo.toml Cargo.lock crates patches -newer ios/build/core.stamp -type f -print -quit)" ]; then \
	  $(MAKE) --no-print-directory core; \
	else echo "core: up to date"; fi

## macOS harness bins: iwez-mux-host, iwez-core-cli, iwez-golden.
host:
	$(LOCK) scripts/build-rust.sh host

## xcodegen needs the generated glue sources (ios/IWezCoreSwift/Generated) to exist, so a fresh
## checkout or worktree builds the core first.
project: core-if-stale
	cd ios && xcodegen generate --quiet

## xcodegen + xcodebuild for the simulator.
ios: project
	$(LOCK) $(XCB) -configuration $(CONFIGURATION) -destination 'generic/platform=iOS Simulator' build

## Signed device build; the signing team comes from ios/Local.xcconfig (see ios/Local.xcconfig.example).
ios-device: project
	$(LOCK) $(XCB) -configuration $(CONFIGURATION) -destination 'generic/platform=iOS' \
	  -allowProvisioningUpdates -allowProvisioningDeviceRegistration build

## Build, then one whole simulator session under the simulator lock (§9.1). `host` first, so the
## session's fake codec server (iwez-mux-host --serve-fake-codec) is never a stale binary.
run-sim: ios host
	lockf -k -t 3600 /tmp/ios-simulator.lock scripts/sim-session.sh

.PHONY: run-sim-m1 run-sim-m3 device-m1 device-m3 device-benchmark

## Only the M1 legs of the simulator session (iPhone and iPad exercise), after the same builds.
run-sim-m1: ios host
	lockf -k -t 3600 /tmp/ios-simulator.lock scripts/sim-session.sh --m1-only

## Only the M3 legs of the simulator session (resize to phone on an iPhone, then an iPad), after the
## same builds (§10.6).
run-sim-m3: ios host
	lockf -k -t 3600 /tmp/ios-simulator.lock scripts/sim-session.sh --m3-only

## The M1 exercise on the attached test iPad against a throwaway on the remote Linux host (§10.4);
## the leg builds the signed Debug app itself. WHERE=mac uses a throwaway on this Mac's LAN instead.
device-m1:
	lockf -k -t 3600 /tmp/ios-device-ipad.lock scripts/device-session.sh m1 $(if $(WHERE),--where $(WHERE))

## The M3 exercise (resize to phone, §10.6) on the attached test iPad, or with DEVICE=phone on the iPhone
## (under its own lock); the leg builds the signed Debug app itself. Without WHERE each device keeps
## its own default (WHERE=remote on the iPad, WHERE=mac on the iPhone).
DEVICE ?= ipad
DEVICE_LOCK = $(if $(filter phone,$(DEVICE)),/tmp/ios-device-iphone.lock,/tmp/ios-device-ipad.lock)
device-m3:
	lockf -k -t 3600 $(DEVICE_LOCK) scripts/device-session.sh m3 --device $(DEVICE) $(if $(WHERE),--where $(WHERE))

## The renderer benchmark on the attached test iPad, from a signed Profile build the leg makes itself.
device-benchmark:
	lockf -k -t 3600 /tmp/ios-device-ipad.lock scripts/device-session.sh benchmark

## PaneFrame v3 golden vectors for the Swift decoder tests (§5). The workspace resolves path
## dependencies into vendor/wezterm, so it is fetched first.
golden:
	$(LOCK) scripts/fetch-wezterm.sh
	$(LOCK) cargo run -p iwez-proto --bin iwez-golden -- ios/Tests/Golden

## Throwaway mux + iwez-mux-host contract tests + PDU trace check (§9, §12.1).
## scripts/test-throwaway.sh refuses any socket path outside /tmp/iwez-, fetches vendor/wezterm and
## takes the lock per cargo call.
test-throwaway:
	scripts/test-throwaway.sh

## Swift tests of the four packages on macOS (§12.1: golden vectors, PaneRowStore, §7.1 names, key mapping …).
SWIFT_PACKAGES := IWezRender IWezModel IWezInput IWezUI
test-swift:
	@set -e; for p in $(SWIFT_PACKAGES); do \
	  echo "== swift test $$p"; \
	  (cd ios/Packages/$$p && $(LOCK) swift test --jobs 2); \
	done

## Read-only ingest probe (§4.5, §9): make ingest-probe SOCK=<socket> [HOST=<ssh host>] [SECS=60]
## Runs the M0 `iwez-mux-host --listen` probe with --no-client-id (read PDUs only, no subscriptions)
## and prints its `# listen summary … B/s` line. With HOST it first forwards the remote socket to
## /tmp/fwd-<host>.sock, never to a /tmp/iwez-* path (those are throwaways where more is allowed).
SECS ?= 60
ingest-probe:
	@[ -n "$(SOCK)" ] || { echo "usage: make ingest-probe SOCK=<mux socket> [HOST=<ssh host>] [SECS=60]" >&2; exit 2; }
	@P=target/release/iwez-mux-host; \
	[ -x $$P ] || { echo "$$P missing: make host" >&2; exit 1; }; \
	if [ -z "$(HOST)" ]; then \
	  $$P --no-client-id --listen --socket "$(SOCK)" --secs $(SECS) | grep '^# listen summary'; \
	else \
	  F=/tmp/fwd-$(HOST).sock; \
	  case "$$F" in /tmp/iwez-*) echo "refusing to forward to $$F" >&2; exit 1;; esac; \
	  ssh -f -N -o ExitOnForwardFailure=yes -o StreamLocalBindUnlink=yes -L "$$F:$(SOCK)" "$(HOST)" || exit 1; \
	  trap 'pkill -f "$$F:$(SOCK)"; rm -f "$$F"' EXIT; \
	  $$P --no-client-id --listen --socket "$$F" --secs $(SECS) | grep '^# listen summary'; \
	fi
