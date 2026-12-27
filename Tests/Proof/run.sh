#!/bin/bash
set -u -o pipefail
cd "$(dirname "$0")/../.." || exit 1
J=${PROOF_FOLDER:-$PWD/.proof}; mkdir -p "$J"; J=$(cd "$J" && pwd); bad=0
flags=(--scratch-path "$J/build" -debug-info-format none -Xswiftc -enable-testing ${PROOF_JOBS:+-j $PROOF_JOBS})
echo "COMMIT $(git rev-parse HEAD) ON $(git rev-parse HEAD~1), macOS $(sw_vers -productVersion)"
for product in recall ProofTest; do swift build "${flags[@]}" --product "$product" > "$J/$product.log" 2>&1 || { grep error: "$J/$product.log" | sort -u | head -20; tail -3 "$J/$product.log"; echo "DIDN'T BUILD"; exit 1; }; done
B=$(swift build "${flags[@]}" --show-bin-path); echo "BUILT $(date +%T)"
export RECALL_KEYCHAIN_SERVICE=crashtest.proof
for seed in 1 2 3 4; do
  d=$J/proof-$seed; rm -rf "$d"; mkdir -p "$d/recall-hunt-data"
  echo "PROOF seed $seed"
  "$B/recall" proof --data-dir "$d/recall-hunt-data" --seed $seed --rounds 12 || { echo "RED proof seed $seed"; bad=1; }
  "$B/recall" proof --data-dir "$d/recall-hunt-data" --look || { echo "RED look seed $seed"; bad=1; }
done
echo "MINUTES"
day() { "$B/ProofTest" "$J/minutes-recall-hunt-data" "$1" 10 "${2:-0}"; }
for n in 0 1 2; do ( e=0; for s in $(seq $((1 + n)) 3 24); do day "$s" || e=1; done; exit $e ) & done
for p in $(jobs -p); do wait "$p" || bad=1; done
for s in 1 2 3; do day $s 17 || bad=1; done
[ $bad = 0 ] && echo "ALL GREEN" || echo "NOT GREEN"; exit $bad
