#!/bin/bash
set -u -o pipefail
here=$(cd "$(dirname "$0")" && pwd); out=$1; mkdir -p "$out/pics"; page=https://recall-memory.com/; bad=0
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for a GitHub Mac"; exit 2; }
echo "MAC macOS $(sw_vers -productVersion)"
play() { perl -e 'alarm shift; exec @ARGV' 300 python3 -I "$here/cover.py" "$page" "$out/pics" "$1" || bad=1; }
sudo -n safaridriver --enable; safaridriver -p 4455 > "$out/safaridriver.txt" 2>&1 &
driver=$!; sleep 3; play safari-mac; kill "$driver"; sleep 2
"${CHROMEWEBDRIVER:+$CHROMEWEBDRIVER/}chromedriver" --port=4455 > "$out/chromedriver.txt" 2>&1 &
driver=$!; sleep 3; play chrome-mac; kill "$driver"
echo "RESULT $bad"; exit "$bad"
