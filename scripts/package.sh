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
  -destination "generic/platform=macOS" -derivedDataPath build -quiet build

APP=build/Build/Products/Release/Tabby.app
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
codesign --verify --deep --strict "$APP"
ZIP="build/Tabby-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "$ZIP"
