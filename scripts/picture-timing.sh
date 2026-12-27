#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for GitHub's Macs: it opens windows and records the screen."; exit 3; }
cd "$(dirname "$0")/.." || exit 1
work=$(mktemp -d) && work=$(cd "$work" && pwd -P) && [ -n "$work" ] || exit 1
trap 'pkill -f "$work/" 2>/dev/null; rm -rf "$work"' EXIT
echo "START $(sw_vers -productVersion) $(sw_vers -buildVersion) $(git rev-parse HEAD)"
app="$work/Color.app/Contents"
mkdir -p "$app/MacOS"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -o "$work/tool" Tests/PictureTiming/main.swift || exit 1
cp "$work/tool" "$app/MacOS/Color"
/usr/bin/plutil -create xml1 "$app/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string test.example.color "$app/Info.plist"
/usr/bin/plutil -insert CFBundleName -string Color "$app/Info.plist"
/usr/bin/plutil -insert CFBundleExecutable -string Color "$app/Info.plist"
/usr/bin/plutil -insert CFBundlePackageType -string APPL "$app/Info.plist"
/usr/bin/codesign -f -s - "$work/Color.app" || exit 1
"$work/tool" check || exit 1
for try in 1 2 3 4; do
  "$work/tool" run "$app/MacOS/Color" $((1000 - SECONDS)) "$work/next"
  code=$?
  [ "$code" = 7 ] && [ "$SECONDS" -lt 880 ] || break
  pkill -f "$work/"
  sleep 2
done
echo "FINISHED $code AT $SECONDS s"
exit "$code"
