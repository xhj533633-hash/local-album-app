#!/bin/bash
# TEMPORARY LiveTextTest minimal test build (borrowed repo, will revert).
set -euo pipefail
cd "$(dirname "$0")"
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
SDK_VER="$(xcrun --sdk iphoneos --show-sdk-version)"
echo "SDK $SDK_VER $SDK"
SWIFTC="$(xcrun --find swiftc)"
APP="Payload/LiveTextTest.app"
rm -rf Payload LocalAlbum-unsigned.ipa
mkdir -p "$APP"
cp Resources/Info.plist "$APP/Info.plist"
"$SWIFTC" -target arm64-apple-ios16.0 -sdk "$SDK" -swift-version 5 \
  -Xlinker -platform_version -Xlinker ios \
  -Xlinker 16.0 -Xlinker "$SDK_VER" \
  -framework UIKit -framework VisionKit -framework AVFoundation \
  livetest-main.swift -o "$APP/LiveTextTest"
chmod +x "$APP/LiveTextTest"
codesign -f -s - "$APP"
zip -r LocalAlbum-unsigned.ipa Payload >/dev/null
ls -l LocalAlbum-unsigned.ipa
