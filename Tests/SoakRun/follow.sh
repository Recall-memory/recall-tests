#!/bin/bash
work=$1 wait=$2
end=$(($(date +%s) + wait))
while [ "$(date +%s)" -lt "$end" ] && ! grep -q '^SOAK FINISHED\|^BUILD FAILED' "$work/main.log" 2>/dev/null; do
  tmux -L soak has-session -t soak 2>/dev/null || break
  sleep 5
done
sleep 1
for name in main run client; do
  seen=$(cat "$work/.$name" 2>/dev/null || echo 0)
  total=$(wc -l < "$work/$name.log" 2>/dev/null | tr -d ' ')
  total=${total:-0}
  [ "$total" -gt "$seen" ] && sed -n "$((seen + 1)),${total}p" "$work/$name.log" | cut -c1-700
  echo "$total" > "$work/.$name"
done
if grep -q '^SOAK FINISHED\|^BUILD FAILED' "$work/main.log"; then echo "FOLLOW DONE"; elif ! tmux -L soak has-session -t soak 2>/dev/null; then echo "SOAK DIED"; echo "FOLLOW DONE"; else echo "FOLLOW AGAIN $(date +%s)"; fi
