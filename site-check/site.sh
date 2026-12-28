#!/bin/bash
set -u -o pipefail
here=$(cd "$(dirname "$0")" && pwd); out=$1; kind=$2; mkdir -p "$out/pics"; p=$(mktemp -d /private/tmp/site.XXXXXX); bad=0
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for a GitHub Mac"; exit 2; }
live=https://recall-memory.com; mkdir -p "$p/www/new"
cp -R "$here/pack/files/." "$p/www/new/"
if [ -n "${ROW_ONLY:-}" ]; then : > "$p/live.txt"; else python3 -I "$here/files.py" list "$here/pack" > "$p/live.txt"; fi
while IFS= read -r f; do
  mkdir -p "$p/www/new/$(dirname "$f")"; from=$f; case "$f" in *.html) from=${f%.html};; esac
  curl -fsS "$live/$from" -o "$p/www/new/$f" < /dev/null || echo "MISS live file $f"
done < "$p/live.txt"
[ -n "${ROW_ONLY:-}" ] || python3 -I "$here/files.py" verify "$here/pack" "$p/www/new" || bad=1
cp -R "$p/www/new" "$p/www/nogl"; cp -R "$p/www/new" "$p/www/today"
curl -fsS "$live/" -o "$p/www/today/index.html"; for f in site.css site.js; do curl -fsS "$live/$f" -o "$p/www/today/$f"; done
python3 -I - "$p/www/nogl/index.html" <<'P'
import sys
path = sys.argv[1]; text = open(path).read(); assert text.count("<head>") == 1
open(path, "w").write(text.replace("<head>", "<head><script>const real=HTMLCanvasElement.prototype.getContext;HTMLCanvasElement.prototype.getContext=function(kind,...rest){return String(kind).startsWith('webgl')?null:real.call(this,kind,...rest)};</script>"))
P
(cd "$p/www" && exec python3 -I -m http.server 8765 --bind 127.0.0.1 > /dev/null 2>&1) &
server=$!; local=http://127.0.0.1:8765; sleep 2

if [ "$kind" = mac ]; then
  echo "MAC macOS $(sw_vers -productVersion)"
  swiftc -swift-version 5 -O "$here/../stranger/drive.swift" -o "$p/drive" 2> "$p/swift.txt" || { grep error: "$p/swift.txt"; exit 4; }
  want=$(gh api repos/Harsha0912/recall/releases/latest -q '.assets[]|select(.name=="Recall.dmg").digest'); echo "RELEASE $(gh api repos/Harsha0912/recall/releases/latest -q .tag_name) $want"
  buttons="big right"; [ ! -e "$here/pack/today-only" ] || { buttons=""; echo "Today's page, so no download test"; }
  for button in $buttons; do
    [ ! -e "$HOME/Downloads/Recall.dmg" ] || { echo "MISS an old file is there"; bad=1; }
    WALK_DIR="$out" WALK_SITE="$local/new/" WALK_BUTTON=$button perl -e 'alarm shift; exec @ARGV' 240 "$p/drive" direct > "$p/driver-$button.txt" 2>&1 < /dev/null || bad=1
    grep -E '^EVT' "$p/driver-$button.txt" | cut -f3- | sed "s/^/$button	/"; grep -q '	miss	' "$p/driver-$button.txt" && bad=1
    n=$(ls "$HOME/Downloads" | grep -ci '^Recall.*\.dmg$'); have=sha256:$(shasum -a 256 "$HOME/Downloads/Recall.dmg" | cut -d' ' -f1)
    if [ "$n" = 1 ] && [ -n "$want" ] && [ "$have" = "$want" ]; then echo "GOOD $button button: one file, the newest release"; else echo "MISS $button button: $n files, $have"; bad=1; fi
    mv "$HOME/Downloads/Recall.dmg" "$p/$button.dmg"
  done
  pkill -x Safari; sleep 2
  sudo -n safaridriver --enable; safaridriver -p 4455 > "$p/safaridriver.txt" 2>&1 &
  driver=$!; sleep 3
  for v in new:usual nogl:nogl; do
    perl -e 'alarm shift; exec @ARGV' 300 python3 -I "$here/safari.py" "$local/${v%:*}/" "$out/pics" "${v#*:}" || bad=1
  done
  kill "$driver" "$server"; echo "RESULT $bad"; exit "$bad"
fi

