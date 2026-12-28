#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for GitHub's Macs: it opens windows and records the screen."; exit 3; }
cd "$(dirname "$0")/.." || exit 1
work=$(mktemp -d) && work=$(cd "$work" && pwd -P) && [ -n "$work" ] || exit 1
trap 'pkill -f "$work/" 2>/dev/null; rm -rf "$work"' EXIT
echo "START $(sw_vers -productVersion) $(sw_vers -buildVersion) $(git rev-parse HEAD)"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -o "$work/tool" Tests/FilterFrames/main.swift || exit 1
"$work/tool" check || exit 1
for name in Window Other; do
  app="$work/$name.app/Contents"
  mkdir -p "$app/MacOS"
  cp "$work/tool" "$app/MacOS/$name"
  /usr/bin/plutil -create xml1 "$app/Info.plist"
  /usr/bin/plutil -insert CFBundleIdentifier -string "test.example.$name" "$app/Info.plist"
  /usr/bin/plutil -insert CFBundleName -string "$name" "$app/Info.plist"
  /usr/bin/plutil -insert CFBundleExecutable -string "$name" "$app/Info.plist"
  /usr/bin/plutil -insert CFBundlePackageType -string APPL "$app/Info.plist"
  /usr/bin/codesign -f -s - "$work/$name.app" 2>/dev/null
done
xcrun clang -fobjc-arc -framework Cocoa -o "$work/display" Tests/FilterFrames/display.m || exit 1
size=$("$work/tool" size) || exit 1
read -r width height <<< "$size"
RECALL_CLOUD_JOB=1 "$work/display" "$width" "$height" "$width" 0 1 &
sleep 8
"$work/tool" run "$work/Window.app/Contents/MacOS/Window" "$work/Other.app/Contents/MacOS/Other"
code=$?
echo "FINISHED $code AT $SECONDS s"
exit "$code"
