#!/bin/zsh
# Publishes the version on main as a GitHub release: ./scripts/release.sh notes.md
# A release's tag can't be moved or deleted, so it's made last, once everything else is right.
# With --check it stops before that and publishes nothing.
set -euo pipefail
NOTES=${1:?Give the file with the release notes.}
NOTES=${NOTES:A}
cd "$(dirname "$0")/.."
fail() { echo "$1 Nothing was published." >&2; exit 1; }
[[ $# -eq 1 || ( $# -eq 2 && "$2" == --check ) ]] || fail "Usage: release.sh notes.md [--check]."

[[ -s "$NOTES" ]] || fail "There are no release notes in $NOTES."
VERSION=$(sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"/\1/p' project.yml)
TAG=v$VERSION
grep -qF "$VERSION" "$NOTES" || fail "The notes don't mention $VERSION."
[[ -z "$(git status --porcelain)" ]] || fail "There are changes that aren't committed."
git fetch -q origin main
HEAD_ID=$(git rev-parse HEAD)
[[ "$HEAD_ID" == "$(git rev-parse origin/main)" ]] || fail "This isn't what's on main on GitHub."
# Asked on its own: a failed connection must not look like a free tag.
TAGS=$(git ls-remote --tags origin) || fail "GitHub can't be reached."
[[ "$TAGS" != *"refs/tags/$TAG"(|$'\n'*) ]] || fail "$TAG exists already."

./scripts/package.sh
ZIP=build/tabby-$VERSION.zip
INFO=build/Build/Products/Release/tabby.app/Contents/Info.plist
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$INFO"; }
[[ -f "$ZIP" && "$(read_key CFBundleShortVersionString)" == "$VERSION" ]] || fail "The package isn't $VERSION."
[[ "$HEAD_ID" == "$(read_key TabbyCommit)"* ]] || fail "The package isn't built from $HEAD_ID."
if [[ "${2:-}" == --check ]]; then echo "$TAG is ready. Nothing was published."; exit 0; fi

# GitHub makes the tag together with the release, on exactly this commit.
gh release create "$TAG" "$ZIP" --target "$HEAD_ID" --title "tabby $VERSION" --notes-file "$NOTES"
git fetch -q origin tag "$TAG"
[[ "$(git rev-parse "$TAG^{commit}")" == "$HEAD_ID" ]] || { echo "$TAG isn't on $HEAD_ID!" >&2; exit 1; }
