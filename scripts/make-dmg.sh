#!/bin/bash
# Packs an app into a drag-to-Applications disk image.
# usage: scripts/make-dmg.sh "path/to/The BIG QoL App.app" out.dmg
set -euo pipefail
app="${1:?Pass the app}"; dmg="${2:?Pass the output path}"
stage="$(mktemp -d)"; trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/$(basename "$app")"
ln -s /Applications "$stage/Applications"
icon="$app/Contents/Resources/AppIcon.icns"
if [ -f "$icon" ]; then
  cp "$icon" "$stage/.VolumeIcon.icns"
  command -v SetFile >/dev/null && SetFile -a C "$stage" || true
fi
rm -f "$dmg"
hdiutil create -quiet -volname "The BIG QoL App" -srcfolder "$stage" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$dmg"
hdiutil verify -quiet "$dmg"
echo "$dmg"
