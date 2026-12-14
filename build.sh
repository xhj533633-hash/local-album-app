#!/bin/bash
# Build LocalAlbum （本地相册） unsigned IPA with the official Xcode
# iPhoneOS SDK. Runs on macOS (GitHub Actions macos runner).
# No code signing here: the IPA is signed afterwards with the user's
# own sideloading tool. IMPORTANT: the signing tool must preserve the
# App Group entitlement (group.com.jack.localalbum) on BOTH the app
# and the share extension, or the extension cannot reach the library.
set -euo pipefail
cd "$(dirname "$0")"

echo "=== Xcode ==="
xcodebuild -version
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "SDK path: $SDK"
echo "SDK version: $(xcrun --sdk iphoneos --show-sdk-version)"
CLANG="$(xcrun --find clang)"
echo "clang: $CLANG"

APP="Payload/LocalAlbum.app"
APPEX="$APP/PlugIns/LocalAlbumShare.appex"
rm -rf Payload LocalAlbum-unsigned.ipa
mkdir -p "$APPEX"

# Icons are stored base64-encoded (snapshot pushes are UTF-8 only).
for f in Resources/*.png.b64; do
  base64 -D -i "$f" -o "$APP/$(basename "${f%.b64}")"
done
cp "$APP/AppIcon60x60@2x.png" "$APP/AppIcon60x60@3x.png" "$APPEX/"

cp Resources/Info.plist "$APP/Info.plist"
cp ShareExtension/Info.plist "$APPEX/Info.plist"

FRAMEWORKS=(
  -framework UIKit
  -framework Foundation
  -framework CoreGraphics
  -framework QuartzCore
  -framework AVFoundation
  -framework CoreMedia
  -framework Photos
  -framework PhotosUI
  -framework UniformTypeIdentifiers
  -framework LocalAuthentication
)
CFLAGS=(
  -target arm64-apple-ios15.0
  -isysroot "$SDK"
  -fobjc-arc
  -O2
  -Wno-deprecated-declarations
)

SHARED_SOURCES=(LAStore.m LAUI.m LAPicker.m)

echo "=== Building main app ==="
"$CLANG" "${CFLAGS[@]}" "${FRAMEWORKS[@]}" \
  main.m AppDelegate.m RootViewController.m LAViewer.m LASettings.m \
  "${SHARED_SOURCES[@]}" \
  -o "$APP/LocalAlbum"

echo "=== Building share extension ==="
"$CLANG" "${CFLAGS[@]}" -fapplication-extension \
  -Wl,-e,_NSExtensionMain \
  "${FRAMEWORKS[@]}" \
  ShareExtension/ShareViewController.m "${SHARED_SOURCES[@]}" \
  -o "$APPEX/LocalAlbumShare"

chmod +x "$APP/LocalAlbum" "$APPEX/LocalAlbumShare"
echo "=== LC_BUILD_VERSION (main app) ==="
otool -l "$APP/LocalAlbum" | grep -A 3 LC_BUILD_VERSION || true
echo "=== LC_BUILD_VERSION (extension) ==="
otool -l "$APPEX/LocalAlbumShare" | grep -A 3 LC_BUILD_VERSION || true

zip -r LocalAlbum-unsigned.ipa Payload >/dev/null
echo "=== Done ==="
ls -l LocalAlbum-unsigned.ipa
unzip -l LocalAlbum-unsigned.ipa
