#!/bin/zsh
# Builds a signed Release copy from a clean checkout and zips it for a GitHub release.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ -n "$(git status --porcelain)" ]]; then
  echo "Commit your changes first, so the build records a clean commit." >&2
  exit 1
fi

xcodegen generate --quiet
rm -rf build/Build/Products/Release
xcodebuild -project Tabby.xcodeproj -scheme Tabby -configuration Release \
  -destination "generic/platform=macOS" -derivedDataPath build -quiet build \
  TABBY_CHANNEL=release   # the only release build; everything else is labelled dev

APP=build/Build/Products/Release/tabby.app
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
codesign --verify --deep --strict "$APP"
CHANNEL=$(/usr/libexec/PlistBuddy -c "Print :TabbyChannel" "$APP/Contents/Info.plist")
[[ "$CHANNEL" == release ]] || { echo "Built a $CHANNEL build, not a release." >&2; exit 1; }
ZIP="build/tabby-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "$ZIP"
