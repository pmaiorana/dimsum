#!/bin/sh
# Builds, notarizes and publishes a dimsum release, then updates appcast.xml so Sparkle sees it.
# Usage: POC/release.sh <version>
#
# Signing and notarization go through the Apple account signed in to Xcode (Settings → Accounts),
# the same as Organizer's Direct Distribution. Apple holds the Developer ID certificate, so none
# is needed in the keychain, and no notarytool credentials either.
#
# One-time setup:
#   - Xcode signed in to an account on team 84HBFJDM48.
#   - Sparkle's private signing key in your login Keychain (made by Vendor/Sparkle-*/bin/generate_keys).
#   - gh signed in with push access to pmaiorana/dimsum.
set -e
version="$1"
if [ -z "$version" ]; then
    echo "Usage: POC/release.sh <version>" >&2
    exit 1
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
sparkle="$("$root/POC/fetch-sparkle.sh")"
plist="$root/POC/Info.plist"
repo="pmaiorana/dimsum"

# Version: the visible one from the argument, the build number one higher than last time.
build=$(( $(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$plist") + 1 ))
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build" "$plist"

out="$root/build/release/$version"
rm -rf "$out"
mkdir -p "$out"
archive="$out/dimsum.xcarchive"

# Archive, upload to Apple for notarization, then wait for the notarized, stapled app.
xcodebuild -project "$root/dimsum.xcodeproj" -scheme dimsum -configuration Release \
    -destination "generic/platform=macOS" -archivePath "$archive" -allowProvisioningUpdates archive -quiet
xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$root/POC/ExportOptions.plist" \
    -exportPath "$out/upload" -allowProvisioningUpdates
"$root/POC/wait-notarized.sh" "$archive" "$out/notarized"

app="$out/notarized/dimsum.app"
xcrun stapler validate "$app"
zip="$out/feed/dimsum-$version.zip"
mkdir -p "$out/feed"
ditto -c -k --keepParent "$app" "$zip"

# Appcast: start from the published one so older entries are kept, add this release,
# and sign it with the key in the Keychain.
[ -f "$root/appcast.xml" ] && cp "$root/appcast.xml" "$out/feed/appcast.xml"
"$sparkle/bin/generate_appcast" --download-url-prefix "https://github.com/$repo/releases/download/v$version/" "$out/feed"

# Publish the download first, so the appcast never points at a missing file. Also attach an
# unversioned copy, so https://github.com/$repo/releases/latest/download/dimsum.zip always
# serves the newest release (the website's download button links there).
latest="$out/dimsum.zip"
cp "$zip" "$latest"
gh release create "v$version" "$zip" "$latest" --repo "$repo" --title "dimsum $version" --generate-notes
cp "$out/feed/appcast.xml" "$root/appcast.xml"
git -C "$root" add POC/Info.plist appcast.xml
git -C "$root" commit -m "Release $version"
git -C "$root" push
echo "Released dimsum $version (build $build)"
