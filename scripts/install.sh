#!/bin/zsh
# Builds tabby (Release), installs it to /Applications and launches it.
set -euo pipefail
cd "$(dirname "$0")/.."

xcodegen generate --quiet
xcodebuild -project Tabby.xcodeproj -scheme Tabby -configuration Release \
  -destination "generic/platform=macOS" -derivedDataPath build -quiet build

APP=build/Build/Products/Release/tabby.app
DEST=/Applications/tabby.app

pkill -x tabby 2>/dev/null && sleep 0.5 || true
pkill -x Tabby 2>/dev/null && sleep 0.5 || true   # builds before 1.0.2
rm -rf "$DEST"
ditto "$APP" "$DEST"
# Make sure Safari sees the extension from the installed copy, not a build folder.
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
for built in build/Build/Products/*/[Tt]abby.app(N); do "$LSR" -u "$built" 2>/dev/null || true; done
"$LSR" -f "$DEST"
open "$DEST"
echo "Installed $DEST"
