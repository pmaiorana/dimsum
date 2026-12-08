#!/bin/sh
# Waits for Apple to finish notarizing an archive uploaded with ExportOptions.plist,
# then exports the notarized, stapled app.
# Usage: POC/wait-notarized.sh <path to .xcarchive> <export folder> [timeout seconds, default 1800]
archive="$1"
out="$2"
limit="${3:-1800}"
if [ -z "$archive" ] || [ -z "$out" ]; then
    echo "Usage: POC/wait-notarized.sh <archive> <export folder> [timeout seconds]" >&2
    exit 1
fi
waited=0
while :; do
    if result=$(xcodebuild -exportNotarizedApp -archivePath "$archive" -exportPath "$out" 2>&1); then
        echo "$result" | tail -n 2
        exit 0
    fi
    case "$result" in
        *"is processing"*) ;;
        *) echo "$result" >&2; exit 1 ;;
    esac
    if [ "$waited" -ge "$limit" ]; then
        echo "Gave up after ${limit}s; Apple is still processing." >&2
        exit 1
    fi
    sleep 20
    waited=$((waited + 20))
done
