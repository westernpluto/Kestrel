#!/bin/bash
# Builds build-mac/Kestrel.app for Macs with Apple silicon (macOS 13 or later): the iPhone and iPad app,
# built for the Mac with Mac Catalyst. Signed ad hoc, like the others.
#   ./build-mac.sh            build it (and build-mac/Kestrel-Mac.zip)
#   ./build-mac.sh --install  also put it in /Applications, in place of an older one
set -euo pipefail
cd "$(dirname "$0")"

APP=Kestrel
VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"
MIN_IOS=16.0    # what Mac Catalyst calls macOS 13
OUT=build-mac
BUNDLE="$OUT/$APP.app"
SOURCES=(Sources/Core/*.swift Sources/Twitch/*.swift Sources/Player/*.swift Sources/App/*.swift)

SDK="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)" || { echo "Xcode is needed (macOS)" >&2; exit 1; }
SUPPORT="$SDK/System/iOSSupport"
rm -rf "$OUT"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

read -r -a FLAGS <<< "${SWIFT_FLAGS:--O -whole-module-optimization}"
echo "==> Compiling with $(basename "$SDK")"
xcrun --sdk macosx swiftc -swift-version 5 -target "arm64-apple-ios$MIN_IOS-macabi" -sdk "$SDK" \
  -Fsystem "$SUPPORT/System/Library/Frameworks" -I "$SUPPORT/usr/lib/swift" -L "$SUPPORT/usr/lib/swift" -L "$SUPPORT/usr/lib" \
  "${FLAGS[@]}" -module-name "$APP" -Xlinker -rpath -Xlinker /usr/lib/swift -Xlinker -dead_strip \
  "${SOURCES[@]}" -o "$BUNDLE/Contents/MacOS/$APP"
xcrun strip -Sx "$BUNDLE/Contents/MacOS/$APP"

echo "==> Bundling"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD_NUMBER/" Resources/Mac-Info.plist > "$BUNDLE/Contents/Info.plist"
printf 'APPL????' > "$BUNDLE/Contents/PkgInfo"
# The icon: the iPhone's, in the Mac's shape (a rounded square with room around it).
ICONS="$OUT/AppIcon.iconset"
mkdir -p "$ICONS"
swift Resources/mac-icon.swift Resources/AppIcon-1024.png "$OUT/icon.png"
for size in 16 32 128 256 512; do
  sips -z $size $size "$OUT/icon.png" --out "$ICONS/icon_${size}x$size.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) "$OUT/icon.png" --out "$ICONS/icon_${size}x$size@2x.png" >/dev/null
done
iconutil -c icns "$ICONS" -o "$BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONS" "$OUT/icon.png"

echo "==> Signing (ad-hoc)"
codesign --force --sign - --timestamp=none --entitlements Resources/Mac.entitlements "$BUNDLE"

echo "==> Packaging"
ditto -c -k --keepParent "$BUNDLE" "$OUT/$APP-Mac.zip"
echo "Built $BUNDLE and $OUT/$APP-Mac.zip ($(du -h "$OUT/$APP-Mac.zip" | cut -f1))"

if [ "${1:-}" = --install ]; then
  rm -rf "/Applications/$APP.app"
  ditto "$BUNDLE" "/Applications/$APP.app"
  echo "Installed in /Applications"
fi
