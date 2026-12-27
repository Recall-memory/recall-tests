#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for GitHub's Macs: it opens windows and records the screen."; exit 3; }
cd "$(dirname "$0")/.." || exit 1
work=$(mktemp -d) && work=$(cd "$work" && pwd -P) && [ -n "$work" ] || exit 1
trap 'pkill -f "$work/" 2>/dev/null; rm -rf "$work"' EXIT
echo "START $(sw_vers -productVersion) $(sw_vers -buildVersion) $(git rev-parse HEAD)"
mkdir -p "$work/tools" "$work/copy" "$work/notes"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -o "$work/tools/One" Tests/FilterNames/main.swift || exit 1
"$work/tools/One" check || exit 1
cp "$work/tools/One" "$work/tools/Two"
/usr/bin/codesign -f -s - -i One "$work/tools/One" || exit 1
/usr/bin/codesign -f -s - -i Two "$work/tools/Two" || exit 1
for name in Color Other; do
  app="$work/$name.app/Contents"
  mkdir -p "$app/MacOS"
  cp "$work/tools/One" "$app/MacOS/$name"
  /usr/bin/plutil -create xml1 "$app/Info.plist"
  /usr/bin/plutil -insert CFBundleIdentifier -string "test.example.$(echo "$name" | tr '[:upper:]' '[:lower:]')" "$app/Info.plist"
  /usr/bin/plutil -insert CFBundleName -string "$name" "$app/Info.plist"
  /usr/bin/plutil -insert CFBundleExecutable -string "$name" "$app/Info.plist"
  /usr/bin/plutil -insert CFBundlePackageType -string APPL "$app/Info.plist"
  /usr/bin/codesign -f -s - "$work/$name.app" || exit 1
done
cp -R "$work/Color.app" "$work/copy/"
for try in 1 2 3 4; do
  "$work/tools/One" run "$work/Color.app/Contents/MacOS/Color" "$work/copy/Color.app/Contents/MacOS/Color" "$work/Other.app/Contents/MacOS/Other" "$work/tools/One" "$work/tools/Two" "$work/notes" $((900 - SECONDS)) "$work/next"
  code=$?
  [ "$code" = 7 ] && [ "$SECONDS" -lt 780 ] || break
  pkill -f "$work/"
  sleep 2
done
echo "FINISHED $code AT $SECONDS s"
exit "$code"
