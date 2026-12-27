#!/bin/bash
set -uo pipefail
[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo "This only runs on GitHub's Macs."; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"
rounds="${1:-20}"
old=c57be40cbdab409ad8bdf4eb1b393b997139aabf
a=0848a7b03ae8d1fb1c1cd8f6c08737da2e87ee7d
bare=e683a8917fb1ed71306c5b6f5d08ad39dad7e1a3
work="$RUNNER_TEMP/window-cost"
rm -rf "$work"
mkdir -p "$work/programs"
sw_vers
echo "$(sysctl -n hw.ncpu) processors, $(($(sysctl -n hw.memsize) / 1073741824)) GB"
echo "Reduce Transparency: $(defaults read com.apple.universalaccess reduceTransparency 2> /dev/null || echo unset)"
git worktree add --detach -q "$work/code" "$old" || exit 1
build() {
  local label="$1" commit="$2" folder
  git -C "$work/code" checkout -q --force --detach "$commit" || exit 1
  rm -f "$work/code/Sources/RecallApp/WindowCost.swift"
  cp "$here/main.swift" "$here/WindowCost.swift" "$work/code/Sources/RecallApp/" || exit 1
  [[ "$label" != no-reader ]] || python3 -I "$here/no-reader.py" "$work/code" || exit 1
  (cd "$work/code" && swift build -c release --product RecallApp) > "$work/build-$label.log" 2>&1 || { tail -40 "$work/build-$label.log"; echo "$label didn't build."; exit 1; }
  folder="$(cd "$work/code" && swift build -c release --product RecallApp --show-bin-path)" || exit 1
  mkdir -p "$work/programs/$label"
  cp "$folder/RecallApp" "$work/programs/$label/WindowCost" || exit 1
  find "$folder" -maxdepth 1 \( -name '*.framework' -o -name '*.bundle' -o -name '*.dylib' \) -exec cp -R {} "$work/programs/$label/" \;
  echo "$label is $(git -C "$work/code" rev-parse --short=9 HEAD), built after $SECONDS s"
}
build old "$old"
build no-themes "$bare"
build no-reader "$a"
build A "$a"
cp -R "$work/programs/A" "$work/programs/A-again"
labels=(old A A-again no-themes no-reader)
one() {
  local out
  out="$(perl -e 'alarm 60; exec @ARGV' "$work/programs/$2/WindowCost" "$3" "$3" 2> "$work/last.err")" || { echo "Round $1, $2, $3 ended early"; tail -3 "$work/last.err"; }
  sed "s/^/$1 $2 $3-first /" <<< "$out" >> "$work/$4"
}
for label in "${labels[@]}"; do one 0 "$label" settings warm.txt; one 0 "$label" search warm.txt; done
cat "$work/warm.txt"
for round in $(seq 1 "$rounds"); do
  for step in 0 1 2 3 4; do
    place=$(((round * 2 + step * (1 + round % 4)) % 5))
    one "$round" "${labels[$place]}" settings costs.txt
    one "$round" "${labels[$place]}" search costs.txt
  done
done
echo "Measured after $SECONDS s"
cat "$work/costs.txt"
python3 -I "$here/judge.py" "$work/costs.txt" "$rounds"
