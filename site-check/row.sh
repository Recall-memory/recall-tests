#!/bin/bash
set -u -o pipefail
here=$(cd "$(dirname "$0")" && pwd); out=$1; mkdir -p "$out/pics"; bad=0
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for a GitHub Mac"; exit 2; }
echo "MAC macOS $(sw_vers -productVersion)"
"${CHROMEWEBDRIVER:+$CHROMEWEBDRIVER/}chromedriver" --port=4455 > "$out/chromedriver.txt" 2>&1 &
driver=$!; sleep 3
perl -e 'alarm shift; exec @ARGV' 200 python3 -I "$here/row.py" https://recall-memory.com/ "$out/pics" chrome-mac || bad=1
kill "$driver"; echo "RESULT $bad"; exit "$bad"
