#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ARCH="${ARCH:-$(uname -m)}"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
OUT="build/v${VERSION}"; APP="$OUT/AppLens.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun clang -O2 -arch "$ARCH" -mmacosx-version-min=13.0 -c Sources/ProcessBridge.c -o "$OUT/ProcessBridge.o"
xcrun swift scripts/render-logo.swift assets/logo.png
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/AppLens.iconset"
for n in 16 32 128 256 512; do
  sips -z "$n" "$n" assets/logo.png --out "$TMP/AppLens.iconset/icon_${n}x${n}.png" >/dev/null
  double=$((n*2))
  sips -z "$double" "$double" assets/logo.png --out "$TMP/AppLens.iconset/icon_${n}x${n}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/AppLens.iconset" -o "$APP/Contents/Resources/AppLens.icns"
cp Info.plist "$APP/Contents/"
xcrun swiftc -O -swift-version 5 -target "${ARCH}-apple-macos13.0" -import-objc-header Sources/ProcessBridge.h \
 -framework AppKit -framework SwiftUI Sources/Monitor.swift Sources/main.swift "$OUT/ProcessBridge.o" -o "$APP/Contents/MacOS/AppLens"
codesign --force --sign - "$APP"; codesign --verify --strict "$APP"
"$APP/Contents/MacOS/AppLens" --self-test
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/AppLens-${VERSION}-${ARCH}.zip"
mkdir "$TMP/dmg"
ditto "$APP" "$TMP/dmg/AppLens.app"
ln -s /Applications "$TMP/dmg/Applications"
hdiutil create -quiet -ov -volname "AppLens ${VERSION}" -srcfolder "$TMP/dmg" -format UDZO "$OUT/AppLens-${VERSION}-${ARCH}.dmg"
hdiutil verify "$OUT/AppLens-${VERSION}-${ARCH}.dmg" >/dev/null
printf '\nBuilt %s\n' "$OUT"
