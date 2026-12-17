#!/bin/bash
# Builds dist/The BIG QoL App.app   usage: scripts/build.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
config="${1:-release}"
swift build -c "$config"
bin="$(swift build -c "$config" --show-bin-path)"
app="dist/The BIG QoL App.app"
rm -rf "$app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/BigQoL" "$app/Contents/MacOS/"
cp App/Resources/Info.plist "$app/Contents/"
find "$bin" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$app/Contents/Resources/" \;
tmp="$(mktemp -d)"; swift scripts/make-icon.swift "$tmp/AppIcon.iconset"
iconutil -c icns "$tmp/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"; rm -rf "$tmp"
# A stable identity keeps granted permissions across rebuilds; ad-hoc signing loses them every time.
identity="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development|Developer ID/{print $2; exit}')}"
codesign --force --sign "${identity:--}" --entitlements App/Resources/BigQoL.entitlements "$app"
echo "Built $app (signed with ${identity:-ad-hoc})"
