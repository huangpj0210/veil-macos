#!/bin/bash
# Use the signed-in Xcode account for cloud-managed Developer ID and notarization.
set -euo pipefail
cd "$(dirname "$0")/.."
arch=${1:?arm64 or x86_64}
version=${2:?version}
[[ $arch == arm64 || $arch == x86_64 ]] || exit 2
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
team=${VEIL_TEAM_ID:?Set VEIL_TEAM_ID to the Apple Developer team}
product="$PWD/.build/xcode-$arch/Build/Products/Release/Veil.app"
plist="$product/Contents/Info.plist"
[[ $(plutil -extract CFBundleVersion raw "$plist") == "$version" ]]
[[ $(plutil -extract SUFeedURL raw "$plist") == "https://github.com/${GITHUB_REPOSITORY:-veildawn/veil-macos}/releases/latest/download/appcast-$arch.xml" ]]
lipo "$product/Contents/MacOS/Veil" -verify_arch "$arch"
codesign --verify --deep --strict "$product"
work="$PWD/.build/distribution/$version-$arch"
archive="$work/Veil.xcarchive"
app="$archive/Products/Applications/Veil.app"
if [[ ${3:-} != export ]]; then
  mkdir -p "$work"
  if [[ -e $archive ]]; then mv "$archive" "$work/Veil-$(date +%s).xcarchive"; fi
  ditto "$product" "$app"
  cp .build/update-tools/LICENSE "$app/Contents/Resources/Licenses/Sparkle.txt"
  # Drop the ad-hoc main executable's library-validation exception before export.
  codesign --force --sign - --options runtime --timestamp=none "$app"
  python3 - "$archive" "$arch" "$version" "$team" <<'PY'
import datetime, pathlib, plistlib, sys
archive, arch, version, team = sys.argv[1:]
root = pathlib.Path(archive)
properties = dict(ApplicationPath='Applications/Veil.app', Architectures=[arch],
                  CFBundleIdentifier='com.veildawn.veil', CFBundleShortVersionString=version,
                  CFBundleVersion=version, Team=team)
info = dict(ArchiveVersion=2, CreationDate=datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None),
            Name='Veil', SchemeName='VeilMac', ApplicationProperties=properties)
(root/'Info.plist').write_bytes(plistlib.dumps(info))
options = dict(method='developer-id', teamID=team, signingStyle='automatic', destination='upload')
(root.parent/'export.plist').write_bytes(plistlib.dumps(options))
PY
  xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$work/export.plist" \
    -exportPath "$work/submission" -allowProvisioningUpdates
fi
# An upload acknowledgement precedes Apple's review. Retry only pending reviews.
for attempt in {1..60}; do
  if xcodebuild -exportNotarizedApp -archivePath "$archive" -exportPath "$work/notarized" \
      > "$work/validation.log" 2>&1; then break; fi
  cat "$work/validation.log" >&2
  if ! grep -q "processing and not ready" "$work/validation.log" || [[ $attempt == 60 ]]; then
    exit 1
  fi
  sleep 30
done
signed="$work/notarized/Veil.app"
codesign --verify --deep --strict "$signed"
codesign -dv --verbose=4 "$signed" 2>&1 | grep -Fx "TeamIdentifier=$team"
xcrun stapler validate "$signed"
spctl --assess --type execute -vv "$signed"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$signed" "$stage/Veil.app"
ln -s /Applications "$stage/Applications"
mkdir -p dist
image="dist/Veil-$version-$arch.dmg"
hdiutil create -ov -volname Veil -srcfolder "$stage" -fs HFS+ -format UDZO "$image"
hdiutil verify "$image"
