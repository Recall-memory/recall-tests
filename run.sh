#!/bin/bash
{
set -u -o pipefail
[ "${CLOUD_JOB:-}" = 1 ] && [ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" = 1 ] || { echo "Only for cloud Macs."; exit 3; }
here=$(cd "$(dirname "$0")" && pwd)
tools=$(mktemp -d /private/tmp/files.XXXXXX)
chmod 755 "$tools"
xcrun swiftc -O -swift-version 5 "$here/known.swift" -o "$tools/known" || exit 25
/usr/bin/python3 -B "$here/files.py" check || exit 26
/usr/bin/python3 -B "$here/files.py" run "$1" "$tools"
exit $?
}
