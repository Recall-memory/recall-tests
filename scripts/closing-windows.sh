#!/bin/bash
set -u -o pipefail
[ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" = 1 ] || { echo "Only for virtual Macs: it opens windows and records the screen."; exit 3; }
[ $# -ge 1 ] || { echo "Usage: closing-windows.sh KIND=TIMES ..."; exit 2; }
cd "$(dirname "$0")/.." || exit 1
work=$(mktemp -d) && work=$(cd "$work" && pwd -P) && [ -n "$work" ] || exit 1
trap 'pkill -f "$work/" 2>/dev/null; rm -rf "$work"' EXIT
echo "START $(sw_vers -productVersion) $(sw_vers -buildVersion) CPUS $(sysctl -n hw.ncpu)"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -o "$work/tool" Tests/ClosingWindows/main.swift 2> "$work/build.log" || { grep error: "$work/build.log"; exit 1; }
CLOSING_WINDOWS=1 TMPDIR="$work/" "$work/tool" run "$@"
code=$?
echo "FINISHED $code AT $SECONDS s"
exit "$code"
