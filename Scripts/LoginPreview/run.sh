#!/bin/bash
# Build against a separate Debug product. Never launch Veil or its host.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/.build/login-review"
products="$out/Build/Products/Debug"
if [[ ! -f "$products/Veil.app/Contents/MacOS/Veil.debug.dylib" || "${1:-}" == --build ]]; then
    Scripts/setup-sparkle.sh
    xcodegen generate
    xcodebuild -project Veil.xcodeproj -scheme VeilMac -configuration Debug -derivedDataPath "$out" -destination 'platform=macOS' build
    if [[ "${1:-}" == --build ]]; then shift; fi
fi
preview="$out/LoginPreview.app/Contents"
mkdir -p "$preview/MacOS" "$preview/Resources"
cp -R "$products/Veil.app/Contents/Resources/"*.lproj "$products/Veil_VeilUI.bundle" "$preview/Resources/"
printf '%s' '{"CFBundleIdentifier":"local.veil.login-preview","CFBundleName":"Login Preview","CFBundleExecutable":"Preview","CFBundlePackageType":"APPL"}' | plutil -convert xml1 -o "$preview/Info.plist" -
mac="$products/Veil.app/Contents/MacOS"
swiftc -swift-version 6 -I "$products" -F "$products/Veil.app/Contents/Frameworks" -Xlinker -rpath -Xlinker "$products/Veil.app/Contents/Frameworks" Scripts/LoginPreview/main.swift Packages/VeilHostKit/Sources/VeilHostServices/{DevinLoginMenu,LoginInteraction}.swift "$mac/Veil.debug.dylib" -Xlinker -rpath -Xlinker "$mac" -o "$preview/MacOS/Preview"
exec /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)(deny process-fork)' "$preview/MacOS/Preview" "$@" -AppleLanguages '(zh-Hans)'
