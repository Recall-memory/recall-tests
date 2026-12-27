#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for GitHub's Macs: it sets up a drive and cuts it off."; exit 3; }
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d) && work=$(cd "$work" && pwd -P) && [ -n "$work" ] || exit 1
say() { echo "Q $1"; }
within() {
    local limit=$1 count
    shift
    "$@" > "$work/step.log" 2>&1 < /dev/null &
    local pid=$!
    for count in $(seq 1 $((limit * 10))); do
        kill -0 "$pid" 2>/dev/null || { wait "$pid"; return $?; }
        sleep 0.1
    done
    kill -9 "$pid" 2>/dev/null
    return 124
}
ask() {
    local when=$1 kind=$2 what=$3 out="$work/$1-$2.txt" count
    "$work/ask" ask "$kind" "$what" > "$out" 2>&1 < /dev/null &
    for count in $(seq 1 100); do
        [ -s "$out" ] && break
        sleep 0.1
    done
    if [ -s "$out" ]; then say "$when $kind $(cat "$out")"; else say "$when $kind NO ANSWER in 10 s"; fi
}
all() {
    local kind
    for kind in parent start path; do ask "$1" "$kind" "$held"; done
    ask "$1" file "$work/drive/hold"
}

say "macOS $(sw_vers -productVersion)"
clang -O1 -Wall -Werror -o "$work/ask" "$here/Tests/QuietDrive/main.c" || exit 1
mkdir "$work/share" "$work/drive"
cp "$work/ask" "$work/share/hold"
chmod 755 "$work" "$work/share" "$work/share/hold"
share="/System/Volumes/Data$work/share"
[ -d "$share" ] || share="$work/share"
echo "\"$share\" -mapall=$(id -un) localhost" | sudo tee /etc/exports > /dev/null
within 20 sudo nfsd enable
within 20 sudo nfsd restart
sleep 5
within 30 sudo mount -t nfs -o vers=3,tcp,resvport,hard,locallocks "localhost:$share" "$work/drive" || {
    say "THE DRIVE DID NOT COME UP"
    tail -5 "$work/step.log" | cut -c1-200
    exit 1
}
"$work/drive/hold" hold > /dev/null 2>&1 < /dev/null &
held=$!
sleep 2
kill -0 "$held" 2>/dev/null || { say "THE PROGRAM DID NOT START"; exit 1; }
all before
printf 'block drop quick on lo0 proto tcp from any to any port 2049\nblock drop quick on lo0 proto tcp from any port 2049 to any\n' > "$work/rules"
within 20 sudo pfctl -E -f "$work/rules" || { say "THE DRIVE COULD NOT BE CUT OFF"; tail -3 "$work/step.log" | cut -c1-200; exit 1; }
within 20 sudo pfctl -k 0.0.0.0/0 -k 0.0.0.0/0
all cut
sleep 70
all later
result=ANSWERS
for when in cut later; do
    for kind in parent start path; do [ -s "$work/$when-$kind.txt" ] || result=HANGS; done
done
[ ! -s "$work/later-file.txt" ] || result=UNCLEAR
within 20 sudo pfctl -F rules
sleep 5
all back
kill -9 "$held" 2>/dev/null
within 20 sudo umount -f "$work/drive"
say "RESULT $result"
[ "$result" != UNCLEAR ] || exit 1
exit 0
