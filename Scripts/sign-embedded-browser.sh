#!/usr/bin/env bash
set -euo pipefail

if [[ "${ENABLE_HARDENED_RUNTIME:-NO}" != "YES" ]]; then
  exit 0
fi

APP="$TARGET_BUILD_DIR/$WRAPPER_NAME"
IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="${CODE_SIGN_IDENTITY:-"-"}"
fi
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="-"
fi

ADHOC=0
if [[ "$IDENTITY" == "-" || "${CODE_SIGN_IDENTITY:-}" == "-" ]]; then
  ADHOC=1
fi

PLIST_DIR="$DERIVED_FILE_DIR/browser-entitlements"
mkdir -p "$PLIST_DIR"

write_plist() {
  local path="$1"
  shift
  {
    cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
EOF
    for key in "$@"; do
      printf '  <key>%s</key>\n  <true/>\n' "$key"
    done
    cat <<'EOF'
</dict>
</plist>
EOF
  } > "$path"
}

if [[ "$ADHOC" == "1" ]]; then
  write_plist "$PLIST_DIR/browser.plist" "com.apple.security.cs.disable-library-validation"
  write_plist "$PLIST_DIR/renderer.plist" "com.apple.security.cs.allow-jit" "com.apple.security.cs.disable-library-validation"
  write_plist "$PLIST_DIR/gpu.plist" "com.apple.security.cs.allow-jit" "com.apple.security.cs.disable-library-validation"
  write_plist "$PLIST_DIR/helper.plist" "com.apple.security.cs.disable-library-validation"
else
  write_plist "$PLIST_DIR/browser.plist"
  write_plist "$PLIST_DIR/renderer.plist" "com.apple.security.cs.allow-jit"
  write_plist "$PLIST_DIR/gpu.plist" "com.apple.security.cs.allow-jit"
  write_plist "$PLIST_DIR/helper.plist"
fi
write_plist "$PLIST_DIR/plugin.plist" \
  "com.apple.security.cs.allow-unsigned-executable-memory" \
  "com.apple.security.cs.disable-library-validation"

sign_target() {
  local plist="$1"
  local target="$2"
  local args=(--force --sign "$IDENTITY" --options runtime)
  if [[ "$ADHOC" == "1" ]]; then
    args+=(--timestamp=none)
  fi
  args+=(--entitlements "$plist" "$target")
  codesign "${args[@]}"
  codesign --verify --strict "$target"
}

shopt -s nullglob
for helper in "$APP/Contents/Frameworks/veil-browser Helper"*.app; do
  case "$(basename "$helper")" in
    *"(Renderer).app") sign_target "$PLIST_DIR/renderer.plist" "$helper" ;;
    *"(GPU).app")      sign_target "$PLIST_DIR/gpu.plist" "$helper" ;;
    *"(Plugin).app")   sign_target "$PLIST_DIR/plugin.plist" "$helper" ;;
    *)                 sign_target "$PLIST_DIR/helper.plist" "$helper" ;;
  esac
done

BROWSER_BIN="$APP/Contents/MacOS/veil-browser"
if [[ -e "$BROWSER_BIN" ]]; then
  sign_target "$PLIST_DIR/browser.plist" "$BROWSER_BIN"
fi
