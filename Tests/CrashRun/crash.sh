#!/bin/bash
set -u -o pipefail
usage() { echo "Usage: crash.sh build COMMIT WORK_FOLDER, or crash.sh run COMMIT WORK_FOLDER PLAN MINUTES, plans: smoke fresh big big-every permissions quits, older with the earlier build in WORK_FOLDER/older"; exit 2; }
[ "${RECALL_CLOUD_JOB:-}" = 1 ] || { echo "Only for cloud Macs. Set RECALL_CLOUD_JOB=1 there."; exit 3; }
[ "$(sysctl -n kern.hv_vmm_present)" = 1 ] || { echo "Only for virtual Macs."; exit 3; }
part=${1:-} commit=${2:-} work=${3:-}
[ -n "$commit" ] && [ -n "$work" ] || usage
here=$(cd "$(dirname "$0")" && pwd)
app="$work/app/build/Recall.app"
finish() { echo "HOUR FINISHED $1 AT $(date +%s)"; exit "$1"; }
echo "START $(date +%s) CPUS $(sysctl -n hw.ncpu) MEM_GB $(($(sysctl -n hw.memsize) / 1073741824)) MACOS $(sw_vers -productVersion) MACHINE $(ioreg -rd1 -c IOPlatformExpertDevice | grep IOPlatformUUID | shasum -a 256 | cut -c1-12)"
if [ "$part" = run ]; then
    [ $# = 5 ] || usage
    /usr/bin/codesign --verify --deep --strict "$app" || finish 24
    [ "$(cat "$work/commit.txt")" = "$commit" ] || { echo "The build is from another commit"; finish 26; }
    echo "APP $commit TOOLS $(git -C "$here" rev-parse HEAD) PROGRAM $(shasum -a 256 "$app/Contents/MacOS/RecallApp" | cut -c1-16)"
    if [ "$4" = older ]; then
        /usr/bin/codesign --verify --deep --strict "$work/older/app/build/Recall.app" || finish 24
        echo "OLDER $(cat "$work/older/commit.txt") VERSION $(plutil -extract CFBundleShortVersionString raw "$work/older/app/build/Recall.app/Contents/Info.plist") NEWER VERSION $(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
    fi
    xcrun swiftc -O -swift-version 5 "$here/work.swift" -o "$work/system-windows" > "$work/compile-system-windows.log" 2>&1 || { grep -m5 error: "$work/compile-system-windows.log"; finish 25; }
    echo "CHECKS pause hidden steps picture system-windows"
    /usr/bin/python3 -B "$here/crash.py" "$work" "$app" "$commit" "$4" "$5" 2>&1
    finish $?
fi
[ "$part" = build ] || usage
mkdir -p "$work/models"
git clone -q --no-checkout "$(git -C "$here" rev-parse --show-toplevel)" "$work/app" || finish 20
cd "$work/app" || finish 20
git cat-file -e "$commit^{commit}" 2>/dev/null || git fetch -q "${RECALL_SOURCE:-https://github.com/Harsha0912/recall.git}" "$commit" || finish 21
git -c advice.detachedHead=false checkout -q --detach "$commit" || finish 21
echo "APP $(git rev-parse HEAD) TOOLS $(git -C "$here" rev-parse HEAD)"
build() {
    local began
    began=$(date +%s)
    RECALL_SIGN_IDENTITY=- scripts/build-app.sh > "$work/build-$1.log" 2>&1 || { grep error: "$work/build-$1.log" | head; tail -5 "$work/build-$1.log"; finish 23; }
    echo "BUILD $1 SECONDS $(($(date +%s) - began))"
}
for try in 1 2 3 4; do
    swift package resolve > "$work/resolve.log" 2>&1 && break
    echo "DOWNLOAD FAILED, try $try"
    [ "$try" = 4 ] && { grep error: "$work/resolve.log" | head -5; finish 22; }
    sleep 45
done
build plain
for program in RecallApp recall; do
    /usr/bin/python3 -I "$here/frame_scan.py" "build/Recall.app/Contents/MacOS/$program" > "$work/scan-$program.txt" 2>&1
    echo "SCAN $program EXIT $? $(grep -m1 'TOO SMALL' "$work/scan-$program.txt" | sed 's/^.*records/records/')"
    grep -A6 'TOO SMALL [1-9]' "$work/scan-$program.txt" | cut -c1-220
    grep -E 'Error' "$work/scan-$program.txt" | tail -2
done
cp "$here/fill.swift" Sources/RecallCLI/FillCommand.swift
cp "$here/check.swift" Sources/RecallStorage/CrashCheck.swift
cp "$here/writer.swift" Sources/RecallApp/CrashWriter.swift
/usr/bin/python3 -I - <<'P' || finish 27
def once(path, old, new):
    text = open(path).read()
    assert text.count(old) == 1, path
    open(path, "w").write(text.replace(old, new))
line = "    public func readKey(named name: KeyName) throws -> Data? {\n"
once("Sources/RecallKeychain/KeychainKeyStore.swift", line, line + '        if service.hasPrefix("crashtest.") {\n            return Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &+ name.rawValue.count) })\n        }\n')
once("Sources/RecallCLI/DebugCommand.swift", "[SimulateCommand.self, RowsCommand.self]", "[SimulateCommand.self, RowsCommand.self, FillCommand.self, CrashCheckCommand.self, CallSoundCommand.self, MadeUpPagesCommand.self, LocalVideosCommand.self]")
line = "                self.context = context\n"
once("Sources/RecallApp/AppDelegate.swift", line, line + "                CrashWriter.start(context.database, in: directory)\n")
P
/usr/bin/python3 -I "$here/quit_log.py" || finish 28
build test
/usr/bin/plutil -replace CFBundleIdentifier -string test.example.recall-crash "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign - --identifier test.example.recall-crash --preserve-metadata=entitlements,flags,runtime "$app" 2>&1 | tail -1
/usr/bin/codesign --verify --deep --strict "$app" || finish 24
tools="-target arm64-apple-macosx14.0"
xcrun swiftc $tools -O -swift-version 5 "$here/work.swift" -o "$work/work" > "$work/compile-work.log" 2>&1 || { grep -m5 error: "$work/compile-work.log"; finish 25; }
xcrun swiftc $tools -O -swift-version 5 "$here/helper.swift" -o "$work/helper" > "$work/compile-helper.log" 2>&1 || { grep -m5 error: "$work/compile-helper.log"; finish 25; }
xcrun swiftc $tools -O -swift-version 5 -parse-as-library "$here/window.swift" -o "$work/window" > "$work/compile-window.log" 2>&1 || { grep -m5 error: "$work/compile-window.log"; echo "WINDOW NOT BUILT"; }
xcrun clang $tools -fobjc-arc -framework Cocoa -Wl,-undefined,dynamic_lookup "$here/display.m" -o "$work/display" > "$work/compile-display.log" 2>&1 || { grep -m5 error: "$work/compile-display.log"; finish 25; }
bundle="$work/Meeting.app/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources"
cp "$work/work" "$bundle/MacOS/Meeting"
/usr/bin/plutil -create xml1 "$bundle/Info.plist"
for pair in "CFBundleIdentifier test.example.meeting" "CFBundleName Meeting" "CFBundleExecutable Meeting" "CFBundlePackageType APPL"; do
    /usr/bin/plutil -insert "${pair% *}" -string "${pair#* }" "$bundle/Info.plist"
done
/usr/bin/say "We should review the budget on Thursday, and the delivery is late again, so the launch moves. Can you check the numbers before the meeting?" -o "$bundle/Resources/1.aiff"
git rev-parse HEAD > "$work/commit.txt"
echo "PROGRAM $(shasum -a 256 "$app/Contents/MacOS/RecallApp" | cut -c1-16)"
pack="$work/pack"
mkdir -p "$pack/app/build" "$pack/models"
ditto "$app" "$pack/app/build/Recall.app"
ditto "$work/Meeting.app" "$pack/Meeting.app"
for name in work helper window display commit.txt; do [ ! -e "$work/$name" ] || ditto "$work/$name" "$pack/$name"; done
ditto -c -k "$pack" "$work/Recall-test-only.zip" || finish 29
echo "BUILD FINISHED 0 AT $(date +%s)"
