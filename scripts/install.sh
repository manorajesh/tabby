#!/bin/zsh
# Builds a dev build of tabby (optimised like a release, labelled dev), installs it to
# /Applications and launches it. Releases come from scripts/package.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

xcodegen generate --quiet
xcodebuild -project Tabby.xcodeproj -scheme Tabby -configuration Release \
  -destination "generic/platform=macOS" -derivedDataPath build -quiet build

APP=build/Build/Products/Release/tabby.app
DEST=/Applications/tabby.app

# Run by its launch agent, tabby is restarted from the new copy below, as a kill would (Quit
# shows its hidden windows, and a plain kill is a crash the agent relaunches from the old copy).
AGENT=gui/$(id -u)/dev.mano.tabby.agent
if launchctl print "$AGENT" >/dev/null 2>&1; then AGENT_LOADED=1; else AGENT_LOADED=0; fi
if (( ! AGENT_LOADED )); then
  pkill -x tabby 2>/dev/null && sleep 0.5 || true
  pkill -x Tabby 2>/dev/null && sleep 0.5 || true   # builds before 1.0.2
fi
rm -rf "$DEST"
ditto "$APP" "$DEST"
# Make sure Safari sees the extension from the installed copy, not a build folder.
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
for built in build/Build/Products/*/[Tt]abby.app(N); do "$LSR" -u "$built" 2>/dev/null || true; done
"$LSR" -f "$DEST"
if (( AGENT_LOADED )); then launchctl kickstart -k "$AGENT"; else open "$DEST"; fi
INFO="$DEST/Contents/Info.plist"
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$INFO"; }
echo "Installed $DEST: $(read_key CFBundleShortVersionString) $(read_key TabbyChannel), $(read_key TabbyBranch) @ $(read_key TabbyCommit)"
