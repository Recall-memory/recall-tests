#!/bin/bash
set -u -o pipefail
here=$(cd "$(dirname "$0")" && pwd); want=$1; out=$2
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for a GitHub Mac"; exit 2; }
p=$(mktemp -d /private/tmp/stranger.XXXXXX); mkdir "$p/pics"; mkdir -p "$out"; log="$p/output.txt"
history="$HOME/Library/Application Support/Recall"
limit() { perl -e 'my $t = shift; my $c = fork; if (!$c) { setpgrp(0, 0); exec @ARGV; exit 127 } $SIG{ALRM} = sub { kill "KILL", -$c; print "TIME LIMIT $t\n" }; alarm $t; 1 until waitpid($c, 0) == $c; exit($? & 127 ? 125 : $? >> 8)' "$@" < /dev/null; }
say() { echo "$*" | tee -a "$log"; }
fault() { bad=$((bad+1)); say "FAULT $*"; }
clean() { grep -vE '^(Authority|origin)' | sed -E 's/Developer ID Application:.*/(signer left out)/'; }
seal() { tar -C "$p" -cf "$p/all.tar" pics output.txt driver.txt && openssl smime -encrypt -binary -aes256 -outform DER -in "$p/all.tar" -out "$out/walk.sealed" "$here/lock.pem" && say "SEALED $(stat -f %z "$out/walk.sealed")"; }
trap 'pkill -x RecallApp; seal' EXIT
bad=0; : > "$p/driver.txt"
say "MAC macOS $(sw_vers -productVersion) $(sw_vers -buildVersion), wanted Recall $want"
for x in /Applications/Recall.app "$HOME/Applications/Recall.app" "$history" "$HOME/Recall" "$HOME/Downloads/Recall.dmg"; do [ ! -e "$x" ] || { say "STOP not a fresh Mac"; exit 3; }; done
say "GATEKEEPER $(spctl --status 2>&1 | head -1), quarantine setting $(defaults read com.apple.LaunchServices LSQuarantine 2>/dev/null || echo normal)"
swiftc -swift-version 5 -O "$here/drive.swift" -o "$p/drive" 2> "$p/swift.txt" || { grep error: "$p/swift.txt"; say "STOP doesn't compile"; exit 4; }
cat > "$p/allow.sh" <<'ALLOW'
for db in "$HOME/Library/Application Support/com.apple.TCC/TCC.db" "/Library/Application Support/com.apple.TCC/TCC.db"; do
  sudo -n sqlite3 "$db" "CREATE TEMP TABLE t AS SELECT * FROM access WHERE client='/bin/bash' AND indirect_object_identifier='UNUSED' LIMIT 1; UPDATE t SET service='$1', client='io.github.harsha0912.recall', client_type=0, csreq=NULL, auth_value=2; INSERT OR REPLACE INTO access SELECT * FROM t;"
done
sudo -n pkill -x tccd; sleep 3; exit 0
ALLOW
defaults write com.apple.TextEdit NSQuitAlwaysKeepsWindows -bool false
caffeinate -dimsu & 
version=""
drive() { WALK_DIR="$p" WALK_VOLUME="Recall $version" limit "$2" "$p/drive" "$1" > "$p/now.txt" 2>&1; local code=$?; cat "$p/now.txt" >> "$p/driver.txt"
  grep -E $'^EVT\t[0-9.]+\t(step|note|miss|good|top|link|question|password|reopen|answered|menu|order)\t' "$p/now.txt" | cut -f3- | cut -c1-260 | clean | tee -a "$log"
  [ $code = 0 ] || fault "the driver ended with $code at: $1"; bad=$((bad+$(grep -c $'\tmiss\t' "$p/now.txt"))); }
status() { python3 -I - "$history" "$1" <<'S' | tee -a "$log"
import json, os, sys
root, name = sys.argv[1:]
for file, keys in (("app-status.json", ("state", "message", "accessibilityTrusted", "screenRecording", "microphone", "loginItem")), ("control.json", ("paused",))):
    try: d = json.load(open(os.path.join(root, file)))
    except Exception as e: print("STATUS", name, file, type(e).__name__); continue
    print("STATUS", name, {k: d.get(k) for k in keys if k in d})
media = sum(len(f) for _, _, f in os.walk(os.path.join(root, "media")))
print("STATUS", name, "media files", media)
S
}
limit 40 "$p/drive" clear >> "$p/driver.txt" 2>&1