mkdir "$p/InApp.app"; { echo 'let STEPS = #"""'; cat "$here/steps.js"; echo '"""#'; echo 'let ROW = #"""'; cat "$here/row.js"; echo '"""#'; echo 'let FILM = #"""'; cat "$here/film.js"; echo '"""#'; echo 'let COVER = #"""'; cat "$here/cover.js"; echo '"""#'; echo 'let PAUSE = #"""'; cat "$here/pause.js"; echo '"""#'; } > "$p/steps.swift"; sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 5 -target arm64-apple-ios26.0-simulator -sdk "$sdk" "$here/page.swift" "$p/steps.swift" -o "$p/InApp.app/InApp" || exit 6
cat > "$p/InApp.app/Info.plist" <<'L'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>example.line</string><key>CFBundleExecutable</key><string>InApp</string><key>CFBundleName</key><string>InApp</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>1</string><key>CFBundleShortVersionString</key><string>1</string><key>MinimumOSVersion</key><string>26.0</string><key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array><key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationPortrait</string><string>UIInterfaceOrientationLandscapeRight</string></array><key>UILaunchScreen</key><dict/><key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict></dict></plist>
L
codesign -f -s - "$p/InApp.app" 2>/dev/null
xcrun simctl list -j > "$p/list.json"
python3 -I - "$p/list.json" > "$p/phones.txt" <<'P'
import json, sys
d = json.load(open(sys.argv[1]))
systems = sorted((r for r in d["runtimes"] if r.get("isAvailable") and "SimRuntime.iOS-" in r["identifier"]), key=lambda r: [int(x) for x in r["version"].split(".")], reverse=True)
kinds = {t["name"]: t["identifier"] for t in d["devicetypes"]}
import os
for name in ("iPhone 17",) if os.environ.get("ROW_ONLY") else ("iPhone SE (3rd generation)", "iPhone 17", "iPad (A16)"):
    r = next((r for r in systems if kinds.get(name) in {t["identifier"] for t in r.get("supportedDeviceTypes", [])}), None)
    if r: print(kinds[name], r["identifier"], name.split("(")[0].strip().replace(" ", "-") + "-iOS-" + r["version"], sep="|")
P
cat "$p/phones.txt"; [ -s "$p/phones.txt" ] || exit 7
one() {
  local id=$1 name=$2 v=$3 seen=0 line; rm -rf /private/tmp/site-shots; mkdir /private/tmp/site-shots; xcrun simctl terminate "$id" example.line > /dev/null 2>&1
  xcrun simctl launch --console-pty "$id" example.line ${STEPS_ONLY:+steps} ${ROW_ONLY:+row} ${FILM_ONLY:+film} ${COVER_ONLY:+cover} ${PAUSE_ONLY:+pause} "${LIVE:-$local/$v/}" > "$p/app.txt" 2>&1 < /dev/null &
  for _ in $(seq 480); do
    while IFS= read -r line; do
      seen=$((seen + 1)); echo "$name $v: $line"
      case "$line" in
        *"APP MISS"*) bad=1 ;;
        *"APP shot "*) pic=$(echo "$line" | tr -d '\r' | awk '{print $3}'); sleep 1; xcrun simctl io "$id" screenshot "$out/pics/$name-$v-$pic.png" > /dev/null 2>&1 < /dev/null; touch "/private/tmp/site-shots/$pic" ;;
        *"APP end"*) return 0 ;;
      esac
    done < <(grep -a '^APP' "$p/app.txt" | tail -n +$((seen + 1)))
    sleep 0.5
  done
  echo "$name $v: MISS didn't end"; return 1
}
while IFS='|' read -r type runtime name; do
  id=$(xcrun simctl create "walk-$name" "$type" "$runtime" < /dev/null) || { bad=1; continue; }
  xcrun simctl boot "$id" < /dev/null; xcrun simctl bootstatus "$id" -b > /dev/null < /dev/null; sleep 20
  xcrun simctl install "$id" "$p/InApp.app" < /dev/null; before=$bad; bad=0; one "$id" "$name" new || bad=1
  if [ "$bad" = 1 ] && [ -z "${LIVE:-}" ] && [ ! -e "$here/pack/today-only" ]; then echo "$name: a fault, so today's page for comparison"; one "$id" "$name" today; bad=1; fi
  [ "$before" = 0 ] || bad=1
  [ -z "${ROW_ONLY:-}" ] || { xcrun simctl shutdown "$id" < /dev/null; continue; }
  xcrun simctl openurl "$id" "${LIVE:-$local/new/}" < /dev/null; sleep 30
  xcrun simctl io "$id" screenshot "$out/pics/$name-safari.png" > /dev/null 2>&1 < /dev/null
  xcrun simctl shutdown "$id" < /dev/null
done < "$p/phones.txt"
kill "$server"; echo "RESULT $bad"; exit "$bad"
