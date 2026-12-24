#!/bin/sh
# Builds build/dimsum.app from POC/Dimsum.swift, with Sparkle embedded.
# Usage: POC/build-app.sh [signing identity]
#   Default is ad-hoc ("-"). Ad-hoc builds lose Accessibility permission on every rebuild;
#   signing with a real certificate (its SHA-1 from `security find-identity -v -p codesigning`)
#   keeps the permission across rebuilds.
#   Set DIMSUM_BUNDLE_ID to build a separate app that can hold its own permissions next to a release. It doesn't
#   check for updates, which would replace it with the release.
#   Set DIMSUM_RELEASE=1 to add secure timestamps, which notarization requires.
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
identity="${1:--}"
app="$root/build/dimsum.app"
sparkle="$("$root/POC/fetch-sparkle.sh")"
timestamp=""
[ -n "$DIMSUM_RELEASE" ] && timestamp="--timestamp"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp "$root/POC/Info.plist" "$app/Contents/Info.plist"
if [ -n "$DIMSUM_BUNDLE_ID" ]; then
    plutil -replace CFBundleIdentifier -string "$DIMSUM_BUNDLE_ID" "$app/Contents/Info.plist"
    plutil -replace SUEnableAutomaticChecks -bool false "$app/Contents/Info.plist"
fi
cp "$root/POC/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
ditto "$sparkle/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
swiftc -O -parse-as-library -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    "$root/POC/Dimsum.swift" -o "$app/Contents/MacOS/dimsum"

# Sign Sparkle's helpers inside out, then the framework, then the app (Sparkle's documented order).
fw="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
sign() { codesign --force --options runtime $timestamp --sign "$identity" "$@"; }
sign "$fw/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$fw/XPCServices/Downloader.xpc"
sign "$fw/Autoupdate"
sign "$fw/Updater.app"
sign "$app/Contents/Frameworks/Sparkle.framework"
sign "$app"
echo "Built $app"
