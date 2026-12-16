#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
arch="${1:?Expected arm64 or x86_64}"
version="${2:?Expected a version like 0.1.0}"
[[ "$arch" == arm64 || "$arch" == x86_64 ]] || exit 2
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || exit 2

# CI restores the signed browser bundle on an exact cache hit.
browser=.build/browser/veil-browser.app
if [[ "${BROWSER_CACHE_HIT:-false}" != true ]]; then
  ARCH="$arch" Scripts/build-browser.sh
fi
lipo "$browser/Contents/MacOS/veil-browser" -verify_arch "$arch"
codesign --verify --deep --strict "$browser"
Scripts/setup-sparkle.sh
xcodegen generate
lock_dir=Veil.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
mkdir -p "$lock_dir"
cp Package.resolved "$lock_dir/"
derived=".build/xcode-$arch"
xcodebuild -quiet -project Veil.xcodeproj -scheme VeilMac -configuration Release \
  -derivedDataPath "$derived" -destination 'generic/platform=macOS' \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
  ARCHS="$arch" ONLY_ACTIVE_ARCH=NO MARKETING_VERSION="$version" \
  CURRENT_PROJECT_VERSION="$version" VEIL_UPDATE_ARCH="$arch" \
  VEIL_RELEASE_REPOSITORY="${GITHUB_REPOSITORY:-veildawn/veil-macos}" build

app="$derived/Build/Products/Release/Veil.app"
# Incremental Xcode builds can update SwiftPM resource plists after sealing
# the app. Seal only the outer bundle, preserving the helpers' entitlements.
codesign --force --sign - --options runtime --timestamp=none --entitlements Apps/VeilMac/AdHoc.entitlements "$app"
codesign --verify --deep --strict --verbose=2 "$app"
contents="$app/Contents"
for binary in "$contents"/MacOS/{Veil,veild,veil-browser} \
  "$contents"/Frameworks/*.app/Contents/MacOS/* \
  "$contents/Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework"; do
  lipo "$binary" -verify_arch "$arch"
done
[[ "$(plutil -extract CFBundleShortVersionString raw "$contents/Info.plist")" == "$version" ]]

mkdir -p dist
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Veil.app"
ln -s /Applications "$stage/Applications"
image="dist/Veil-$version-$arch.dmg"
hdiutil create -ov -volname Veil -srcfolder "$stage" -fs HFS+ -format UDZO "$image"
hdiutil verify "$image"
