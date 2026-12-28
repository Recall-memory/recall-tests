#!/bin/bash
{
set -u -o pipefail
[ "${CLOUD_JOB:-}" = 1 ] && [ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" = 1 ] || { echo "Only for cloud Macs."; exit 3; }
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d /private/tmp/quiet.XXXXXX)
/usr/bin/python3 -B "$here/quiet.py" "$work" "$1"
exit $?
}
