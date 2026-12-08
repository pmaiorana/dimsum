#!/bin/sh
# Downloads the pinned Sparkle release into Vendor/ (not committed) and checks its hash.
# Prints the folder it unpacked to. Safe to run repeatedly.
set -e
version="2.10.1"
sha256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
root="$(cd "$(dirname "$0")/.." && pwd)"
dest="$root/Vendor/Sparkle-$version"

if [ ! -d "$dest/Sparkle.framework" ]; then
    mkdir -p "$dest"
    archive="$root/Vendor/Sparkle-$version.tar.xz"
    curl -fsSL -o "$archive" "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz"
    echo "$sha256  $archive" | shasum -a 256 -c - >&2
    tar -xJf "$archive" -C "$dest"
    rm "$archive"
fi
echo "$dest"
