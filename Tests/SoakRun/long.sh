#!/bin/bash
set -u -o pipefail
part=${1:-} scale=${2:-} folder=${3:-}
cd "$(dirname "$0")/../.." || exit 3
flags="--disable-keychain -c release -Xswiftc -enable-testing -j 3"
case "$part" in
build)
  echo "HEAD $(git rev-parse HEAD) MACOS $(sw_vers -productVersion) CPUS $(sysctl -n hw.ncpu) GB $(($(sysctl -n hw.memsize) / 1073741824))"
  log=$(mktemp -t long-build)
  swift build $flags --product SoakRun > "$log" 2>&1 || { grep error: "$log" | head -20; tail -5 "$log"; exit 1; }
  echo "BUILT"
  exit 0
  ;;
first) minutes=14 scale=5 second=4 planting=plants ;;
long) minutes=${LONG_MINUTES:-279} second=8 planting=none ;;
*) echo "usage: long.sh build | first 5 <folder> | long <scale> <folder>"; exit 2 ;;
esac
case "$folder" in */recall-hunt-data/*) ;; *) echo "the folder has to be under recall-hunt-data"; exit 2 ;; esac
mkdir -p "$(dirname "$folder")"
/usr/bin/python3 -I Tests/SoakRun/long.py "$(swift build $flags --show-bin-path)/SoakRun" "$folder" "$minutes" "$scale" "$second" "$planting"
