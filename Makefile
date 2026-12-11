# Veil developer entry points. Packages build with SwiftPM; the Mac app with
# XcodeGen + xcodebuild. See AGENTS.md for what each step guarantees.

KIT := Packages/VeilKit
HOSTKIT := Packages/VeilHostKit
DEV_DATA ?= /tmp/veil-dev
DEV_SOCKET ?= /tmp/veil-dev.sock

.PHONY: all build test check proto project app run-host cli-dev clean browser

all: build test check

build:
	swift build --package-path $(KIT)
	swift build --package-path $(HOSTKIT)
	swift build --package-path Apps/VeilHost
	swift build --package-path Apps/VeilCLI

test:
	swift test --package-path $(KIT)
	swift test --package-path $(HOSTKIT)

check:
	Scripts/check-architecture.sh
	Scripts/check-i18n.py
	Scripts/check-proto.sh

proto:
	Scripts/gen-proto.sh

# The CEF browser kernel (veil-browser.app) into .build/browser/; fetches the pinned CEF once.
browser:
	Scripts/build-browser.sh

# The generated project embeds the kernel bundle, so it must exist first.
project: browser
	xcodegen generate

app: project
	xcodebuild -project Veil.xcodeproj -scheme VeilMac -configuration Debug -derivedDataPath .build/xcode build

# A development host with its own data, worktrees and socket; never touches ~/.veil.
run-host:
	swift build --package-path Apps/VeilHost
	Apps/VeilHost/.build/debug/veild --data-dir $(DEV_DATA) --socket $(DEV_SOCKET) $(if $(wildcard .build/browser/veil-browser.app),--browser .build/browser/veil-browser.app)

# Prints the environment line that points `veil` and the app at the dev host.
cli-dev:
	@echo "export VEIL_SOCKET=$(DEV_SOCKET)"

clean:
	rm -rf .build $(KIT)/.build $(HOSTKIT)/.build Apps/VeilHost/.build Apps/VeilCLI/.build Veil.xcodeproj
