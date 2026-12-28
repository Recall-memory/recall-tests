#!/bin/bash
set -u -o pipefail
here=$(cd "$(dirname "$0")" && pwd); kind=$1; zip=$2; rounds=$3; out=$4
[ "${GITHUB_ACTIONS:-}" = true ] && [ "$HOME" = /Users/runner ] || { echo "Only for a GitHub Mac"; exit 2; }
id=io.github.harsha0912.recall; key=io.github.harsha0912.recall; app=/Applications/Recall.app; history="$HOME/Library/Application Support/Recall"
top=$(mktemp -d /private/tmp/first.XXXXXX); mkdir -p "$out"; log="$top/output.txt"; : > "$log"; reports="$HOME/Library/Logs/DiagnosticReports"
limit() { perl -e 'my $t = shift; my $c = fork; if (!$c) { setpgrp(0, 0); exec @ARGV; exit 127 } $SIG{ALRM} = sub { kill "KILL", -$c; print "TIME LIMIT $t\n" }; alarm $t; 1 until waitpid($c, 0) == $c; exit($? & 127 ? 125 : $? >> 8)' "$@" < /dev/null; }
say() { echo "$*" | tee -a "$log"; }
fault() { bad=$((bad+1)); say "FAULT round $n: $*"; }
seal() { tar -C "$top" -cf "$top.tar" . && openssl smime -encrypt -binary -aes256 -outform DER -in "$top.tar" -out "$out/walk.sealed" "$here/lock.pem" && say "SEALED $(stat -f %z "$out/walk.sealed")"; }
trap 'pkill -x RecallApp; seal' EXIT
n=0; bad=0; good=0; red=0; script=0; broken=0; left_mic=0
say "MAC macOS $(sw_vers -productVersion) $(sw_vers -buildVersion), $kind, $rounds rounds"
for x in "$app" "$history" "$HOME/Recall"; do [ ! -e "$x" ] || { say "STOP not a fresh Mac"; exit 3; }; done
swiftc -swift-version 5 -O "$here/drive.swift" -o "$top/drive" 2> "$top/swift.txt" || { grep error: "$top/swift.txt"; say "STOP doesn't compile"; exit 4; }
mkdir "$top/app" && ditto -xk "$zip" "$top/app" && ditto "$top/app/Recall.app" "$app" && rm -rf "$top/app" || { say "STOP the app can't be unpacked"; exit 5; }
codesign --verify --deep --strict "$app" || { say "STOP the app's signature"; exit 6; }
say "VERSION $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist"), revision $(/usr/libexec/PlistBuddy -c 'Print RecallRevision' "$app/Contents/Info.plist" 2>/dev/null), team $(codesign -dv "$app" 2>&1 | grep TeamIdentifier | cut -d= -f2)"
defaults write com.apple.TextEdit NSQuitAlwaysKeepsWindows -bool false
caffeinate -dimsu &
[ "$kind" != ways ] || mkdir -m 700 /private/tmp/recall-test-keys
drive() { [ "$broken" = 0 ] || return 0; WALK_LEFT="$left_mic" WALK_DIR="$p" WALK_VOLUME="Recall" limit "$2" "$top/drive" "$1" > "$p/now.txt" 2>&1; local code=$?; cat "$p/now.txt" >> "$p/driver.txt"
  grep -E $'^EVT\t[0-9.]+\t(note|miss|good|question|reopen|answered|menu|order|panel)\t' "$p/now.txt" | cut -f3- | cut -c1-240 | sed "s/^/$n /" | tee -a "$log"
  if [ $code = 125 ] && ! grep -q "TIME LIMIT" "$p/now.txt"; then broken=1; sleep 5; say "SCRIPT round $n: my driver broke off at: $1"; find "$reports" -newer "$p/start" -iname "drive*" -exec cp {} "$p/" \;
  elif [ $code != 0 ]; then fault "the driver ended with $code at: $1"; fi; bad=$((bad+$(grep -c $'\tmiss\t' "$p/now.txt"))); }
status() { [ "$broken" = 0 ] || return 0; python3 -I - "$history" "$1" "$2" "$n" <<'S' | tee -a "$log"
import json, os, sys
root, name, want, n = sys.argv[1:]
def read(file):
    try: return json.load(open(os.path.join(root, file)))
    except Exception: return {}
s, c = read("app-status.json"), read("control.json")
media = sum(len(f) for _, _, f in os.walk(os.path.join(root, "media")))
print("STATUS", n, name, {k: s.get(k) for k in ("state", "accessibilityTrusted", "screenRecording", "microphone")}, "paused", c.get("paused"), "media", media)
if want == "paused" and (c.get("paused") is not True or s.get("state") != "paused" or media): print("WRONG", n, name, "should be paused with nothing recorded")
if want == "recording" and (c.get("paused") is not False or s.get("state") != "recording"): print("WRONG", n, name, "should be recording")
S
  [ "$(tail -1 "$log" | cut -d' ' -f1)" != WRONG ] || bad=$((bad+1)); }
