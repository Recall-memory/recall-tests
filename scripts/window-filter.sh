#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for GitHub's Macs: it opens windows and records the screen."; exit 3; }
cd "$(dirname "$0")/.." || exit 1
work=$(mktemp -d) && work=$(cd "$work" && pwd -P) && [ -n "$work" ] || exit 1
trap 'pkill -f "$work/" 2>/dev/null; rm -rf "$work"' EXIT
echo "START $(sw_vers -productVersion) $(sw_vers -buildVersion) $(git rev-parse HEAD)"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -o "$work/tool" Tests/WindowFilter/main.swift || exit 1
"$work/tool" check || exit 1
app="$work/Window.app/Contents"
mkdir -p "$app/MacOS" "$work/copy"
cp "$work/tool" "$app/MacOS/Window"
/usr/bin/plutil -create xml1 "$app/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string test.example.window "$app/Info.plist"
/usr/bin/plutil -insert CFBundleName -string Window "$app/Info.plist"
/usr/bin/plutil -insert CFBundleExecutable -string Window "$app/Info.plist"
/usr/bin/plutil -insert CFBundlePackageType -string APPL "$app/Info.plist"
/usr/bin/codesign -f -s - "$work/Window.app" 2>/dev/null
cp -R "$work/Window.app" "$work/copy/"
"$work/tool" run "$app/MacOS/Window" "$work/copy/Window.app/Contents/MacOS/Window"
code=$?
echo "FINISHED $code AT $SECONDS s"
exit "$code"
