#!/bin/bash
set -u -o pipefail
[ $# = 4 ] || { echo "ends with 0 green, 4 nothing lost but not enough tested, else red. usage: trial.sh <minutes> <scale> <seed> <new work folder under recall-hunt-data>"; exit 2; }
minutes=$1 scale=$2 seed=$3 work=$4
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.." || exit 3
case "$work" in */recall-hunt-data/*) ;; *) echo "the work folder has to be under recall-hunt-data"; exit 2 ;; esac
[ ! -e "$work" ] || { echo "the work folder is already there"; exit 2; }
mkdir -p "$(dirname "$work")"
echo "TRIAL $(date '+%Y-%m-%d %H:%M:%S') HEAD $(git rev-parse HEAD) CHANGED $(git status --porcelain | wc -l | tr -d ' ') MACOS $(sw_vers -productVersion) CPUS $(sysctl -n hw.ncpu) VIRTUAL $(sysctl -n kern.hv_vmm_present) SCALE $scale SEED $seed"
[ -n "${RECALL_FIRST_CHECK:-}" ] && { echo "NOTHING TESTED, only the first check"; exit 0; }
flags="--disable-keychain -c release -Xswiftc -enable-testing -j ${SOAK_JOBS:-6}"
log=$(mktemp -t soak-build)
began=$(date +%s)
swift build $flags --product SoakRun > "$log" 2>&1 || { grep error: "$log" | head -20; tail -5 "$log"; exit 1; }
echo "BUILT in $(($(date +%s) - began)) s"
program="$(swift build $flags --show-bin-path)/SoakRun"
/usr/bin/python3 -I "$here/lives.py" "$program" "$work" $((41000 + RANDOM % 2000)) "$minutes" "$scale" "$seed"
code=$?
echo "TOOK $(($(date +%s) - began)) s, CODE $code"
[ "$code" = 0 ] || tail -c 6000 "$work/run.log"
exit "$code"
