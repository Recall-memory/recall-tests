#!/bin/bash
set -u
minutes=$1 scale=$2 profile=$3 work=$4
trace=0
[ "$profile" = trace ] && { trace=1; profile=real; }
port=$((41000 + RANDOM % 2000))
mkdir -p "$work/voice" "$work/tmp" "$work/models" "$work/heap"
export TMPDIR="$work/tmp/" RECALL_MODELS_DIR="$work/models"
echo "SOAK START $(date +%s) HEAD $(git rev-parse HEAD) profile $profile minutes $minutes scale $scale"
echo "MAC $(sw_vers -productVersion) cpus $(sysctl -n hw.ncpu) gb $(($(sysctl -n hw.memsize) / 1073741824)) free_gb $(df -g "$work" | awk 'NR==2{print $4}')"
s=$(date +%s)
flags="--disable-keychain -c release -Xswiftc -enable-testing"
for product in SoakRun recall; do
  swift build $flags --product $product > "$work/build-$product.log" 2>&1 || {
    echo "BUILD FAILED $product"
    grep -E 'error:' "$work/build-$product.log" | cut -c1-300 | head -20
    tail -5 "$work/build-$product.log" | cut -c1-300
    echo "SOAK END"
    exit 1
  }
done
bin=$(swift build $flags --show-bin-path)
echo "BUILT in $(($(date +%s) - s)) s"
n=0
while IFS= read -r line; do
  n=$((n + 1))
  voice=$([ $((n % 2)) = 0 ] && echo Samantha || echo Daniel)
  say -v "$voice" -o "$work/voice/$(printf %02d $n).wav" --data-format=LEI16@16000 "$line" 2>/dev/null ||
    say -o "$work/voice/$(printf %02d $n).wav" --data-format=LEI16@16000 "$line"
done <<'LINES'
Let us start with the budget review for the next quarter and then look at the travel plan.
The design chart is almost ready, but the second page still needs new numbers from the report.
Can you send the invoice again? The first one had the wrong date on it.
I think the launch should move to the following week, because the test results came in late.
We talked about the status page, the ticket list, and who will write the meeting notes.
Please check the draft before lunch, and tell me if the opening paragraph makes sense.
The search results were slow this morning, so I restarted the server and tried it once more.
Next, we should agree on three goals and drop everything that does not help with them.
My notes say the customer wanted a shorter form with only the name and the city.
Remember to book the small room on Thursday, since the large one is being painted.
The weekly update is short. Two things shipped, one slipped, and nothing is on fire.
After the break, we will go through the open questions one at a time and write down the answers.
LINES
echo "VOICE files $(ls "$work/voice" | wc -l | tr -d ' ') kb $(du -sk "$work/voice" | cut -f1)"
start=$(date +%s)
[ "$trace" = 1 ] && export MallocStackLogging=lite
"$bin/SoakRun" run "$work" $port $start $minutes $scale $profile > "$work/run.log" 2>&1 &
soak=$!
sleep 20
"$bin/SoakRun" client "$work" $port $start $(awk "BEGIN{print $minutes - 0.6}") $scale $profile > "$work/client.log" 2>&1 &
client=$!
[ "$profile" = noclient ] && kill $client
unset MallocStackLogging
who() {
  heap -addresses='NSDictionary.*|__NSDictionary.*|_NSDictionary.*' $soak > "$work/dicts.txt" 2>&1
  grep -oE '^ *0x[0-9a-f]+' "$work/dicts.txt" | tr -d ' ' | awk 'NR%9==0' | tail -240 > "$work/picked.txt"
  echo "WHO dictionaries $(grep -cE '^ *0x' "$work/dicts.txt") picked $(wc -l < "$work/picked.txt")"
  malloc_history $soak $(cat "$work/picked.txt") 2>/dev/null | grep -E '\|' |
    awk -F' \\| ' '{s="";b=NF-22;if(b<2)b=2;for(j=b;j<=NF;j++)s=s" | "substr($j,1,80);print s}' | sort | uniq -c | sort -rn | head -6 | cut -c1-1900
  leaks $soak 2>/dev/null | grep -E 'leaks for|^ +[0-9]+ \(' | head -12 | cut -c1-200
}
growth() {
  first=$(ls "$work"/heap/*.txt 2>/dev/null | grep -v vm.txt | sort -V | sed -n 2p)
  last=$(ls "$work"/heap/*.txt 2>/dev/null | grep -v vm.txt | sort -V | tail -1)
  [ -n "$first" ] && [ "$first" != "$last" ] || return 0
  echo "HEAP growth in bytes and count, $(basename "$first") to $(basename "$last")"
  awk 'NR==FNR{if($1~/^[0-9]+$/&&$2~/^[0-9]+$/){k="";for(j=4;j<=NF;j++)k=k" "$j;a[k]=$2;c[k]=$1}next}
    $1~/^[0-9]+$/&&$2~/^[0-9]+$/{k="";for(j=4;j<=NF;j++)k=k" "$j;d=$2-a[k];if(d>20000)print d,$1-c[k],k}' "$first" "$last" |
    sort -rn | head -"$1" | cut -c1-140
}
regions() {
  f=$(ls "$work"/heap/*.vm.txt 2>/dev/null | sort -V | sed -n 2p)
  l=$(ls "$work"/heap/*.vm.txt 2>/dev/null | sort -V | tail -1)
  [ -n "$f" ] && [ "$f" != "$l" ] || return 0
  echo "REGIONS dirty plus swapped, MB, $(basename "$f") to $(basename "$l")"
  awk 'function mb(x){u=substr(x,length(x));v=x+0;return u=="G"?v*1024:u=="M"?v:v/1024}
    /^ReadOnly|^=|^Physical/{next}
    {n="";k=0;for(j=1;j<=NF;j++){if($j~/^[0-9.]+[KMG]$/){k=j;break}n=n" "$j}
     if(!k||n=="")next;d=mb($(k+2))+mb($(k+3));if(NR==FNR){if(!(n in a))a[n]=d}else if(!(n in b)){b[n]=d;e=d-a[n];if(e>0.5||e<-0.5)printf "%+.1f now %.1f%s\n",e,d,n}}' "$f" "$l" |
    sort -rn | head -14
  grep -A3 'MALLOC ZONE' "$l" | tail -3 | cut -c1-150
}
i=0
while kill -0 $soak 2>/dev/null; do
  sleep 5
  i=$((i + 5))
  [ "$trace" = 1 ] && [ $i = 660 ] && who
  if [ $((i % 1800)) = 600 ]; then
    heap -s $soak > "$work/heap/$i.txt" 2>&1
    vmmap -summary $soak > "$work/heap/$i.vm.txt" 2>&1
    growth 12
    regions
  fi
done
wait $soak
code=$?
sleep 1
kill $client 2>/dev/null
echo "RUN EXIT $code"
growth 25
regions
last=$(ls "$work"/heap/*.txt 2>/dev/null | grep -v vm.txt | sort -V | tail -1)
[ -n "$last" ] && grep -E '^(MALLOC|IOSurface|VM_ALLOCATE|Stack |mapped file|TOTAL|IOAccel|Neural|CoreMedia|CG )' "${last%.txt}.vm.txt" | cut -c1-140
grep -h 'C END' "$work/client.log"
echo "SOAK FINISHED $(date +%s)"
