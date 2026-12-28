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
cat "$log"
