#!/bin/bash
set -u
[ "${RECALL_CLOUD_JOB:-}" = 1 ] && [ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" = 1 ] || { echo "Only for cloud Macs. Set RECALL_CLOUD_JOB=1 there."; exit 3; }
[ $# = 2 ] || { echo "Usage: watch-recall.sh OUTPUT_FOLDER SECONDS"; exit 2; }
out=$1 end=$(($(date +%s) + $2)) here=$(cd "$(dirname "$0")" && pwd) known="" watchers=""
mkdir -p "$out"; log="$out/watch.log"
echo "WATCH START $(date +%s) MACOS $(sw_vers -productVersion) CPUS $(sysctl -n hw.ncpu) MEM_GB $(($(sysctl -n hw.memsize) / 1073741824))" > "$log"
began=$(date +%s); touch "$out/began"
if xcrun swiftc -O -swift-version 5 "$here/watch-helper.swift" -o "$out/helper" > "$out/compile.log" 2>&1; then echo "FREEZE WATCH built" >> "$log"; else echo "FREEZE WATCH NOT BUILT" >> "$log"; fi
while [ "$(date +%s)" -lt "$end" ] && [ ! -e "$out/stop" ]; do
    for pid in $(pgrep -x RecallApp); do
        case " $known " in *" $pid "*) ;; *)
            known="$known $pid"
            echo "APP $pid SEEN $(($(date +%s) - began))" >> "$log"
            if [ -x "$out/helper" ]; then "$out/helper" watch "$pid" 2.0 "$out" >> "$out/freezes.log" 2>&1 & watchers="$watchers $!"; fi ;;
        esac
        echo "MEMORY $(($(date +%s) - began)) $pid $(($(ps -o rss= -p "$pid" || echo 0) / 1024)) MB LOAD $(sysctl -n vm.loadavg | cut -d' ' -f2)" >> "$log"
    done
    for pid in $known; do
        case " ${gone:-} " in *" $pid "*) ;; *) kill -0 "$pid" 2>/dev/null || { gone="${gone:-} $pid"; echo "APP $pid GONE $(($(date +%s) - began))" >> "$log"; } ;; esac
    done
    sleep 15
done
sleep 5
for watcher in $watchers; do kill "$watcher" 2>/dev/null; done
mkdir -p "$out/reports"
for folder in "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports; do
    find "$folder" -maxdepth 1 -type f -iname '*recall*' -newer "$out/began" -exec cp {} "$out/reports/" \; 2>/dev/null
done
rm -f "$out/helper"
echo "REPORTS $(find "$out/reports" -type f | wc -l | tr -d ' ')" >> "$log"
echo "FREEZES $(grep -c '^HANG' "$out/freezes.log" 2>/dev/null || true) BLIND $(grep -c 'result -25211' "$out/freezes.log" 2>/dev/null || true)" >> "$log"
echo "WATCH COMPLETE $(date +%s)" >> "$log"

place() {
    [ -f "$1" ] || { echo "no sample"; return; }
    awk '/^Call graph:/ { on = 1; next }
        on && / Thread_/ { if (++threads > 1) exit; match($0, /[0-9]+/); total = substr($0, RSTART, RLENGTH) + 0; next }
        on && threads == 1 && /\(in / {
            line = $0; gsub(/^[ +!:|]+/, "", line); count = line + 0; sub(/^[0-9]+ +/, "", line); sub(/ +\+ [0-9].*/, "", line)
            if (line ~ /\(in RecallApp\)/ && line !~ /RecallApp_main|^thunk|partial apply/ && count >= total * 0.3) ours = line
            if (line !~ /\(in RecallApp\)/ && count >= total * 0.3) last = line
        }
        END { printf "%s looks, ours: %s, deepest: %s", total, (ours ? ours : "none"), (last ? last : "none") }' "$1" 2>/dev/null | cut -c1-230
}
value() { /usr/bin/plutil -extract "$2" raw -o - "$1" 2>/dev/null; }
crash() {
    local body="$out/reports/body.json" thread frame name image
    tail -n +2 "$1" > "$body"
    thread=$(value "$body" faultingThread); [ -n "$thread" ] || thread=0
    echo "CRASH $(basename "$1") $(value "$body" exception.type) $(value "$body" exception.subtype) $(value "$body" termination.indicator) thread $thread"
    for frame in 0 1 2 3 4 5 6 7 8 9; do
        image=$(value "$body" "threads.$thread.frames.$frame.imageIndex") || break
        name=$(value "$body" "threads.$thread.frames.$frame.symbol")
        echo "  $frame ${name:-offset $(value "$body" "threads.$thread.frames.$frame.imageOffset")} [$(value "$body" "usedImages.$image.name")]" | cut -c1-170
    done
    rm -f "$body"
}
{
    echo "WATCH SUMMARY"
    grep -E '^(WATCH START|FREEZE WATCH|APP )' "$log" | tail -12
    awk 'BEGIN { last = -1 } /^MEMORY/ { minute = int($2 / 60); if (minute != last) { row = row " " minute ":" $4; last = minute } if ($4 > most) most = $4 } END { print "MEMORY MB by minute" row; print "MEMORY highest " most + 0 " MB" }' "$log" | cut -c1-400
    find "$out/reports" -type f \( -name '*.ips' -o -name '*.crash' \) | head -2 | while read -r report; do crash "$report"; done
    find "$out/reports" -type f | sed 's|.*/|REPORT |' | head -5
    if [ -s "$out/freezes.log" ]; then
        awk '/^HANG/ { number[$2]++; print $3, $2, number[$2], $6 }' "$out/freezes.log" | sort -rn | head -12 | while read -r long pid number at; do
            echo "FREEZE $long s pid $pid at $((at - began)) $(place "$out/hang-$pid-$number.txt")"
        done
    fi
    grep -E '^(REPORTS|FREEZES)' "$log"
    echo "WATCH COMPLETE"
} | head -60
