#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=2.11.0
digest=34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e
dest=.build/sparkle-$version
if [[ ! -x $dest/bin/generate_appcast || ! -d $dest/Sparkle.framework ]]; then
  mkdir -p .build
  tmp=$(mktemp -d .build/sparkle-download.XXXXXX)
  trap 'rm -rf "$tmp"' EXIT
  curl -fsSL --retry 3 "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" -o "$tmp/archive"
  echo "$digest  $tmp/archive" | shasum -a 256 -c -
  tar -xJf "$tmp/archive" -C "$tmp"
  rm "$tmp/archive"
  mv "$tmp" "$dest"
fi
ln -sfn "sparkle-$version" .build/update-tools
