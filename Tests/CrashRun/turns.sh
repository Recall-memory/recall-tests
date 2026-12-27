#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || { echo "Only for GitHub's own Macs"; exit 2; }
zips=$1 keep=$2 steps=$3; here=$(cd "$(dirname "$0")" && pwd); work=/private/tmp/recallcrash
mkdir -p "$keep"; export RECALL_CLOUD_JOB=1
turn=${TURNS_DONE:-0}; bad=0
for version in $4; do
  turn=$((turn + 1))
  case $version in
    v105) commit=c57be40cbdab409ad8bdf4eb1b393b997139aabf;;
    a) commit=0848a7b03ae8d1fb1c1cd8f6c08737da2e87ee7d;;
    nothemes) commit=e683a8917fb1ed71306c5b6f5d08ad39dad7e1a3;;
    v104) commit=b761719dd5e1de045a3cfd50abfc4f0b36f8e087;;
    *) exit 7;;
  esac
  for program in Terminal TextEdit Safari Meeting; do pkill -x "$program"; done
  pkill -f "$work/"; sleep 5
  [ ! -e "$work" ] || mv "$work" "$work-before-$turn"
  mkdir -p "$work" && ditto -x -k "$zips/$version/Recall-test-only.zip" "$work" || exit 5
  [ "$(cat "$work/commit.txt")" = "$commit" ] || { echo "STOPPED: $version is another commit"; exit 6; }
  echo "TURN $turn $version $commit"
  CRASH_SEED=$CRASH_SEED CRASH_STEPS=$steps "$here/crash.sh" run "$commit" "$work" windows 30 > "$keep/turn-$turn-$version.log" 2>&1 || bad=1
  grep -E "^(FIRST WINDOW|USE STEPS|QUITS [0-9]|PROBLEMS)" "$keep/turn-$turn-$version.log" | cut -c1-200
done
exit $bad
