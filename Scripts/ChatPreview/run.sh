#!/bin/bash
# Run from any directory. No Veil.app, Host or persistent chat store.
set -euo pipefail
cd "$(dirname "$0")/../.."
swift build --disable-automatic-resolution --target VeilUI -j 4
prod="$PWD/.build/debug"
out=$(mktemp -d "$PWD/.build/chat-preview.XXXXXX")
mkdir -p "$out/home"
swiftc -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -I "$prod" \
    Scripts/ChatPreview/main.swift \
    "$prod"/{VeilUI,VeilClientRuntime,VeilProtocol,VeilTransport,VeilMedia,SwiftProtobuf}.o \
    -o "$out/ChatPreview"
mode=--interactive
if [[ ${1:-} == --render ]]; then
    mode="$out"
    echo "PNG output in $out"
fi
exec env -i PATH=/usr/bin:/bin HOME="$out/home" CFFIXED_USER_HOME="$out/home" \
    PACKAGE_RESOURCE_BUNDLE_PATH="$prod" /usr/bin/sandbox-exec \
    -D "DATA=$HOME/.veil" -D "KEYS=$HOME/Library/Keychains" \
    -p '(version 1)(allow default)(deny network*)(deny process-fork)
        (deny file-read* file-write* (subpath (param "DATA")) (subpath (param "KEYS")))' \
    "$out/ChatPreview" "$mode" -AppleLanguages '(zh-Hans)'
