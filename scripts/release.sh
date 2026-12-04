#!/bin/zsh
# Builds a universal, ad hoc signed SubsWatcher.app and zips it for a GitHub Release.
# Output: build/SubsWatcher-<version>.zip, where <version> comes from Resources/Info.plist.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
ZIP="build/SubsWatcher-$VERSION.zip"

# Ad hoc signing ("-") works on any Mac without an Apple Developer account.
# Users approve the first launch once in System Settings > Privacy & Security.
SIGN_IDENTITY=- UNIVERSAL=1 ./scripts/build-app.sh

rm -f "$ZIP"
# ditto keeps the bundle's signature and extended attributes intact. Plain zip does not.
ditto -c -k --keepParent build/SubsWatcher.app "$ZIP"

echo
echo "Built $ZIP"
shasum -a 256 "$ZIP"
echo
echo "To publish it:"
echo "  gh release create v$VERSION \"$ZIP\" --title \"SubsWatcher $VERSION\" --generate-notes"
