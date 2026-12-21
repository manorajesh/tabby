#!/bin/zsh
# Builds a signed Release copy from a clean checkout and zips it for a GitHub release.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ -n "$(git status --porcelain)" ]]; then
  echo "Commit your changes first, so the build records a clean commit." >&2
  exit 1
fi

MANIFEST=$(/usr/bin/plutil -extract version raw TabbyExtension/Resources/manifest.json)
MARKETING=$(sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"/\1/p' project.yml)
[[ "$MANIFEST" == "$MARKETING" ]] || { echo "manifest.json is $MANIFEST, project.yml is $MARKETING." >&2; exit 1; }
node --test tests/*.test.js >/dev/null || { echo "The extension's tests fail." >&2; exit 1; }

xcodegen generate --quiet
rm -rf build/Build/Products/Release
xcodebuild -project Tabby.xcodeproj -scheme Tabby -configuration Release \
  -destination "generic/platform=macOS" -derivedDataPath build -quiet build \
  TABBY_CHANNEL=release \
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp
# TABBY_CHANNEL: the only release build; everything else is labelled dev. No get-task-allow
# (a debugger could otherwise attach to a release), and a timestamp, so the signature outlives
# the certificate.

APP=build/Build/Products/Release/tabby.app
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
codesign --verify --deep --strict "$APP"
for CODE in "$APP" "$APP"/Contents/PlugIns/*.appex; do
  # Read into variables first: with pipefail, grep -q closing the pipe early fails the pipeline.
  ENTITLEMENTS=$(codesign -d --entitlements - --xml "$CODE" 2>/dev/null)
  if [[ $ENTITLEMENTS == *get-task-allow* ]]; then
    echo "$CODE allows debuggers to attach (get-task-allow)." >&2; exit 1
  fi
  SIGNATURE=$(codesign -dvv "$CODE" 2>&1)
  [[ $SIGNATURE == *$'\n'Timestamp=* ]] || { echo "$CODE has no secure timestamp." >&2; exit 1; }
done
CHANNEL=$(/usr/libexec/PlistBuddy -c "Print :TabbyChannel" "$APP/Contents/Info.plist")
[[ "$CHANNEL" == release ]] || { echo "Built a $CHANNEL build, not a release." >&2; exit 1; }
ZIP="build/tabby-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "$ZIP"
