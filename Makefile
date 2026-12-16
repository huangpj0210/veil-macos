# Veil developer entry points. Every Swift module, executable and test target
# lives in the root Package.swift (one build graph, one lockfile); the Mac app
# is assembled with XcodeGen + xcodebuild. See AGENTS.md for what each step guarantees.

DEV_DATA ?= /tmp/veil-dev
DEV_SOCKET ?= /tmp/veil-dev.sock
# Every import must be a declared dependency, so the module rules hold at build time.
SWIFT_FLAGS := --explicit-target-dependency-import-check error

.PHONY: all build test check proto project app run-host cli-dev clean browser

all: build test check

build:
	swift build $(SWIFT_FLAGS) --build-tests

test:
	swift test $(SWIFT_FLAGS)

check:
	Scripts/check-architecture.sh
	Scripts/check-i18n.py
	Scripts/check-proto.sh
	Scripts/check-pseudoloc.py

proto:
	Scripts/gen-proto.sh

# The CEF browser kernel (veil-browser.app) into .build/browser/; fetches the pinned CEF once.
browser:
	Scripts/build-browser.sh

# The generated project embeds the kernel bundle, so it must exist first.
project: browser
	Scripts/setup-sparkle.sh
	xcodegen generate

app: project
	xcodebuild -project Veil.xcodeproj -scheme VeilMac -configuration Debug -derivedDataPath .build/xcode -destination 'platform=macOS,arch=$(shell uname -m)' build

# A development host with its own data, worktrees and socket; never touches ~/.veil.
run-host:
	swift build $(SWIFT_FLAGS) --product veild
	.build/debug/veild --data-dir $(DEV_DATA) --socket $(DEV_SOCKET) $(if $(wildcard .build/browser/veil-browser.app),--browser .build/browser/veil-browser.app)

# Prints the environment line that points `veil` and the app at the dev host.
cli-dev:
	@echo "export VEIL_SOCKET=$(DEV_SOCKET)"

clean:
	rm -rf .build Veil.xcodeproj
