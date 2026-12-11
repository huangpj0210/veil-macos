#!/usr/bin/env bash
# Fails when the committed Swift code is out of date with Proto/ (§4.1).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
"$ROOT/Scripts/gen-proto.sh" --out "$TMP" >/dev/null
if ! diff -ru "$ROOT/Packages/VeilKit/Sources/VeilProtocol/Generated" "$TMP" >/dev/null; then
  echo "check-proto: generated code is stale; run Scripts/gen-proto.sh" >&2
  exit 1
fi
echo "check-proto: ok"
