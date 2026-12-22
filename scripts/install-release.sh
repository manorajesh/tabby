#!/bin/zsh
# Installs a published release of tabby to /Applications, replacing whatever build is there (a dev
# build included), and launches it. Takes a version such as 1.12.0; the latest release by default.
# Versions before 1.11.0 let a debugger attach, and are no longer offered.
set -euo pipefail
cd "$(dirname "$0")/.."

REPO=manorajesh/tabby
TEAM=48Y89F7LDM
DEST=${TABBY_DEST:-/Applications/tabby.app}   # TABBY_DEST: install somewhere else (for testing)

if [[ $# -gt 0 ]]; then
  API=https://api.github.com/repos/$REPO/releases/tags/v${1#v}
else
  API=https://api.github.com/repos/$REPO/releases/latest
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

curl -fsSL -H "Accept: application/vnd.github+json" "$API" -o "$WORK/release.json"
read -r TAG URL < <(/usr/bin/python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1]))
zips = [a["browser_download_url"] for a in r.get("assets", []) if a["name"].endswith(".zip")]
if not zips: sys.exit(r["tag_name"] + " has no download: versions before 1.11.0 were withdrawn.")
print(r["tag_name"], zips[0])' "$WORK/release.json")

echo "Downloading tabby $TAG…"
curl -fsSL "$URL" -o "$WORK/tabby.zip"
mkdir "$WORK/unzipped"
ditto -x -k "$WORK/tabby.zip" "$WORK/unzipped"
APP="$WORK/unzipped/tabby.app"

# Only a release signed by tabby's team, and not a dev build, gets installed.
# The certificate is what counts: anyone can write a team ID into a signature of their own.
codesign --verify --deep --strict \
  -R="anchor apple generic and identifier \"dev.mano.tabby\" and certificate leaf[subject.OU] = \"$TEAM\"" "$APP" \
  || { echo "Not signed by tabby's developer: not installing." >&2; exit 1; }
CHANNEL=$(/usr/libexec/PlistBuddy -c "Print :TabbyChannel" "$APP/Contents/Info.plist" 2>/dev/null || echo release)
[[ "$CHANNEL" == release ]] || { echo "$TAG is a $CHANNEL build: not installing." >&2; exit 1; }

if [[ "$DEST" == /Applications/tabby.app ]]; then
  # Run by its launch agent, tabby is restarted from the new copy below, as a kill would (Quit
  # shows its hidden windows, and a plain kill is a crash the agent relaunches from the old copy).
  AGENT=gui/$(id -u)/dev.mano.tabby.agent
  if launchctl print "$AGENT" >/dev/null 2>&1; then AGENT_LOADED=1; else AGENT_LOADED=0; fi
  # A copy opened by hand would go on running, and the new one leave again on finding it.
  AGENT_PID=$(launchctl print "$AGENT" 2>/dev/null | awk '$1 == "pid" { print $3 }' || true)
  for pid in $(pgrep -U "$(id -u)" -x tabby || true); do
    [[ "$pid" == "$AGENT_PID" ]] || kill "$pid" 2>/dev/null || true
  done
  sleep 0.5
fi
rm -rf "$DEST"
ditto "$APP" "$DEST"
if [[ "$DEST" == /Applications/tabby.app ]]; then
  # Make sure Safari sees the extension from the installed copy, not a build folder.
  LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  for built in build/Build/Products/*/[Tt]abby.app(N); do "$LSR" -u "$built" 2>/dev/null || true; done
  "$LSR" -f "$DEST"
  if (( AGENT_LOADED )); then launchctl kickstart -k "$AGENT"; else open "$DEST"; fi
fi
echo "Installed $DEST: tabby $(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$DEST/Contents/Info.plist") release"
