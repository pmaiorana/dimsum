#!/bin/sh
# Builds build/dimsum.app from POC/Dimsum.swift.
# Usage: POC/build-app.sh [signing identity]
#   Default is ad-hoc ("-"). Ad-hoc builds lose Accessibility permission on every rebuild;
#   signing with a real certificate (its SHA-1 from `security find-identity -v -p codesigning`)
#   keeps the permission across rebuilds.
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
identity="${1:--}"
app="$root/build/dimsum.app"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$root/POC/Info.plist" "$app/Contents/Info.plist"
cp "$root/POC/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
swiftc -O "$root/POC/Dimsum.swift" -o "$app/Contents/MacOS/dimsum"
codesign --force --options runtime --sign "$identity" "$app"
echo "Built $app"
