#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for GitHub's Macs: it opens windows and records the screen."; exit 3; }
cd "$(dirname "$0")/.." || exit 1
work=$(mktemp -d) && work=$(cd "$work" && pwd -P) && [ -n "$work" ] || exit 1
trap 'pkill -f "$work/" 2>/dev/null; rm -rf "$work"' EXIT
echo "START $(sw_vers -productVersion) $(sw_vers -buildVersion) $(git rev-parse HEAD)"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -o "$work/tool" Tests/OwnFilter/main.swift || exit 1
"$work/tool" check || exit 1
app="$work/Window.app/Contents"
mkdir -p "$app/MacOS"
cp "$work/tool" "$app/MacOS/Window"
/usr/bin/plutil -create xml1 "$app/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string test.example.window "$app/Info.plist"
/usr/bin/plutil -insert CFBundleName -string Window "$app/Info.plist"
/usr/bin/plutil -insert CFBundleExecutable -string Window "$app/Info.plist"
/usr/bin/plutil -insert CFBundlePackageType -string APPL "$app/Info.plist"
/usr/bin/codesign -f -s - "$work/Window.app" 2>/dev/null
if xcrun clang -fobjc-arc -framework Cocoa -o "$work/display" Tests/OwnFilter/display.m; then
  size=$("$work/tool" size) || exit 1
  read -r width height <<< "$size"
  RECALL_CLOUD_JOB=1 "$work/display" "$width" "$height" "$width" 0 1 &
  sleep 8
  RECALL_CLOUD_JOB=1 "$work/display" "$width" "$height" "$((width * 2))" 0 2 &
  sleep 8
fi
notes="$work/notes.txt"
sw_vers > "$notes"
NOTES="$notes" "$work/tool" run "$app/MacOS/Window"
code=$?
mkdir -p "$RUNNER_TEMP/sealed"
head -c 200000 "$notes" > "$work/even"
head -c "$((200000 - $(stat -f %z "$work/even")))" /dev/zero >> "$work/even"
/usr/bin/openssl smime -encrypt -binary -aes256 -outform DER -in "$work/even" -out "$RUNNER_TEMP/sealed/notes.sealed" Tests/OwnFilter/lock.pem 2>/dev/null || rm -f "$RUNNER_TEMP/sealed/notes.sealed"
echo "FINISHED $code AT $SECONDS s"
exit "$code"
