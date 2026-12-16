#!/bin/bash
# Exercise the Release launcher and bundled daemon with no login item or user data.
set -euo pipefail
cd "$(dirname "$0")/../.."
products="$PWD/.build/xcode-$(uname -m)/Build/Products/Release"
source="${1:-$products/Veil.app}/Contents"
version=$(plutil -extract CFBundleShortVersionString raw "$source/Info.plist")
work=$(mktemp -d /tmp/veil-host.XXXXXX)
trap 'rm -rf "$work"' EXIT
app="$work/Check.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources" "$work/home"
cp "$source/MacOS/veild" "$app/MacOS/"
cp "$source/Resources/veil-host-build" "$app/Resources/"
echo '{"CFBundleIdentifier":"local.veil.launch-check","CFBundleExecutable":"Check","CFBundlePackageType":"APPL"}' |
  plutil -convert xml1 -o "$app/Info.plist" -
swiftc -swift-version 6 -parse-as-library -I "$products" \
  Apps/VeilMac/Sources/HostLauncher.swift Scripts/HostLaunchCheck/Check.swift \
  "$products"/{VeilClientRuntime,VeilProtocol,VeilTransport,SwiftProtobuf,VeilMedia}.o \
  -o "$app/MacOS/Check"
unset VEIL_SOCKET
for run in 1 2; do
  CFFIXED_USER_HOME="$work/home" HOME="$work/home" "$app/MacOS/Check" "$work/home" "$version"
done
