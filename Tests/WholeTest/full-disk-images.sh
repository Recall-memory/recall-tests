#!/bin/bash
set -u
root=${RUNNER_TEMP:?needs a folder of its own}
t=$(mktemp -d "$root/full-disk.XXXXXX") || exit 20
names=${1:-"aRealFullDisk aRealDiskThatFillsUpAgainBetweenTheTwoRuns"}
finish() {
  for v in "$t"/APFS "$t"/ExFAT; do mount | grep -q " on .*${v#/private} " && hdiutil detach -quiet "$v" -force; done
  rm -rf "$t"
}
trap finish EXIT
filter=$(for name in $names; do printf '%s' "|[./]$name[(/]"; done)
ran=0
failed=0
for fs in APFS ExFAT; do
  v=$t/$fs
  if ! { hdiutil create -quiet -size 400m -type SPARSE -fs "$fs" -volname RecallFull "$t/disk-$fs" && mkdir "$v" &&
    hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$v" "$t/disk-$fs.sparseimage"; }; then
    echo "NO DISK $fs"
    failed=$((failed + 1))
    continue
  fi
  RECALL_FULL_DISK_VOLUME=$v swift test --skip-build --disable-keychain --no-parallel --filter "${filter#|}" > "$t/$fs.log" 2>&1
  code=$?
  echo "$fs ended with $code"
  grep -E "Test run with|✘|Fatal|error:|^DISK" "$t/$fs.log" | cut -c1-420
  some=$(grep -E "Test run with [0-9]+ tests? .*(passed|failed) after" "$t/$fs.log" | grep -oE "with [0-9]+" | grep -oE "[0-9]+" | tail -1)
  lines=$(grep -c "^DISK $fs " "$t/$fs.log")
  ran=$((ran + ${some:-0}))
  if [ "$code" != 0 ] || [ "${some:-0}" != 2 ] || [ "$lines" != 13 ]; then
    echo "$fs: red, ${some:-0} of 2 tests and $lines of 13 cases"
    failed=$((failed + 1))
  fi
  hdiutil detach -quiet "$v" -force
done
echo "CHECKS: $ran ran, $failed failed"
exit $((failed > 0))
