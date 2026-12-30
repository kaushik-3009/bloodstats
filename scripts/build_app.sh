#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

BLOOD="${BLOOD:-$HOME/.blood/bin/blood}"
if ! command -v "$BLOOD" >/dev/null 2>&1; then
    echo "error: blood compiler not found at $BLOOD" >&2
    exit 1
fi

OUT_DIR="$ROOT/build"
APP="$OUT_DIR/BloodStats.app"
BIN="$OUT_DIR/BloodStats"
mkdir -p "$OUT_DIR"

echo "==> Checking & building BloodStats (release)..."
"$BLOOD" build stats.main --release -o "$BIN"

echo "==> Generating macOS AppIcon.icns..."
ICONSET="$OUT_DIR/AppIcon.iconset"
swift "$ROOT/scripts/make_icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$OUT_DIR/AppIcon.icns"

echo "==> Assembling $APP..."
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/BloodStats"
chmod +x "$APP/Contents/MacOS/BloodStats"
cp "$OUT_DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>BloodStats</string>
    <key>CFBundleExecutable</key>
    <string>BloodStats</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>dev.bloodstats.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>BloodStats</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <false/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
    <key>NSLocationWhenInUseUsageDescription</key>
    <string>BloodStats reads your active Wi-Fi network name (SSID) when macOS requires location permission.</string>
</dict>
</plist>
PLIST

echo "==> Ad-hoc signing $APP..."
codesign --force --deep --sign - "$APP"
echo "==> Done: $APP"
du -sh "$APP" "$BIN"
