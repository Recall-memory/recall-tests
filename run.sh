#!/bin/bash
{
set -u -o pipefail
[ "${CLOUD_JOB:-}" = 1 ] && [ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" = 1 ] || { echo "Only for cloud Macs."; exit 3; }
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d /private/tmp/address.XXXXXX)
echo "START $(sw_vers -productVersion)"
xcrun swiftc -O -swift-version 5 "$here/reader.swift" -o "$work/reader" 2>&1 | grep error: && exit 25
/usr/bin/python3 -B "$here/pages.py" "$work"
code=$?
echo "FINISHED $code AT $SECONDS s"
exit "$code"
}
