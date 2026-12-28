#!/bin/bash
{
set -u -o pipefail
[ "${CLOUD_JOB:-}" = 1 ] && [ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" = 1 ] || { echo "Only for cloud Macs."; exit 3; }
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d /private/tmp/fields.XXXXXX)
xcrun swiftc -O -swift-version 5 "$here/look.swift" -o "$work/look" 2>&1 | grep error: && exit 25
/usr/bin/python3 -B "$here/fields.py" "$work" "$1"
exit $?
}
