#!/bin/bash
# A Debug app can live in a different DerivedData directory from its host.
# Hash the host's inputs, excluding signing, build paths, tests and UI code.
set -euo pipefail
out="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/veil-host-build"
mkdir -p "$(dirname "$out")"
if [[ "${CONFIGURATION:-}" != Debug ]]; then
  if [[ ! -f "$out" || "$(cat "$out")" != "release" ]]; then
    printf 'release\n' > "$out"
  fi
  exit 0
fi
cd "$SRCROOT"
fingerprint=$(
  {
    printf '%s\n' "$XCODE_VERSION_ACTUAL" "$SDK_NAME" "$MACOSX_DEPLOYMENT_TARGET" "$MARKETING_VERSION"
    find Apps/VeilHost/Sources Apps/VeilHost/Info.plist Apps/VeilHost/Package.swift Packages/VeilHostKit/Sources \
      Apps/VeilBrowserHost/Sources Apps/VeilBrowserHost/CMakeLists.txt Scripts/build-browser.sh \
      Packages/VeilKit/Sources/VeilProtocol Packages/VeilKit/Sources/VeilTransport \
      Packages/{VeilKit,VeilHostKit}/Package.swift -type f ! -name .DS_Store -print0 |
      xargs -0 /usr/bin/shasum -a 256 | LC_ALL=C sort
    if [[ -f Veil.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved ]]; then
      cat Veil.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
    fi
  } | /usr/bin/shasum -a 256 | cut -d' ' -f1
)
mkdir -p "$(dirname "$out")"
if [[ ! -f "$out" || "$(cat "$out")" != "$fingerprint" ]]; then
  printf '%s\n' "$fingerprint" > "$out"
fi
