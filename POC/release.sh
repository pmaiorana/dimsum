#!/bin/sh
# Builds, notarizes and publishes a dimsum release, then updates appcast.xml so Sparkle sees it.
# Usage: POC/release.sh <version> "<Developer ID Application identity or SHA-1>"
#
# One-time setup:
#   - A "Developer ID Application" certificate in your keychain.
#   - Notarization credentials saved as a keychain profile named dimsum-notary:
#       xcrun notarytool store-credentials dimsum-notary --apple-id <apple id> --team-id <team id>
#   - Sparkle's private signing key in your login Keychain (made by Vendor/Sparkle-*/bin/generate_keys).
set -e
version="$1"
identity="$2"
if [ -z "$version" ] || [ -z "$identity" ]; then
    echo "Usage: POC/release.sh <version> \"<Developer ID Application identity>\"" >&2
    exit 1
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
sparkle="$("$root/POC/fetch-sparkle.sh")"
plist="$root/POC/Info.plist"
repo="pmaiorana/dimsum"

# Version: the visible one from the argument, the build number one higher than last time.
build=$(( $(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$plist") + 1 ))
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build" "$plist"

DIMSUM_RELEASE=1 "$root/POC/build-app.sh" "$identity"

out="$root/build/release/$version"
rm -rf "$out"
mkdir -p "$out"
zip="$out/dimsum-$version.zip"

# Notarize, staple the ticket to the app, then zip the stapled app for distribution.
ditto -c -k --keepParent "$root/build/dimsum.app" "$zip"
xcrun notarytool submit "$zip" --keychain-profile dimsum-notary --wait
xcrun stapler staple "$root/build/dimsum.app"
rm "$zip"
ditto -c -k --keepParent "$root/build/dimsum.app" "$zip"

# Appcast: start from the published one so older entries are kept, add this release,
# and sign it with the key in the Keychain.
[ -f "$root/appcast.xml" ] && cp "$root/appcast.xml" "$out/appcast.xml"
"$sparkle/bin/generate_appcast" --download-url-prefix "https://github.com/$repo/releases/download/v$version/" "$out"

# Publish the download first, so the appcast never points at a missing file.
gh release create "v$version" "$zip" --repo "$repo" --title "dimsum $version" --generate-notes
cp "$out/appcast.xml" "$root/appcast.xml"
git -C "$root" add POC/Info.plist appcast.xml
git -C "$root" commit -m "Release $version"
git -C "$root" push
echo "Released dimsum $version (build $build)"
