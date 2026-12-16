#!/bin/bash
# Only publish the contents of the freshly assembled, version-specific directory.
set -euo pipefail
cd "$(dirname "$0")/.."
version=${1:?version}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
team=${VEIL_TEAM_ID:?Set VEIL_TEAM_ID}
repo=${GITHUB_REPOSITORY:-veildawn/veil-macos}
Scripts/setup-sparkle.sh
previous=$(gh release list -R "$repo" --exclude-drafts --exclude-pre-releases --json tagName,isLatest --jq '.[] | select(.isLatest) | .tagName')
work=$(mktemp -d)
mount="$work/mount"
trap 'if [[ -d "$mount/Veil.app" ]]; then hdiutil detach "$mount"; fi; rm -rf "$work"' EXIT
mkdir "$mount"
out=$(mktemp -d "dist/v$version.XXXXXX")
for arch in arm64 x86_64; do
  image="Veil-$version-$arch.dmg"
  hdiutil attach -readonly -nobrowse -mountpoint "$mount" "dist/$image" >/dev/null
  app="$mount/Veil.app"
  codesign --verify --deep --strict "$app"
  codesign -dv --verbose=4 "$app" 2>&1 | grep -Fx "TeamIdentifier=$team"
  xcrun stapler validate "$app"
  spctl --assess --type execute -vv "$app"
  lipo "$app/Contents/MacOS/Veil" -verify_arch "$arch"
  plist="$app/Contents/Info.plist"
  [[ $(plutil -extract CFBundleVersion raw "$plist") == "$version" ]]
  [[ $(plutil -extract SUFeedURL raw "$plist") == "https://github.com/$repo/releases/latest/download/appcast-$arch.xml" ]]
  hdiutil detach "$mount"
  old=""
  if [[ $previous =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && $previous != "v$version" ]]; then
    name="Veil-${previous#v}-$arch.dmg"
    # Reuse an exact copy of the prior public asset, never a local test build.
    digest=$(gh release view "$previous" -R "$repo" --json assets --jq ".assets[] | select(.name == \"$name\") | .digest")
    if [[ -f "dist/$name" && "$digest" == "sha256:$(shasum -a 256 "dist/$name" | cut -d' ' -f1)" ]]; then
      old="dist/$name"
    elif gh release download "$previous" -R "$repo" -D "$work" -p "$name"; then
      old="$work/$name"
    else
      echo "Previous DMG unavailable. Publishing the full update only." >&2
    fi
  fi
  Scripts/sign-release.sh "$arch" "$version" "$old"
  feed="appcast-$arch.xml"
  cp "dist/$image" "dist/$feed" "$out/"
  for delta in $(grep -Eo "[A-Za-z0-9._-]+-$arch\.delta" "dist/$feed" || true); do
    # Verify the patch can actually reconstruct a signed, launchable app.
    hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$old" >/dev/null
    patched="$work/$arch/Veil.app"
    mkdir -p "$work/$arch"
    .build/update-tools/bin/BinaryDelta apply "$app" "$patched" "dist/$delta"
    hdiutil detach "$mount"
    codesign --verify --deep --strict "$patched"
    [[ $(plutil -extract CFBundleVersion raw "$patched/Contents/Info.plist") == "$version" ]]
    lipo "$patched/Contents/MacOS/Veil" -verify_arch "$arch"
    cp "dist/$delta" "$out/"
  done
done
(cd "$out" && shasum -a 256 * > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
echo "Release assets: $out"
