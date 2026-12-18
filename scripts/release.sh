#!/bin/bash
# Publishes VERSION as a GitHub release that the in-app updater can install.
# usage: scripts/release.sh notes.md   (run from a clean, pushed main)
set -euo pipefail
cd "$(dirname "$0")/.."
notes="${1:?Pass a release notes file}"
version="$(tr -d '[:space:]' < VERSION)"
tag="v$version"
[ -z "$(git status --porcelain)" ] || { echo "Commit your changes first."; exit 1; }
git fetch -q origin && [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "Push main first."; exit 1; }
gh release view "$tag" >/dev/null 2>&1 && { echo "$tag already exists. Bump VERSION."; exit 1; }
scripts/test.sh
scripts/build.sh release
app="dist/The BIG QoL App.app"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" = "$version" ]
out="$(mktemp -d)"; zip="$out/The-BIG-QoL-App-$version.zip"
ditto -c -k --keepParent --sequesterRsrc "$app" "$zip"
dmg="$out/The-BIG-QoL-App-$version.dmg"
scripts/make-dmg.sh "$app" "$dmg"
( cd "$out" && for f in "$(basename "$zip")" "$(basename "$dmg")"; do shasum -a 256 "$f" > "$f.sha256"; done )
pre=""; case "$version" in *-*) pre="--prerelease";; esac
gh release create "$tag" "$zip" "$zip.sha256" "$dmg" "$dmg.sha256" --target "$(git rev-parse HEAD)" $pre --title "The BIG QoL App ${version/-beta./ beta }" --notes-file "$notes"
echo "Released $tag"
