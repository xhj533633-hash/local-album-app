#!/bin/bash
# Build LocalAlbum （本地相册） IPA with the official Xcode iPhoneOS
# SDK. Runs on macOS (GitHub Actions macos runner).
# The app and extension are AD-HOC signed with their entitlements
# embedded. This is not a distribution signature (the user's
# sideloading tool re-signs everything); it exists so the App Group
# capability (group.com.jack.localalbum) is declared in the code
# signature, which is where AltStore/SideStore read capabilities
# from. Without it they never create the shared container and the
# share extension cannot reach the library (v1.0 bug).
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
  -framework ImageIO
  -framework CoreLocation
)
CFLAGS=(
  -target arm64-apple-ios15.0
  -isysroot "$SDK"
  -fobjc-arc
  -O2
  -Wno-deprecated-declarations
)
# zlib for backup zip restore (raw deflate entries)
LDFLAGS=(-lz)

SHARED_SOURCES=(LAStore.m LAUI.m LAPicker.m LAAppSettings.m)

echo "=== Building main app ==="
"$CLANG" "${CFLAGS[@]}" "${FRAMEWORKS[@]}" "${LDFLAGS[@]}" \
  main.m AppDelegate.m RootViewController.m LAViewer.m LASettings.m \
  "${SHARED_SOURCES[@]}" \
  -o "$APP/LocalAlbum"

echo "=== Building share extension ==="
"$CLANG" "${CFLAGS[@]}" -fapplication-extension \
  -Wl,-e,_NSExtensionMain \
  "${FRAMEWORKS[@]}" "${LDFLAGS[@]}" \
  ShareExtension/ShareViewController.m "${SHARED_SOURCES[@]}" \
  -o "$APPEX/LocalAlbumShare"

chmod +x "$APP/LocalAlbum" "$APPEX/LocalAlbumShare"

echo "=== Ad-hoc signing with entitlements (inside out) ==="
codesign -f -s - --entitlements ShareExtension/LocalAlbumShare.entitlements "$APPEX"
codesign -f -s - --entitlements LocalAlbum.entitlements "$APP"

echo "=== Asserting App Group entitlement is embedded ==="
for target in "$APP" "$APPEX"; do
  ENT="$(codesign -d --entitlements :- "$target" 2>/dev/null)"
  echo "--- $target ---"
  echo "$ENT"
  if ! echo "$ENT" | grep -q "com.apple.security.application-groups" ||
     ! echo "$ENT" | grep -q "group.com.jack.localalbum"; then
    echo "ERROR: App Group entitlement missing in $target" >&2
    exit 1
  fi
  codesign --verify --strict "$target"
done
echo "App Group entitlement present in app and extension."
echo "=== LC_BUILD_VERSION (main app) ==="
otool -l "$APP/LocalAlbum" | grep -A 3 LC_BUILD_VERSION || true
echo "=== LC_BUILD_VERSION (extension) ==="
otool -l "$APPEX/LocalAlbumShare" | grep -A 3 LC_BUILD_VERSION || true

zip -r LocalAlbum-unsigned.ipa Payload >/dev/null
echo "=== Done ==="
ls -l LocalAlbum-unsigned.ipa
unzip -l LocalAlbum-unsigned.ipa
