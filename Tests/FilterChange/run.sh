#!/bin/bash
set -u
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${CLOUD_JOB:-}" != 1 ]; then
    echo "only on a cloud Mac"
    exit 64
fi
here=$(cd "$(dirname "$0")" && pwd)
app="$RUNNER_TEMP/Changes.app/Contents"
mkdir -p "$app/MacOS" || exit 1
plutil -create xml1 "$app/Info.plist" || exit 1
plutil -insert CFBundleIdentifier -string test.example.changes "$app/Info.plist"
plutil -insert CFBundleExecutable -string changes "$app/Info.plist"
plutil -insert CFBundlePackageType -string APPL "$app/Info.plist"
swiftc -O -o "$app/MacOS/changes" "$here/changes.swift" || exit 1
codesign -f -s - "$RUNNER_TEMP/Changes.app" || exit 1
echo "macOS $(sw_vers -productVersion)"
"$app/MacOS/changes"
