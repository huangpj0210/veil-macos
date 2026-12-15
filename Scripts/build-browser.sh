#!/usr/bin/env bash
# Builds veil-browser.app (the CEF kernel, architecture §10.4) into .build/browser/.
#
# The CEF binary distribution is pinned below (OBS Project's proprietary-codecs
# build for macOS) and verified by its pinned SHA-256 before use.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

CEF_BRANCH="7871"
CEF_REVISION="2"
CEF_SHORT="150.25.31"
ARCH="${ARCH:-$(uname -m)}"
# OBS Studio CMakePresets.json, dependencies.cef.hashes
case "$ARCH" in
  x86_64) CEF_SHA256="c3b4ac0dea0afdb46d637fdfbc3c8d5973d8a674678f0b57177f712be19e38d0" ;;
  arm64) CEF_SHA256="f1693ef12b28df06bbd9ebf215c9fe2d84e3066c220b905e71dc033bd5b6fbfc" ;;
  *) echo "Unsupported architecture: $ARCH" >&2; exit 1 ;;
esac
CEF_URL="https://cdn-fastly.obsproject.com/downloads/cef_binary_${CEF_BRANCH}_macos_${ARCH}_v${CEF_REVISION}.tar.xz"

CEF_DIR=".build/cef/cef_${CEF_SHORT}_${ARCH}_v${CEF_REVISION}"
ARCHIVE=".build/cef/cef_binary_${CEF_BRANCH}_macos_${ARCH}_v${CEF_REVISION}.tar.xz"
verify_archive() {
  local file="$1"
  local actual_sha256
  actual_sha256="$(shasum -a 256 "$file" | cut -d' ' -f1)"
  if [[ "$actual_sha256" != "$CEF_SHA256" ]]; then
    echo "build-browser: CEF archive checksum mismatch (sha256=$actual_sha256)" >&2
    return 1
  fi
}

if [[ ! -d "$CEF_DIR" ]]; then
  mkdir -p .build/cef
  if [[ ! -f "$ARCHIVE" ]] || ! verify_archive "$ARCHIVE"; then
    tmp_archive="$ARCHIVE.tmp.$$"
    trap 'rm -f "$tmp_archive"' EXIT
    curl -fL --retry 3 -o "$tmp_archive" "$CEF_URL"
    if ! verify_archive "$tmp_archive"; then
      rm -f "$tmp_archive"
      exit 1
    fi
    mv -f "$tmp_archive" "$ARCHIVE"
    trap - EXIT
  fi
  verify_archive "$ARCHIVE"
  tmp_dir="$CEF_DIR.tmp.$$"
  trap 'rm -rf "$tmp_dir"' EXIT
  mkdir -p "$tmp_dir"
  tar -xJf "$ARCHIVE" -C "$tmp_dir"
  mv "$tmp_dir" "$CEF_DIR"
  trap - EXIT
fi

if [[ -f .build/browser/CMakeCache.txt ]] && ! grep -Eq "^CEF_ROOT:[^=]*=$PWD/$CEF_DIR$" .build/browser/CMakeCache.txt; then
  rm -rf .build/browser
fi

BUILD_TYPE="${BUILD_TYPE:-Release}"
cmake -S Apps/VeilBrowserHost -B .build/browser -G Ninja \
  -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_BUILD_TYPE="$BUILD_TYPE" -DCEF_ROOT="$PWD/$CEF_DIR" >/dev/null
cmake --build .build/browser --target veil-browser

APP=".build/browser/veil-browser.app"
mkdir -p "$APP/Contents/Resources/Licenses"
echo "$CEF_SHORT" > "$APP/Contents/Resources/veil-kernel-version"
cp "$CEF_DIR/LICENSE.txt" "$APP/Contents/Resources/Licenses/CEF.txt"
cp "$CEF_DIR/CREDITS.html" "$APP/Contents/Resources/Licenses/Chromium.html"
for helper in "$APP"/Contents/Frameworks/*.app; do
  name="$(basename "$helper")"
  if ! grep -Fq "$name" project.yml; then
    echo "build-browser: $name is missing from project.yml's embedded browser list" >&2
    exit 1
  fi
done
# Ad-hoc signature for local runs; release builds re-sign the integrated
# component inside-out and notarize it as part of Veil.app (architecture §10.4 "分发与更新").
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "build-browser: $APP (CEF $CEF_SHORT)"
