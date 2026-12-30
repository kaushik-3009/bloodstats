#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP="$ROOT/build/BloodStats.app"
DMG="$ROOT/build/BloodStats.dmg"

if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
    "$ROOT/scripts/build_app.sh"
fi

if [[ ! -d "$APP" ]]; then
    echo "error: $APP not found. Run scripts/build_app.sh first." >&2
    exit 1
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

echo "==> Staging BloodStats.app + Applications link..."
cp -R "$APP" "$STAGE/BloodStats.app"
ln -s /Applications "$STAGE/Applications"

echo "==> Creating compressed DMG..."
hdiutil create \
    -volname "BloodStats" \
    -srcfolder "$STAGE" \
    -ov \
    -format UDZO \
    "$DMG" >/dev/null

echo "==> Done: $DMG"
du -sh "$DMG"

# Optional: INSTALL=1 ./scripts/make_dmg.sh also copies the app to /Applications
if [[ "${INSTALL:-0}" == "1" ]]; then
    echo "==> Installing to /Applications/BloodStats.app..."
    rm -rf "/Applications/BloodStats.app"
    cp -R "$APP" "/Applications/BloodStats.app"
    echo "==> Installed: /Applications/BloodStats.app"
fi
