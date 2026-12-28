#!/bin/bash
set -u
[ "${GITHUB_ACTIONS:-}" = "true" ] || { echo "only on a GitHub Mac"; exit 1; }
work="$(mktemp -d "$RUNNER_TEMP/folder-look.XXXXXX")"
sample="Sample $$.app"
places=("$HOME/Documents/$sample" "$HOME/Downloads/$sample" "/Applications/$sample")
stayed=""

finish() {
  if [ -n "$stayed" ]; then kill "$stayed" 2>/dev/null; fi
  for place in "${places[@]}"; do rm -rf "$place"; done
  rm -rf "$work"
}
trap finish EXIT

cat > "$work/look.swift" <<'SWIFT'
import AppKit
import Foundation

let words = CommandLine.arguments
let (way, target, answer) = (words[1], words[2], words[3])
let contents = target + "/Contents"

func tell(_ text: String) {
    try? Data((text + "\n").utf8).write(to: URL(filePath: answer), options: .atomic)
}

func askers() -> Int {
    let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
    return (all as? [[String: Any]] ?? []).filter {
        ($0[kCGWindowOwnerName as String] as? String) == "UserNotificationCenter"
    }.count
}

func look() -> String {
    switch way {
    case "read":
        do {
            return "ok \(try Data(contentsOf: URL(filePath: contents + "/Info.plist")).count)"
        } catch {
            return "refused \((error as NSError).code)"
        }
    case "list":
        do {
            let found = try FileManager.default.contentsOfDirectory(atPath: contents + "/Frameworks")
            return "ok \(found.count)"
        } catch {
            return "refused \((error as NSError).code)"
        }
    case "exists":
        return FileManager.default.fileExists(atPath: contents + "/Info.plist") ? "ok" : "refused"
    case "real":
        guard let found = realpath(contents + "/Info.plist", nil) else { return "refused \(errno)" }
        free(found)
        return "ok"
    case "names":
        let name = NSWorkspace.shared.runningApplications.first {
            $0.bundleURL?.resolvingSymlinksInPath().lastPathComponent
                == URL(filePath: target).lastPathComponent
        }?.bundleIdentifier
        return name.map { "ok \($0)" } ?? "refused"
    default:
        return "refused"
    }
}

if way == "stay" {
    tell("\(getpid())")
    Thread.sleep(forTimeInterval: 900)
    exit(0)
}

let lock = NSLock()
nonisolated(unsafe) var found: String?
let before = askers()
let begun = Date()
Thread.detachNewThread {
    let text = look()
    lock.withLock { found = text }
}
var most = before
while Date().timeIntervalSince(begun) < 12, lock.withLock({ found }) == nil {
    Thread.sleep(forTimeInterval: 0.2)
    most = max(most, askers())
}
let seconds = String(format: "%.1f", Date().timeIntervalSince(begun))
let text = lock.withLock { found } ?? "waiting"
tell("\(text) | \(seconds) s | question windows \(before) then \(most)")
exit(0)
SWIFT

xcrun swiftc -swift-version 5 -o "$work/look" "$work/look.swift" || { echo "CHECKS: 0 ran, 1 failed"; exit 1; }

bundle() {
  mkdir -p "$1/Contents/MacOS" "$1/Contents/Frameworks/Part.framework"
  cp "$work/look" "$1/Contents/MacOS/look"
  cat > "$1/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$2</string>
<key>CFBundleName</key><string>$2</string>
<key>CFBundleExecutable</key><string>look</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
  codesign --force --sign - "$1/Contents/MacOS/look" 2>/dev/null
}

for place in "${places[@]}"; do bundle "$place" "org.example.sample"; done
sw_vers

ran=0
failed=0
asked=0
case_of() {
  local name="$1" way="$2" target="$3" quiet="$4"
  local app="$work/$name.app" answer="$work/$name.txt"
  bundle "$app" "org.example.look.$name"
  open -n -g "$app" --args "$way" "$target" "$answer"
  for _ in $(seq 1 100); do [ -s "$answer" ] && break; sleep 0.2; done
  local text
  text="$(cat "$answer" 2>/dev/null || true)"
  echo "RESULT $name: ${text:-no answer}"
  ran=$((ran + 1))
  case "$text" in
    "") failed=$((failed + 1)) ;;
    waiting*)
      asked=$((asked + 1))
      if [ "$quiet" = "quiet" ]; then failed=$((failed + 1)); fi ;;
    refused*) if [ "$quiet" = "quiet" ]; then failed=$((failed + 1)); fi ;;
  esac
}

case_of applications-read read "${places[2]}" quiet
number=0
for folder in documents downloads; do
  for way in exists real list read; do case_of "$folder-$way" "$way" "${places[$number]}" open; done
  number=$((number + 1))
done

open -n -g "${places[1]}" --args stay none "$work/stay.txt"
for _ in $(seq 1 50); do [ -s "$work/stay.txt" ] && break; sleep 0.2; done
stayed="$(cat "$work/stay.txt" 2>/dev/null || true)"
case "$stayed" in *[!0-9]*|"0"|"1") stayed="" ;; esac
case_of running-names names "${places[1]}" quiet

echo "--- what macOS noted"
log show --last 8m --style compact --predicate 'subsystem == "com.apple.TCC" AND eventMessage CONTAINS "org.example.look"' 2>/dev/null \
  | grep -iE 'prompt|AUTHREQ_RESULT|SystemPolicy' | cut -c1-300 | tail -80
echo "--- end"
if [ "$asked" -eq 0 ]; then echo "NOTE: nothing waited for an answer on this Mac"; fi
echo "CHECKS: $ran ran, $failed failed"
