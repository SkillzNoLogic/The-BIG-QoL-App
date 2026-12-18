#!/bin/bash
# Builds dist/The BIG QoL App.app   usage: scripts/build.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
config="${1:-release}"
swift build -c "$config"
swift build -c "$config" --product qol-fan-helper
bin="$(swift build -c "$config" --show-bin-path)"
app="dist/The BIG QoL App.app"
rm -rf "$app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/BigQoL" "$bin/qol-fan-helper" "$app/Contents/MacOS/"
cp App/Resources/Info.plist "$app/Contents/"
# The version the updater compares against comes from VERSION; the build number counts commits.
version="$(tr -d '[:space:]' < VERSION)"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(git rev-list --count HEAD 2>/dev/null || echo 1)" "$app/Contents/Info.plist"
find "$bin" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$app/Contents/Resources/" \;
tmp="$(mktemp -d)"; swift scripts/make-icon.swift "$tmp/AppIcon.iconset"
iconutil -c icns "$tmp/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"; rm -rf "$tmp"
# A stable identity keeps granted permissions across rebuilds; ad-hoc signing loses them every time.
# Revoked certificates must be skipped: macOS treats anything signed with one as malware and trashes it.
usable_identity() {
  local dir hash cert; dir="$(mktemp -d)"
  for name in "Developer ID Application" "Apple Development"; do
    security find-certificate -a -c "$name" -p 2>/dev/null | awk -v d="$dir" '/BEGIN CERT/{n++} {f = d "/" n ".pem"; print > f}'
    for cert in "$dir"/*.pem; do
      [ -s "$cert" ] || continue
      hash="$(openssl x509 -in "$cert" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"
      if security find-identity -v -p codesigning | grep -q "$hash" &&
         security verify-cert -c "$cert" -p codeSign -R ocsp -R require >/dev/null 2>&1; then
        echo "$hash"; rm -rf "$dir"; return
      fi
    done
    rm -f "$dir"/*.pem
  done
  rm -rf "$dir"
}
identity="${SIGN_IDENTITY:-$(usable_identity)}"
# Inner code first: the fan helper is signed on its own, then the app around it.
codesign --force --options runtime --sign "${identity:--}" "$app/Contents/MacOS/qol-fan-helper"
codesign --force --sign "${identity:--}" --entitlements App/Resources/BigQoL.entitlements "$app"
echo "Built $app (signed with ${identity:-ad-hoc})"
if [ -z "$identity" ]; then
  echo "Note: no valid signing certificate was found, so macOS will ask for permissions again after every rebuild."
  echo "To fix that: Xcode > Settings > Accounts > Manage Certificates > + > Apple Development."
fi
