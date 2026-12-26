#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || { echo "STOP: only for a GitHub Mac that is thrown away afterwards"; exit 2; }
out=${1:?folder for the results}; cd "$(dirname "$0")/.."; root=$PWD
mkdir -p "$out"; out=$(cd "$out" && pwd)
ID=io.github.harsha0912.recall.settingsfront; W="$HOME/settings-front"; mkdir -m 700 "$W" || exit 1; A="$W/SettingsFront.app"; P="$A/Contents/Info.plist"; bad=0
say() { printf '%s %s\n' "$(date +%T)" "$1" | tee -a "$out/result.txt"; }
order() { osascript -l JavaScript "$root/scripts/window-order.js" "$@" 2>&1; }
copy_pid() { ps -axww -o pid=,comm= | awk -v p="$A/Contents/MacOS/RecallApp" '{ pid = $1; sub(/^ *[0-9]+ /, ""); if ($0 == p) print pid }'; }
close_copy() {
  local pid; pid=$(copy_pid); [ -n "$pid" ] || return 0
  kill $pid; for _ in 1 2 3 4 5 6 7 8 9 10; do [ -z "$(copy_pid)" ] && return 0; sleep 1; done
  kill -9 $pid; sleep 2
}
in_front() {
  for _ in $(seq 20); do lsappinfo info -only name "$(lsappinfo front)" | grep -qF "\"$1\"" && return 0; sleep 1; done
  say "STOP: $1 isn't in front"; return 1
}
say "macOS $(sw_vers -productVersion) $(sw_vers -buildVersion)"
RECALL_VERIFICATION_ONLY=1 RECALL_SIGN_IDENTITY=- scripts/build-app.sh > "$out/build.log" 2>&1 || { say "STOP: no build"; grep -m 5 error: "$out/build.log"; exit 1; }
mv build/Recall.app "$A" && rm -f "$A/Contents/MacOS/recall"
D="$W/data"; mkdir -m 700 "$W/models"
plutil -replace CFBundleIdentifier -string "$ID" "$P"
plutil -insert LSEnvironment -dictionary "$P"
plutil -insert LSEnvironment.RECALL_DATA_DIR -string "$D" "$P"
plutil -insert LSEnvironment.RECALL_MODELS_DIR -string "$W/models" "$P"
plutil -insert LSEnvironment.RECALL_KEYCHAIN_SERVICE -string recall-settings-front "$P"
plutil -insert LSEnvironment.RECALL_TEST_HOOKS -string 1 "$P"
codesign --force --sign - --entitlements scripts/Recall.entitlements "$A" 2> /dev/null && codesign --verify --deep --strict "$A" || { say "STOP: not signed"; exit 1; }
fresh() {
  rm -rf "$W/data"; mkdir -m 700 "$D"
  echo '{"skipped": ["accessibility", "screenRecording", "microphone"]}' > "$D/onboarding.json"
  echo '{"paused": true, "callMode": false, "visualRecordEnabled": true}' > "$D/control.json"
  mkdir -p "$D/media/video/2020/01/01" "$D/media/audio/2020/01/01"
  for n in 1 2 3; do
    echo "made-up old video $n" > "$D/media/video/2020/01/01/made-up-$n.mp4.enc"
    echo "made-up old sound $n" > "$D/media/audio/2020/01/01/made-up-$n.m4a.enc"
  done
  find "$D/media" -type f -exec touch -t 202001010000 {} +
}
library() { (cd "$D" && find . -path ./media -prune -o \( -name 'recall.db*' -o -name 'config.json' \) -print; find media -type f -exec shasum -a 256 {} + | sort -k2); }
printf '%s' '{\rtf1\ansi\vieww20000\viewh15000 made-up text}' > "$W/text.rtf"

