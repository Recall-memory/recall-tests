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
pack)
  bin=$(swift build $flags --show-bin-path) || exit 1
  mkdir -p "$scale"
  cp -R "$bin/SoakRun" "$bin/SQLCipher.framework" "$bin"/*.bundle "$scale/" || exit 1
  if otool -L "$bin/SoakRun" | grep libswiftCompatibilitySpan > /dev/null; then
    cp "$(dirname "$(xcrun --find swift)")/../lib/swift-6.2/macosx/libswiftCompatibilitySpan.dylib" "$scale/" || exit 1
  fi
  ls -la "$scale"
  otool -L "$scale/SoakRun" | grep @
  exit 0
  ;;
first) minutes=14 scale=5 second=4 planting=plants ;;
long) minutes=${LONG_MINUTES:-279} second=8 planting=none ;;
compare) minutes=100 second=1 planting=none ;;
*) echo "usage: long.sh build | pack <folder> | first 5 <folder> | long|compare <scale> <folder>"; exit 2 ;;
esac
case "$folder" in */recall-hunt-data/*) ;; *) echo "the folder has to be under recall-hunt-data"; exit 2 ;; esac
mkdir -p "$(dirname "$folder")"
program=${LONG_PROGRAM:-$(swift build $flags --show-bin-path)/SoakRun}
/usr/bin/python3 -I Tests/SoakRun/long.py "$program" "$folder" "$minutes" "$scale" "$second" "$planting"
