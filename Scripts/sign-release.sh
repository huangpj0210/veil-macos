#!/bin/bash
# Sign one architecture. The optional previous DMG enables a one-step delta.
set -euo pipefail
cd "$(dirname "$0")/.."
arch=${1:?arm64 or x86_64}
version=${2:?version}
previous=${3:-}
[[ $arch == arm64 || $arch == x86_64 ]] || exit 2
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
repo=${GITHUB_REPOSITORY:-veildawn/veil-macos}
bin=.build/update-tools/bin
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
umask 077
if [[ -n ${SPARKLE_PRIVATE_KEY:-} ]]; then
  printf '%s' "$SPARKLE_PRIVATE_KEY" > "$work/key"
  unset SPARKLE_PRIVATE_KEY
  key=$work/key
else
  key="$HOME/.config/veil-release/ed25519"
fi
[[ -s "$key" ]] || { echo "Missing Sparkle signing key" >&2; exit 1; }
archives="$work/archives"
mkdir "$archives"
image="Veil-$version-$arch.dmg"
feed="appcast-$arch.xml"
cp "dist/$image" "$archives/"
if [[ -n $previous ]]; then
  [[ $previous == *-"$arch".dmg && ${previous##*/} != "$image" ]] || exit 2
  cp "$previous" "$archives/"
fi
prefix="https://github.com/$repo/releases/download/v$version/"
"$bin/generate_appcast" --ed-key-file "$key" --versions "$version" --maximum-deltas 1 \
  --download-url-prefix "$prefix" --link "https://github.com/$repo/releases/tag/v$version" \
  -o "$archives/$feed" "$archives"
# Sparkle uses the same default delta filename for both CPU architectures.
# Give each asset a unique name before sealing the final feed.
python3 - "$archives" "$feed" "$arch" "$image" "$prefix" "$version" <<'PY'
from pathlib import Path
import sys, xml.etree.ElementTree as ET
folder, feed, arch, image, prefix, version = sys.argv[1:]
path = Path(folder) / feed
xml = path.read_text()
ns = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
items = ET.fromstring(xml).findall('./channel/item')
if len(items) != 1 or items[0].findtext(ns+'version') != version:
    sys.exit('Unexpected appcast version')
if items[0].find('enclosure').get('url') != prefix+image:
    sys.exit('Unexpected full update URL')
for asset in items[0].iter('enclosure'):
    url = asset.get('url')
    file = path.parent / url.split('/')[-1]
    if not asset.get(ns+'edSignature') or url != prefix+file.name or int(asset.get('length')) != file.stat().st_size:
        sys.exit('Missing signature or invalid asset')
    if file.suffix == '.delta':
        name = file.stem+'-'+arch+'.delta'
        file.rename(file.with_name(name))
        xml = xml.replace(url, prefix+name)
path.write_text(xml)
PY
"$bin/sign_update" --ed-key-file "$key" "$archives/$feed"
"$bin/sign_update" --ed-key-file "$key" --verify "$archives/$feed"
cp "$archives/$feed" dist/
chmod 644 "dist/$feed"
for delta in "$archives"/*-"$arch".delta; do
  if [[ -f "$delta" ]]; then cp "$delta" dist/; chmod 644 "dist/${delta##*/}"; fi
done