say "== 1 WEBSITE AND DOWNLOAD"; drive web 300; dmg="$HOME/Downloads/Recall.dmg"
if [ ! -s "$dmg" ]; then ls -la "$HOME/Downloads" | tee -a "$log"; say "STOP nothing was downloaded"; exit 5; fi
swiftc -O "$here/look.swift" -o "$p/look" 2>/dev/null; for x in site after-top-button; do say "PAGE $x: $("$p/look" "$p/pics/$x.png" 2>&1)"; done
say "== 2 THE FILE"
release=$(curl -fsS ${GH_TOKEN:+-H "Authorization: Bearer $GH_TOKEN"} https://api.github.com/repos/Harsha0912/recall/releases/latest) || release='{}'
expected=$(python3 -I -c 'import json,sys; r=json.load(sys.stdin); print(r.get("tag_name"), next((a["digest"].split(":")[1] for a in r.get("assets",[]) if a["name"]=="Recall.dmg"), "unknown"))' <<< "$release")
got=$(shasum -a 256 "$dmg" | cut -d' ' -f1); say "LATEST $expected"; say "GOT $got $(stat -f %z "$dmg") bytes"
if [ "${expected#* }" = unknown ] || [ "$expected" = "None unknown" ]; then say "NOTE GitHub didn't tell the checksum"; else [ "${expected#* }" = "$got" ] || fault "the download isn't the newest release's file"; [ "${expected%% *}" = "v$want" ] || fault "the newest release isn't $want"; fi
mark=$(xattr -p com.apple.quarantine "$dmg" 2>/dev/null); say "MARKED AS DOWNLOADED: ${mark:-no}"; [ -n "$mark" ] || fault "the file isn't marked as downloaded"
codesign --verify --strict "$dmg" 2>&1 | clean | tee -a "$log"; codesign --verify --strict "$dmg" 2>/dev/null && say "DMG SIGNATURE ok" || fault "the disk image's signature"
xcrun stapler validate "$dmg" 2>&1 | tail -1 | tee -a "$log"
spctl -a -t open --context context:primary-signature -v "$dmg" 2>&1 | clean | tee -a "$log"; spctl -a -t open --context context:primary-signature "$dmg" 2>/dev/null && say "DMG accepted" || fault "macOS doesn't accept the disk image"
version=$want
say "== 3 INSTALL"; drive install 240; app=/Applications/Recall.app
[ -d "$app" ] || { say "STOP Recall isn't in Applications"; exit 6; }
osascript -e "tell application \"Finder\" to eject disk \"Recall $want\"" > /dev/null 2>&1 && say "EJECTED" || { fault "ejecting"; hdiutil detach -quiet "/Volumes/Recall $want"; }
say "VERSION $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")"
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")" = "$want" ] || fault "the app's version"
codesign --verify --deep --strict "$app" 2>/dev/null && say "APP SIGNATURE ok" || fault "the app's signature"
codesign -dv "$app" 2>&1 | grep -E '^(Identifier|TeamIdentifier|Runtime)' | tee -a "$log"
spctl -a -t exec -v "$app" 2>&1 | clean | tee -a "$log"; spctl -a -t exec "$app" 2>/dev/null || fault "macOS doesn't accept the app"
xattr -p com.apple.quarantine "$app" > /dev/null 2>&1 && say "APP MARKED AS DOWNLOADED" || fault "the app isn't marked as downloaded, so macOS won't ask"
say "== 4 FIRST START"; drive open 240; status "before start"
python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("paused") is True else 1)' "$history/control.json" 2>/dev/null && say "PAUSED at first start" || fault "not clearly paused at first start"
say "== 5 THE PANEL"; drive return 900; status "after the panel"
say "RESULT macOS $(sw_vers -productVersion), Recall $want: $bad faults"
[ "$bad" = 0 ]
