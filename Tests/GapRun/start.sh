#!/bin/bash
{
set -u -o pipefail
[ $# -ge 3 ] || { echo "Usage, inside a checkout of Recall: start.sh FULL_COMMIT EMPTY_WORK_FOLDER PLAN"; exit 2; }
[ "${RECALL_CLOUD_JOB:-}" = 1 ] && [ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" = 1 ] || { echo "Only for cloud Macs. Set RECALL_CLOUD_JOB=1 there."; exit 3; }
commit=$1 work=$2 plan=$3 src=$PWD
export RECALL_CLOUD_JOB=1 GAP_END=${GAP_END:-$(($(date +%s) + 1440))}
here=$(cd "$(dirname "$0")" && pwd)
finish() { echo "GAP FINISHED $1 AT $(date +%s)"; exit "$1"; }
mkdir -p "$work/models"
echo "START $(date +%s) CPUS $(sysctl -n hw.ncpu) MEM_GB $(($(sysctl -n hw.memsize) / 1073741824)) MACOS $(sw_vers -productVersion) MACHINE $(ioreg -rd1 -c IOPlatformExpertDevice | grep IOPlatformUUID | shasum -a 256 | cut -c1-12)"
cd "$src" || finish 20
[ "$(git rev-parse HEAD)" = "$commit" ] || { echo "WRONG COMMIT $(git rev-parse HEAD)"; finish 21; }
echo "APP $commit PLAN $plan"
began=$(date +%s)
xcrun swiftc -O -swift-version 5 "$here/hands.swift" -o "$work/hands" > "$work/hands.log" 2>&1 || { grep error: "$work/hands.log" | head -5; finish 25; }
xcrun clang -fobjc-arc -framework Cocoa -o "$work/display" "$here/display.m" > "$work/display-build.log" 2>&1 || echo "NO SECOND MONITOR"
app="$src/build/Recall.app"
if [ -n "${GAP_APP:-}" ]; then
    mkdir -p "$src/build" && tar -xf "$GAP_APP" -C "$src/build" || finish 26
    echo "APP BUILT EARLIER $(shasum -a 256 "$app/Contents/MacOS/RecallApp" | cut -c1-16)"
else
    RECALL_SIGN_IDENTITY=- scripts/build-app.sh > "$work/build.log" 2>&1 || { grep error "$work/build.log" | head; tail -5 "$work/build.log"; finish 23; }
    /usr/bin/plutil -replace CFBundleIdentifier -string test.example.recall-gaps "$app/Contents/Info.plist"
    /usr/bin/codesign --force --sign - --identifier test.example.recall-gaps --preserve-metadata=entitlements,flags,runtime "$app" 2>&1 | tail -1
    echo "APP BUILT HERE $(shasum -a 256 "$app/Contents/MacOS/RecallApp" | cut -c1-16)"
fi
/usr/bin/codesign --verify --deep --strict "$app" || finish 24
echo "BUILD SECONDS $(($(date +%s) - began))"
if [ "$plan" = build ]; then
    tar -cf "$work/app.tar" -C "$src/build" Recall.app && ls -l "$work/app.tar"
    finish $?
fi
for name in Clock Filler; do
    bundle="$work/$name.app/Contents"
    mkdir -p "$bundle/MacOS"
    cp "$work/hands" "$bundle/MacOS/$name"
    /usr/bin/plutil -create xml1 "$bundle/Info.plist"
    for pair in "CFBundleIdentifier test.example.$(echo $name | tr A-Z a-z)" "CFBundleName $name" "CFBundleExecutable $name" "CFBundlePackageType APPL"; do
        /usr/bin/plutil -insert "${pair% *}" -string "${pair#* }" "$bundle/Info.plist"
    done
    /usr/bin/codesign --force --sign - "$work/$name.app" 2>/dev/null
done
/usr/bin/say -o "$work/voice.aiff" "The purple elephant ordered nineteen pancakes. Our garden budget needs another look before spring. The purple elephant paid for every pancake." || echo "NO VOICE"
/usr/bin/python3 -B "$here/gaps.py" "$work" "$app" "$plan" 2>&1
finish $?
}
