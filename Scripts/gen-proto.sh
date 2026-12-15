#!/usr/bin/env bash
# Regenerates the Swift code for the VP protobuf definitions.
# The plugin is built from the swift-protobuf version pinned in the root
# Package.resolved, so generated code always matches the runtime.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KIT="$ROOT/Packages/VeilKit"
# `--out DIR` writes elsewhere (used by check-proto.sh to compare).
OUT="$KIT/Sources/VeilProtocol/Generated"
if [[ "${1:-}" == "--out" ]]; then OUT="$2"; fi

command -v protoc >/dev/null || { echo "protoc not found (brew install protobuf)" >&2; exit 1; }

PLUGIN="${PROTOC_GEN_SWIFT:-$ROOT/.build/release/protoc-gen-swift}"
if [[ -z "${PROTOC_GEN_SWIFT:-}" || ! -x "$PLUGIN" ]]; then
  swift build --package-path "$ROOT" -c release --product protoc-gen-swift >/dev/null
  if [[ -n "${PROTOC_GEN_SWIFT:-}" ]]; then
    mkdir -p "$(dirname "$PLUGIN")"
    cp "$ROOT/.build/release/protoc-gen-swift" "$PLUGIN"
  fi
fi

rm -f "$OUT"/*.pb.swift
mkdir -p "$OUT"
protoc \
  --plugin=protoc-gen-swift="$PLUGIN" \
  --proto_path="$ROOT/Proto" \
  --swift_out="$OUT" \
  --swift_opt=Visibility=Public \
  --swift_opt=FileNaming=DropPath \
  "$ROOT"/Proto/veil/vp/v1/*.proto
# The operation table and schema fingerprint, from service.proto (§11.3, §11.4).
"$ROOT/Scripts/gen-ops.py" "$OUT"
echo "Generated: $(ls "$OUT")"
