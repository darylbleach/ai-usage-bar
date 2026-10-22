#!/usr/bin/env bash
# Builds the release binary and wraps it in a proper .app bundle
# (needed for the menu-bar-only Info.plist and Launch at login).
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP="build/AIUsageBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/AIUsageBar "$APP/Contents/MacOS/"
cp Resources/cli.sb "$APP/Contents/Resources/cli.sb"
cp Resources/Info.plist "$APP/Contents/"
# A stable signing identity keeps macOS from re-asking for Keychain and
# Downloads access after every update. Falls back to ad-hoc signing.
IDENTITY="${CODESIGN_IDENTITY:-AIUsageBar Signing}"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$IDENTITY\""; then
    codesign --force --sign "$IDENTITY" "$APP"
else
    codesign --force --sign - "$APP"
fi

echo "Built $APP"
echo "Run it with: open $APP"