clear_mac() {
  [ "$kind" != ways ] || say "ON PURPOSE $(date +%s): Recall is ended and everything removed"
  pkill -x RecallApp; pkill -x TextEdit; pkill -x "System Settings"; for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x RecallApp > /dev/null || break; sleep 1; done
  pkill -9 -x RecallApp; sleep 1
  [ "$kind" != ways ] || { rm -rf /private/tmp/recall-test-keys; mkdir -m 700 /private/tmp/recall-test-keys; }
  rm -rf "$history" "$HOME/Recall" "$HOME/Documents/Note.txt"; defaults delete $id 2> /dev/null
  tccutil reset All $id > /dev/null 2>&1
  for _ in 1 2 3 4 5 6 7 8; do security delete-generic-password -s "$key" > /dev/null 2>&1 || break; done
  for db in "$HOME/Library/Application Support/com.apple.TCC/TCC.db" "/Library/Application Support/com.apple.TCC/TCC.db"; do sudo -n sqlite3 "$db" "DELETE FROM access WHERE client='$id';"; done
  sudo -n pkill -x tccd; sleep 5
  left=$(for db in "$HOME/Library/Application Support/com.apple.TCC/TCC.db" "/Library/Application Support/com.apple.TCC/TCC.db"; do sudo -n sqlite3 "$db" "SELECT service FROM access WHERE client='$id';"; done)
  [ -z "$left" ] && [ ! -e "$history" ] && ! security find-generic-password -s "$key" > /dev/null 2>&1 || fault "the Mac isn't fresh again: $left"
}
watcher=""; if [ "$kind" = ways ] && [ "${WAYS%% *}" = picker ]; then RECALL_CLOUD_JOB=1 bash "$here/watch-recall.sh" "$top/watch" 1500 > /dev/null 2>&1 & watcher=$!; fi
p="$top/r0"; mkdir -p "$p/pics"; WALK_DIR="$p" limit 40 "$top/drive" clear > "$p/driver.txt" 2>&1
end=$(( $(date +%s) + ${MINUTES:-32} * 60 ))
for n in $(seq 1 "$rounds"); do
  [ "$(date +%s)" -lt "$end" ] || { say "TIME no round $n any more"; break; }
  before=$bad; p="$top/r$n"; mkdir -p "$p/pics"; : > "$p/driver.txt"; touch "$p/start"
  broken=0; [ "$n" = 1 ] || clear_mac
  way=restart; [ "$kind" = panel ] && [ $(( (n + ${PART:-1}) % 2 )) = 0 ] && way=quiet
  cat > "$p/allow.sh" <<ALLOW
for db in "\$HOME/Library/Application Support/com.apple.TCC/TCC.db" "/Library/Application Support/com.apple.TCC/TCC.db"; do
  sudo -n sqlite3 "\$db" "CREATE TEMP TABLE t AS SELECT * FROM access WHERE client='/bin/bash' AND indirect_object_identifier='UNUSED' LIMIT 1; UPDATE t SET service='\$1', client='$id', client_type=0, csreq=NULL, auth_value=2; INSERT OR REPLACE INTO access SELECT * FROM t;"
done
[ $way = quiet ] || sudo -n pkill -x tccd
sleep 3; exit 0
ALLOW
  say "== ROUND $n, $way, $(date -u +%T)"
  if [ "$kind" = ways ]; then
    w=$(echo "$WAYS" | cut -d' ' -f"$n"); say "== WAY $w"
    if [ "$w" = ai ] || [ "$w" = ticket ] || [ "$w" = early ]; then
      limit 1080 /usr/bin/python3 -I "$here/$(case "$w" in ai) echo aiapp ;; early) echo early ;; *) echo ticket ;; esac).py" "$p" "$top/drive" > "$p/ai.txt" 2>&1; code=$?
      grep "^AI " "$p/ai.txt" | cut -c1-240 | tee -a "$log"; [ "$code" = 0 ] || { broken=1; say "SCRIPT the AI part ended with $code"; tail -3 "$p/ai.txt" | cut -c1-240; }
      bad=$((bad+$(grep -c '^AI MISS' "$p/ai.txt")))
    else drive "way-$w" 420; fi
    status "at the end of $w" any
  else
  drive open 240; status "before start" paused; left_mic=0
  if ! tail -2 "$log" | grep "^STATUS $n before start" | grep -q "'microphone': 'not-asked'" && [ "$broken" = 0 ]; then if [ "$n" = 1 ]; then fault "the microphone was already answered"; else left_mic=1; say "LEFT round $n: the microphone was still allowed, its question isn't tested"; fi; fi
  if [ "$kind" = panel ]; then drive first 300; else
    drive allow 600; status "after permissions" paused
    drive start 120; status "after start" recording
    if [ "$kind" = show ]; then drive show 1800; status "after the pictures" recording; cp "$history/app-status.json" "$p/" 2> /dev/null
    else
    drive find 300; status "after the first words" recording
    drive again 240; status "after the second start" recording
    fi
  fi
  fi
  crash=$(find "$reports" /Library/Logs/DiagnosticReports -newer "$p/start" -iname 'Recall*' 2> /dev/null); [ -z "$crash" ] || { fault "a crash report"; echo "$crash" | while read -r c; do cp "$c" "$p/"; done; }
  if [ "$broken" = 1 ] && [ "$bad" = "$before" ]; then script=$((script+1)); say "ROUND $n SCRIPT"; elif [ "$bad" = "$before" ]; then good=$((good+1)); say "ROUND $n GOOD"; [ "$n" = 1 ] || [ "$kind" = ways ] || rm -rf "$p/pics"; else red=$((red+1)); say "ROUND $n RED"; fi
done
if [ -n "$watcher" ]; then touch "$top/watch/stop"; wait "$watcher"; grep -E "^(REPORTS|FREEZES|WATCH)" "$top/watch/watch.log" | while read -r l; do say "$l"; done; fi
say "RESULT $kind macOS $(sw_vers -productVersion): $((good+red)) first starts, $good good, $red red, $script broken off by the script"
if [ "$kind" = start ] && [ "${PART:-1}" = 1 ]; then
  n=trial; p="$top/trial"; mkdir -p "$p/pics"; : > "$p/driver.txt"; touch "$p/start"; broken=0
  cp "$top/r1/allow.sh" "$p/allow.sh"; clear_mac; say "== TRIAL, not counted"; drive open 240; drive probe 240
fi
say "COMPLETE"
[ "$red" = 0 ] && [ "$good" -gt 0 ]
