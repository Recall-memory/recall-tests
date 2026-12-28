#!/bin/bash
set -u
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${CLOUD_JOB:-}" != 1 ]; then
    echo "only on a cloud Mac"
    exit 64
fi
here=$(cd "$(dirname "$0")" && pwd)
swiftc -O -o "$RUNNER_TEMP/levels" "$here/levels.swift" || exit 1
echo "macOS $(sw_vers -productVersion)"
"$RUNNER_TEMP/levels"
