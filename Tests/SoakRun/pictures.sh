#!/bin/bash
set -u
reads=$1 work=$2
echo "PICTURES START $(date +%s) HEAD $(git rev-parse HEAD) $(sw_vers -productVersion) cpus $(sysctl -n hw.ncpu)"
flags="--disable-keychain -c release -Xswiftc -enable-testing"
swift build $flags --product SoakRun > "$work/build.log" 2>&1 || { grep -E 'error:' "$work/build.log" | cut -c1-300 | head -20; echo "BUILD FAILED"; exit 1; }
bin=$(swift build $flags --show-bin-path)
echo "BUILT"
for pair in "asis software" "sequence rev2" "gray fast" "find none"; do
  for v in $pair; do "$bin/SoakRun" pictures $v $reads >> "$work/run.log" 2>&1 & done
  wait
done
MallocStackLogging=vm "$bin/SoakRun" pictures pool 90 > "$work/stack.log" 2>&1 &
one=$!
for i in $(seq 1 60); do sleep 4; grep -q 'reads 50' "$work/stack.log" && break; done
vmmap "$one" 2>/dev/null | grep -E '^IOAccelerator' | awk '{for(j=1;j<=NF;j++)if($j~/^[0-9a-f]+-[0-9a-f]+$/){split($j,a,"-");print "0x"a[1];break}}' > "$work/blocks.txt"
echo "BLOCKS $(wc -l < "$work/blocks.txt")"
malloc_history "$one" $(tail -12 "$work/blocks.txt") 2>&1 | grep -E '\|' | awk -F' \\| ' '{s="";b=NF-26;if(b<1)b=1;for(j=b;j<=NF;j++)s=s" | "substr($j,1,95);print s}' | sort | uniq -c | sort -rn | head -4 | cut -c1-2800
wait $one
sleep 7
echo "SOAK FINISHED $(date +%s)"
