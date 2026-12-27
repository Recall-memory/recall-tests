#!/bin/bash
set -u -o pipefail
J=${WHOLE_FOLDER:-$PWD/.whole}; mkdir -p "$J"; J=$(cd "$J" && pwd); PART=${1:-}; [ $# = 0 ] || shift
W() { "$J/out-$1/WholeTest" "${@:2}"; }
build() {
  local from; from=$(cd "$1" && pwd) || exit 1; local out=$J/out-$2
  (cd "$from" && swift build ${WHOLE_JOBS:+-j $WHOLE_JOBS} --product WholeTest --scratch-path "$J/build-$2" -debug-info-format none -Xswiftc -enable-testing) || exit 1
  local bin; bin=$(cd "$from" && swift build --show-bin-path --product WholeTest --scratch-path "$J/build-$2" -debug-info-format none -Xswiftc -enable-testing) || exit 1
  rm -rf "$out"; mkdir -p "$out" && cp -R "$bin/WholeTest" "$bin/SQLCipher.framework" "$out/" && clang -dynamiclib -O1 -x c "$from/Tests/WholeTest/shim.c.txt" -o "$out/shim.dylib" || exit 1
  (cd "$from" && git rev-parse HEAD) > "$out/COMMIT"; echo "BUILT $2 $(cat "$out/COMMIT")"
}
disk() {
  local s=$1 small=$J/small${2:-} m=$J/disk${2:-}-$1 code; mkdir -p "$m" "$small"
  hdiutil create -size 150m -fs APFS -volname "madeup$s" -quiet "$J/$s.dmg" && hdiutil attach "$J/$s.dmg" -nobrowse -noautoopen -mountpoint "$m" -quiet || { echo "RED seed $s: no disk"; return 3; }
  WHOLE_DISK=$m W new worlds "$small/$s" "$s-$s" days=90 side=1; code=$?
  hdiutil detach "$m" -quiet || hdiutil detach "$m" -force -quiet; rm -f "$J/$s.dmg"
  if [ $code != 0 ] && [ -z "${2:-}" ]; then
    echo "AGAIN seed $s, after any red: here one cleanup on a full disk may end over the limit if the next one makes up for it. This only explains; the first answer stays red."
    WHOLE_FULL_MAY_WAIT=yes disk "$s" -again
  fi
  return $code
}
case $PART in
  build) build "$1" "$2";;
  worlds) W new worlds "$J/worlds-recall-hunt-data" "$1" days=90 side="${2:-3}";;
  low) bad=0; for s in $1; do WHOLE_LIMIT=2000000 W new worlds "$J/low-recall-hunt-data" "$s-$s" days=90 side=1 || bad=1; done; exit $bad;;
  every) W new every "$J/every-$1-recall-hunt-data" "$1" "$2" side="${3:-3}" step=1;;
  back) P=$J/out-new/WholeTest@0,$J/out-old/WholeTest@40
    if [ "$1" = early ]; then
      bad=0; for again in yes no; do for s in 1 4 5 6 7 12; do
        W new ways "$J/early-$again-recall-hunt-data" "$s-$s" kind=copy again=$again from=14 to=27 side=1 programs="$J/out-new/WholeTest@0,$J/out-old/WholeTest@14" || bad=1
      done; done; exit $bad
    fi
    if [ "$1" = delete ]; then
      bad=0; for again in yes no; do for s in 1 4 5 6 7 12; do
        WHOLE_DELETE_BACK=14 W new ways "$J/delete-$again-recall-hunt-data" "$s-$s" kind=copy again=$again from=14 to=27 side=1 press programs="$J/out-new/WholeTest@0,$J/out-old/WholeTest@14" || bad=1
      done; done; exit $bad
    fi
    if [ "$1" = app ]; then W new worlds "$J/app-recall-hunt-data" "$2" days=90 side="${3:-3}" programs="$P"
    else W new ways "$J/$1-recall-hunt-data" "$2" kind="$1" from=40 to=47 side="${3:-3}" programs="$P"; fi;;
  disks) bad=0; for s in $(seq "$1" "$2"); do disk "$s" || bad=1; done; exit $bad;;
  *) echo "part.sh build <checkout> new|old, worlds 1-10, low '4 5 10 11', every 6 20, back app|copy|into|replace|today 1-6, back early, back delete, disks 1 4"; exit 2;;
esac