try() {
  local other=$1 want=$2 name=$3 answer= pid= began took=- before after
  before=$(library); began=$(date +%s); open -g "$A"
  for _ in $(seq 40); do
    pid=$(copy_pid); [ -n "$pid" ] && answer=$(order "$pid" "$other")
    case "$answer" in "IN FRONT"*) took=$(($(date +%s) - began)); break;; esac
    sleep 0.5
  done
  sleep 10; [ -n "$pid" ] && [ "$pid" = "$(copy_pid)" ] && answer=$(order "$pid" "$other") || answer="the copy isn't open"
  say "$name: $answer; first seen after $took s; $(order questions); active now: $(lsappinfo info -only name "$(lsappinfo front)")"
  screencapture -x "$out/$name.png" 2> /dev/null || say "no picture of $name"
  case "$answer" in "$want"*) say "right: $name";; *) say "WRONG: $name, expected $want"; bad=1;; esac
  close_copy; after=$(library)
  [ "$want" = "IN FRONT" ] || return 0
  [ "$took" != - ] && [ "$took" -le 10 ] && say "right: within 10 s" || { say "WRONG: took $took s"; bad=1; }
  if [ "$before" = "$after" ] && ! grep -q recall.db <<< "$after"; then say "right: no history begun, all six made-up recordings still there, no settings file written"
  else say "WRONG: the data folder changed"; printf 'before:\n%s\nafter:\n%s\n' "$before" "$after" >> "$out/result.txt"; bad=1; fi
}

photo() {
  local name=$1 place read; shift
  place=$(order place "$(copy_pid)")
  screencapture -x "$out/$name-screen.png"
  case "$place" in [0-9-]*,*,*,*) ;; *) say "WRONG: $name: $place"; bad=1; return 1;; esac
  screencapture -x -R "$place" "$out/$name.png" || { say "WRONG: no picture of $name"; bad=1; return 1; }
  read=$(osascript -l JavaScript "$root/scripts/read-picture.js" "$out/$name.png" "$@" 2>&1); say "$name at $place: $read"
  case "$read" in "DARK "*"ALL TEXT THERE"*) say "right: $name";; *) say "WRONG: $name"; bad=1; return 1;; esac
}
if [ "${2:-}" = dark ]; then
  perl -e 'alarm 30; exec @ARGV' osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true' > "$out/dark.log" 2>&1 || say "System Events didn't switch to dark: $(cat "$out/dark.log")"
  [ "$(defaults read -g AppleInterfaceStyle 2> /dev/null)" = Dark ] || defaults write -g AppleInterfaceStyle -string Dark
  sleep 3; say "look: $(defaults read -g AppleInterfaceStyle 2>&1)"
  fresh; echo '{"version": 1}' > "$D/settings-mark.json"
  open -a TextEdit "$W/text.rtf"; in_front TextEdit || exit 1
  open -g "$A"
  for _ in $(seq 40); do pid=$(copy_pid); [ -n "$pid" ] && case "$(order place "$pid")" in [0-9-]*,*) break;; esac; sleep 0.5; done
  sleep 3; say "$(order questions)"
  photo 1-message-dark "settings file is missing" "isn't recording" "Time Machine" "choose Always" "open it again" "Start Without It" "Not Now" "Show Folder"
  perl -e 'alarm 30; exec @ARGV' osascript -e "tell application \"System Events\" to tell (first process whose unix id is $(copy_pid)) to click (first button of window 1 whose name starts with \"Start Without It\")" > "$out/click.log" 2>&1
  say "click: exit $?, $(cat "$out/click.log")"; sleep 3
  photo 2-start-without-it-dark "Start without your old settings" "will be recorded" "Password apps" "added to that file yourself" "Start Without It" "Cancel"
  [ ! -e "$D/config.json" ] && say "right: no settings file written" || { say "WRONG: a settings file was written"; bad=1; }
  close_copy
  [ $bad = 0 ] && say PASSED || say FAILED
  exit $bad
fi

fresh; echo '{"version": 1}' > "$D/settings-mark.json"
open -a TextEdit "$W/text.rtf"; in_front TextEdit || exit 1
say "the middle of the screen: $(order middle TextEdit)"
try TextEdit "IN FRONT" 1-missing-over-textedit
open "$W"; in_front Finder || exit 1
try Finder "IN FRONT" 2-missing-over-finder
fresh; open -a TextEdit "$W/text.rtf"; in_front TextEdit || exit 1
try TextEdit "NO MESSAGE" 3-never-had-a-file
fresh; echo '{"version": 1}' > "$D/settings-mark.json"; echo '{}' > "$D/config.json"
open -a TextEdit "$W/text.rtf"; in_front TextEdit || exit 1
try TextEdit "NO MESSAGE" 4-file-is-there
[ $bad = 0 ] && say PASSED || say FAILED
exit $bad
