#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
MKLOCK_TOOL="${MKLOCK_TOOL:-$HOME/Library/Application Support/MK Locks/mklock}"
if [[ -x "$MKLOCK_TOOL" && "${MONITORSWITCH_BUILD_LOCKED:-0}" != "1" ]]; then
  exec "$MKLOCK_TOOL" build "MonitorSwitch: build" env MONITORSWITCH_BUILD_LOCKED=1 taskpolicy -b nice -n 19 /bin/bash "$PWD/build.sh" "$@"
fi
OUT="${1:-dist}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
APP="$OUT/MonitorSwitch.app"
SDK_VERSION="$(xcrun --show-sdk-version)"
SDK_PATH="$(xcrun --show-sdk-path)"
MIN_VERSION=14.0
python3 scripts/validate_profiles.py
python3 scripts/check_icon.py Resources/AppIcon.icon
mkdir -p build/ModuleCache "$APP/Contents/MacOS" "$APP/Contents/Resources"
LINK_FLAGS=(-Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_VERSION" -Xlinker "$SDK_VERSION")
xcrun clang -Os -fmodules -fmodules-cache-path="$PWD/build/ModuleCache" \
  -isysroot "$SDK_PATH" -mmacosx-version-min="$MIN_VERSION" \
  -I Vendor/m1ddc DDCBridge.m DisplayConnection.m HDMILink.m Vendor/m1ddc/ioregistry.m \
  -framework Foundation -framework IOKit -framework CoreGraphics -framework CoreDisplay \
  "${LINK_FLAGS[@]}" -o "$APP/Contents/Resources/ddc-bridge"
xcrun swiftc -O -sdk "$SDK_PATH" -target "arm64-apple-macos$MIN_VERSION" \
  -module-cache-path "$PWD/build/ModuleCache" -framework AppKit -framework Carbon \
  "${LINK_FLAGS[@]}" main.swift HDMIControl.swift -o "$APP/Contents/MacOS/InputSwitch"
cp Vendor/m1ddc/LICENSE "$APP/Contents/Resources/m1ddc-LICENSE.txt"
cp LICENSE "$APP/Contents/Resources/LICENSE.txt"
cp monitors.json "$APP/Contents/Resources/monitors.json"
# actool can end with 0 and write nothing, so the files are checked, not its exit code.
rm -f "$APP/Contents/Resources/Assets.car" "$APP/Contents/Resources/AppIcon.icns"
ICON_LOG="$(xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" --app-icon AppIcon --platform macosx \
  --minimum-deployment-target "$MIN_VERSION" --output-partial-info-plist build/icon-info.plist 2>&1)" || true
for file in Assets.car AppIcon.icns; do
  if [[ ! -s "$APP/Contents/Resources/$file" ]]; then
    echo "$ICON_LOG" >&2
    echo "The app icon was not built ($file is missing). Xcode 26 or later is needed." >&2
    exit 1
  fi
done
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>InputSwitch</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIconName</key><string>AppIcon</string>
<key>CFBundleIdentifier</key><string>sk.mk.InputSwitch</string>
<key>CFBundleName</key><string>MonitorSwitch</string>
<key>CFBundleDisplayName</key><string>MonitorSwitch</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string></array>
<key>CFBundleShortVersionString</key><string>1.6.2</string>
<key>CFBundleVersion</key><string>13</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
for binary in "$APP/Contents/MacOS/InputSwitch" "$APP/Contents/Resources/ddc-bridge"; do
  ACTUAL_SDK="$(otool -l "$binary" | awk '/LC_BUILD_VERSION/ {found=1;next} found && $1 == "sdk" {print $2;exit}')"
  if [[ "$ACTUAL_SDK" != "$SDK_VERSION" ]]; then
    echo "SDK mismatch: $ACTUAL_SDK != $SDK_VERSION" >&2
    exit 1
  fi
done
IDENTITY="${SIGNING_IDENTITY:--}"
SIGN_FLAGS=(--force --sign "$IDENTITY")
if [[ "$IDENTITY" != "-" ]]; then
  SIGN_FLAGS+=(--options runtime --timestamp)
fi
codesign "${SIGN_FLAGS[@]}" "$APP/Contents/Resources/ddc-bridge"
codesign "${SIGN_FLAGS[@]}" "$APP"
codesign --verify --deep --strict "$APP"
du -sh "$APP"
