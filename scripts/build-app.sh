#!/bin/zsh
# Builds build/SubsWatcher.app. Pass --install to also copy it to /Applications.
# Set UNIVERSAL=1 to build for both Apple silicon and Intel Macs.
set -euo pipefail
cd "$(dirname "$0")/.."

SIGN_IDENTITY="${SIGN_IDENTITY:-Apple Development}"
APP=build/SubsWatcher.app

BUILD_ARGS=(-c release)
[[ "${UNIVERSAL:-}" == 1 ]] && BUILD_ARGS+=(--arch arm64 --arch x86_64)
swift build "${BUILD_ARGS[@]}"
BIN="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)/SubsWatcher"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SubsWatcher"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/MenuIcon.png "$APP/Contents/Resources/MenuIcon.png"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# A stable signing identity keeps Keychain "Always Allow" and notification
# permissions valid across rebuilds.
codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    DEST="/Applications/SubsWatcher.app"
    pkill -x SubsWatcher 2>/dev/null || true
    rm -rf "$DEST"
    # Older versions of this script installed to ~/Applications; remove that copy.
    rm -rf "$HOME/Applications/SubsWatcher.app"
    ditto "$APP" "$DEST"
    echo "Installed $DEST"
fi
