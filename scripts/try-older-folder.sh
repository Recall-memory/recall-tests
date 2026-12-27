#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || { echo "STOP: only for a GitHub Mac that is thrown away afterwards"; exit 2; }
out=${1:?folder for the results}; cd "$(dirname "$0")/.."; root=$PWD
mkdir -p "$out"; out=$(cd "$out" && pwd)
D="$HOME/Recall"; N="$HOME/Library/Application Support/Recall"; A=/Applications/Recall.app; bad=0
for used in "$D" "$N" "$A"; do [ ! -e "$used" ] || { echo "STOP: $used is already there"; exit 2; }; done
say() { printf '%s %s\n' "$(date +%T)" "$1" | tee -a "$out/result.txt"; }
check() { local what=$1; shift; if "$@"; then say "right: $what"; else say "WRONG: $what"; bad=1; fi; }
copy_pid() { ps -axww -o pid=,comm= | awk -v p="$A/Contents/MacOS/RecallApp" '{ pid = $1; sub(/^ *[0-9]+ /, ""); if ($0 == p) print pid }'; }
status() { plutil -extract "$1" raw -o - "$D/app-status.json" 2> /dev/null; }
message() { osascript -l JavaScript "$root/scripts/window-order.js" "$(copy_pid)" none 2>&1; }
close_app() {
  local pid; pid=$(copy_pid); [ -n "$pid" ] || return 0
  kill $pid; for _ in $(seq 10); do [ -z "$(copy_pid)" ] && return 0; sleep 1; done
  kill -9 $pid; sleep 2
}
open_app() {
  open -g "$@" "$A"
  for _ in $(seq 60); do
    [ -n "$(copy_pid)" ] && [ "$(status pid)" = "$(copy_pid)" ] && case "$want" in
      open) [ "$(status databaseOpen)" = true ] && [ -n "$(status retention)" ] && break;;
      message) case "$(message)" in "NO MESSAGE"*) ;; *) break;; esac;;
    esac
    sleep 1
  done
  sleep 8
  cp "$D/app-status.json" "$out/$name-status.json"; screencapture -x "$out/$name.png"
  say "$name: open $(status databaseOpen), state $(status state), cleanup: $(status retention); window: $(message)"
}
recordings() { (cd "$D" && find media -type f -exec shasum -a 256 {} + | sort -k2); }
database() { (cd "$D" && shasum -a 256 recall.db); }
is_open() { [ "$(status pid)" = "$(copy_pid)" ] && [ "$(status databaseOpen)" = true ]; }
is_closed() { [ "$(status pid)" = "$(copy_pid)" ] && [ "$(status databaseOpen)" != true ]; }
cleaned() { case "$(status retention)" in ""|failed*|waiting*) return 1;; esac; }
no_message() { case "$(message)" in "NO MESSAGE"*) return 0;; esac; return 1; }
shows_message() { [ -n "$(copy_pid)" ] || return 1; case "$(message)" in "NO PROOF, no none"*) return 0;; esac; return 1; }
marked() { [ -f "$D/settings-mark.json" ] && xattr -p recall.had-settings "$D/recall.db" > /dev/null 2>&1; }
unmarked() { [ ! -e "$D/settings-mark.json" ] && ! xattr -p recall.had-settings "$D/recall.db" > /dev/null 2>&1; }
newer_is_empty() {
  local found; found=$(find "$N" -mindepth 1 -maxdepth 1 ! -name models 2> /dev/null)
  [ -z "$found" ] || { say "in the newer folder: $found"; return 1; }
}
same() { [ "$1" = "$2" ]; }

say "macOS $(sw_vers -productVersion) $(sw_vers -buildVersion)"
RECALL_SIGN_IDENTITY=- scripts/build-app.sh > "$out/build.log" 2>&1 || { say "STOP: no build"; grep -m 5 error: "$out/build.log"; exit 1; }
ditto build/Recall.app "$A"

mkdir -m 700 "$D"
echo '{"skipped": ["accessibility", "screenRecording", "microphone"]}' > "$D/onboarding.json"
echo '{"paused": true, "callMode": false, "visualRecordEnabled": true}' > "$D/control.json"
want=open; name=0-made-up-history; open_app --env "RECALL_DATA_DIR=$D"
check "a made-up history begins in the older folder" is_open
close_app
check "no settings file yet, so no marks" unmarked
for day in 400 100 1; do
  when=$(date -v-"${day}"d +%Y%m%d0000); folder=$(date -v-"${day}"d +%Y-%m-%d)
  for kind in video/mp4 audio/m4a; do
    mkdir -p "$D/media/${kind%/*}/$folder"
    file="$D/media/${kind%/*}/$folder/made-up-$day.${kind#*/}.enc"
    echo "made-up $kind, $day days old" > "$file"; touch -t "$when" "$file"
  done
done
settings='{"excludedBundleIDs": ["com.example.Diary"], "visualRecord": {"retentionDays": 3650}, "audio": {"retentionDays": 3650}, "storage": {"textRetentionDays": 3650, "budgetGB": 500}}'
printf '%s\n' "$settings" > "$D/config.json"; before=$(recordings)
say "made-up recordings: $(wc -l <<< "$before" | tr -d ' ')"

want=open; name=1-first-start; open_app
check "the app chose the older folder by itself and opened its history" is_open
check "a cleanup ran" cleaned
check "both marks are in the older folder" marked
check "no message" no_message
check "all recordings unchanged" same "$before" "$(recordings)"
check "nothing in the newer folder" newer_is_empty
close_app

rm "$D/config.json"; closed=$(database)
want=message; name=2-file-gone; open_app
check "the message shows" shows_message
check "the history stays closed" is_closed
check "all recordings unchanged" same "$before" "$(recordings)"
check "the database is unchanged" same "$closed" "$(database)"
check "no settings file was made" test ! -e "$D/config.json"
check "nothing in the newer folder" newer_is_empty
close_app

printf '%s\n' "$settings" > "$D/config.json"
want=open; name=3-file-back; open_app
check "the history opens again" is_open
check "a cleanup ran" cleaned
check "no message" no_message
check "all recordings unchanged" same "$before" "$(recordings)"
check "the settings file is unchanged" same "$settings" "$(cat "$D/config.json")"
check "nothing in the newer folder" newer_is_empty
close_app

echo '{}' > "$D/config.json"
want=open; name=4-standard-limits; open_app
check "counter-check: a cleanup with standard limits deletes the old recordings" eval '[ "$(recordings | wc -l | tr -d " ")" -lt 6 ]'
say "left with standard limits: $(recordings | wc -l | tr -d ' ')"
close_app
[ $bad = 0 ] && say PASSED || say FAILED
exit $bad
