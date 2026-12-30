#!/bin/bash
# Build LocalAlbum （本地相册） IPA with the official Xcode iPhoneOS
# SDK. Runs on macOS (GitHub Actions macos runner).
# The app and extension are AD-HOC signed with their entitlements
# embedded. This is not a distribution signature (the user's
# sideloading tool re-signs everything); it exists so the App Group
# capability (group.2a364fe17b46ec35.1) is declared in the code
# signature, which is where AltStore/SideStore read capabilities
# from. Without it they never create the shared container and the
# share extension cannot reach the library (v1.0 bug).
set -euo pipefail
cd "$(dirname "$0")"

echo "=== Xcode ==="
# Liquid Glass requires linking against the iOS 26+ SDK: an app
# linked with an older SDK gets opaque fallback material at
# runtime even on iOS 27 (v2.11-v2.14 solid-white bars after the
# runner switch to macos-15-intel, whose default Xcode is 16.4 /
# iOS 18.5 SDK). Pick the newest Xcode 26+ installed on the image
# (macos-15 images carry Xcode 26.x alongside 16.x) and fail
# loudly rather than silently shipping a glass-less build.
for app in /Applications/Xcode_27*.app /Applications/Xcode_26*.app /Applications/Xcode.app; do
  if [ -d "$app" ]; then
    ver="$("$app/Contents/Developer/usr/bin/xcodebuild" -version 2>/dev/null | awk 'NR==1{print $2}')"
    major="${ver%%.*}"
    if [ "${major:-0}" -ge 26 ] 2>/dev/null; then
      export DEVELOPER_DIR="$app/Contents/Developer"
      echo "Selected $app (Xcode $ver)"
      break
    fi
  fi
done
xcodebuild -version
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "SDK path: $SDK"
SDK_VER="$(xcrun --sdk iphoneos --show-sdk-version)"
echo "SDK version: $SDK_VER"
SDK_MAJOR="${SDK_VER%%.*}"
if [ "${SDK_MAJOR:-0}" -lt 26 ] 2>/dev/null; then
  echo "ERROR: iOS SDK $SDK_VER < 26; Liquid Glass would not render. Select Xcode 26+." >&2
  exit 1
fi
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
# v5.09 STTN model graphs (no weights; weights download on
# first use and are assembled on device, see
# LASttnModelStore.swift). Stored base64 like the icons.
for f in Resources/*.mlmodel.b64; do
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
  -framework SwiftUI
  -framework VisionKit
  -framework CoreML
  -framework CryptoKit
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
# v3.03: LAFolderPicker.swift (SwiftUI .fileImporter folder
# route) joins the main app only. Compile ObjC to objects,
# compile the Swift file, then link with the swiftc driver so
# the Swift runtime libraries and rpaths are wired correctly.
SWIFTC="$(xcrun --find swiftc)"
echo "swiftc: $SWIFTC"
mkdir -p build-obj
MAIN_SOURCES=(main.m AppDelegate.m LADiagnostics.m RootViewController.m LAViewer.m LAEditor.m LAInpaint.m LAWatermarkEditor.m WMTemplate.m WMExporter.m WMGlass.m
              LASettings.m LALibraries.m LAPreviewCache.m "${SHARED_SOURCES[@]}")
MAIN_OBJECTS=()
for src in "${MAIN_SOURCES[@]}"; do
  obj="build-obj/$(basename "${src%.m}").o"
  "$CLANG" "${CFLAGS[@]}" -c "$src" -o "$obj"
  MAIN_OBJECTS+=("$obj")
done
# v3.32: LALiveText.swift (VisionKit Live Text shim) joins too.
for swift_src in LAFolderPicker.swift LALiveText.swift; do
  "$SWIFTC" -target arm64-apple-ios15.0 -sdk "$SDK" -O \
    -swift-version 5 -parse-as-library -c "$swift_src" \
    -o "build-obj/$(basename "${swift_src%.swift}").o"
done
# v5.09: LASttn*.swift files reference each other, so they
# compile as one module with an output file map (one object
# per source), unlike the standalone shims above.
STTN_SOURCES=(LASttnModels.swift LASttnGlass.swift \
  LASttnManifest.swift LASttnModelStore.swift \
  LASttnProcessor.swift LASttnCrop.swift \
  LASttnProcessing.swift LASttnFactory.swift)
{
  printf '{'
  first=1
  for swift_src in "${STTN_SOURCES[@]}"; do
    if [ $first -eq 0 ]; then printf ','; fi
    first=0
    printf '"%s":{"object":"build-obj/%s.o"}' \
      "$swift_src" "${swift_src%.swift}"
  done
  printf '}'
} > build-obj/sttn-output-map.json
"$SWIFTC" -target arm64-apple-ios15.0 -sdk "$SDK" -O \
  -swift-version 5 -parse-as-library -module-name LASttn \
  -c "${STTN_SOURCES[@]}" \
  -output-file-map build-obj/sttn-output-map.json
# swiftc records the deployment target as the SDK version in
# LC_BUILD_VERSION; force the real SDK version or Liquid Glass
# falls back to opaque material (SDK < 26 marker).
"$SWIFTC" -target arm64-apple-ios15.0 -sdk "$SDK" \
  -Xlinker -platform_version -Xlinker ios \
  -Xlinker 15.0 -Xlinker "$SDK_VER" \
  "${FRAMEWORKS[@]}" -framework ReplayKit "${LDFLAGS[@]}" \
  "${MAIN_OBJECTS[@]}" build-obj/LAFolderPicker.o build-obj/LALiveText.o \
  build-obj/LASttnModels.o build-obj/LASttnGlass.o \
  build-obj/LASttnManifest.o build-obj/LASttnModelStore.o \
  build-obj/LASttnProcessor.o build-obj/LASttnCrop.o \
  build-obj/LASttnProcessing.o build-obj/LASttnFactory.o \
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
     ! echo "$ENT" | grep -q "group.2a364fe17b46ec35.1"; then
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
