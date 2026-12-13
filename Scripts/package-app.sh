#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
APP="$ROOT/build/BatteryFlow.app"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
BUILD_NUMBER="$(date -u +%Y%m%d%H%M%S)"

cd "$ROOT"
python3 "$ROOT/Scripts/swift-tool.py" build -c release
BIN_DIR="$(python3 "$ROOT/Scripts/swift-tool.py" build -c release --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/BatteryFlow" "$APP/Contents/MacOS/BatteryFlow"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
for NOTICE in LICENSE THIRD_PARTY_NOTICES.md; do
    if [[ -f "$ROOT/$NOTICE" ]]; then
        cp "$ROOT/$NOTICE" "$APP/Contents/Resources/$NOTICE"
    fi
done
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP/Contents/Info.plist"
codesign --force --options runtime --sign "${BATTERYFLOW_SIGN_IDENTITY:--}" "$APP"
codesign --verify --deep --strict "$APP"

echo "$APP"
