#!/bin/zsh
# Builds Tabby (Release), installs it to /Applications and launches it.
set -euo pipefail
cd "$(dirname "$0")/.."

xcodegen generate --quiet
xcodebuild -project Tabby.xcodeproj -scheme Tabby -configuration Release \
  -destination "generic/platform=macOS" -derivedDataPath build -quiet build

APP=build/Build/Products/Release/Tabby.app
DEST=/Applications/Tabby.app

pkill -x Tabby 2>/dev/null && sleep 0.5 || true
rm -rf "$DEST"
ditto "$APP" "$DEST"
# Make sure Safari sees the extension from the installed copy, not a build folder.
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
for built in build/Build/Products/*/Tabby.app(N); do "$LSR" -u "$built" 2>/dev/null || true; done
"$LSR" -f "$DEST"
open "$DEST"
echo "Installed $DEST"
