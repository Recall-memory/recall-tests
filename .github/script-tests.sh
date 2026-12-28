#!/bin/bash
set -u -o pipefail
if [[ "${GITHUB_ACTIONS:-}" != true || "${RUNNER_ENVIRONMENT:-}" != github-hosted ]]; then
  echo "Only for GitHub's own Macs. Nothing was started."
  exit 2
fi
cd "$(dirname "$0")/.." || exit 2
before=0524625653724d58e5ec8e7e0b66db31d43237dd
if [[ "$(git rev-parse HEAD~1)" != "$before" ]] || ! shasum -a 256 -c - > /dev/null 2>&1 << 'SUMS'; then
a3613ea0b76826cac38e1573e8236a8603b27b37f3160f39a7eec5bbda55fbe1  scripts/uninstall.sh
e7157a96e0f23e042158d126574705a7385767c8a6073b0a01c818c4915881c4  Tests/RecallAppTests/InstallScriptTests.swift
16b34e9d58a52d1a7b9e97a0ea59c3cd8f07e5cf5e68f2315593d1b5fbaa1083  Tests/RecallAppTests/ScriptSandbox.swift
SUMS
  echo "Not the files this run is for. Nothing was started."
  exit 2
fi
logs="$RUNNER_TEMP/script-tests"
sealed="$RUNNER_TEMP/sealed"
mkdir -p "$logs" "$sealed"
tests=Tests/RecallAppTests/InstallScriptTests.swift
sandbox=Tests/RecallAppTests/ScriptSandbox.swift
guard=theMadeUpMacStopsCommandsThatReachOutsideIt
usual=anOrdinaryUninstallStillDeletesTheHistoryAndItsKeys
proof=withoutTheMadeUpKeychainNothingIsProven

seal() {
  /usr/bin/openssl rand -hex 32 > "$RUNNER_TEMP/pass"
  tar -czf - -C "$logs" . |
    /usr/bin/openssl enc -aes-256-cbc -salt -pbkdf2 -pass "file:$RUNNER_TEMP/pass" -out "$sealed/logs.enc"
  /usr/bin/openssl rsautl -encrypt -pubin -inkey .github/script-tests.pem \
    -in "$RUNNER_TEMP/pass" -out "$sealed/pass.enc"
  rm -f "$RUNNER_TEMP/pass"
}
trap seal EXIT

give_up() {
  echo "STOPPED: $1"
  exit 1
}

build() {
  if ! scripts/ci.sh build > "$logs/build-$1.log" 2>&1; then
    grep -E 'error:' "$logs/build-$1.log" | sort -u | cut -c1-200 | head -20
    give_up "build $1"
  fi
  echo "Built: $1"
}

run_tests() {
  swift test --skip-build --no-parallel --filter "^RecallAppTests\\.($2)\\(" \
    > "$logs/$1.log" 2>&1
}

ran() {
  sed -nE 's/.*Test run with ([0-9]+) tests? .*(passed|failed).*/\1/p' "$logs/$1.log" | tail -1
}

names() {
  grep -oE "Test [A-Za-z]+\\([A-Za-z:_]*\\) (with [0-9]+ test cases? )?$2" "$logs/$1.log" |
    awk '{ print $2 }' | sort -u
}

must_fail() {
  if run_tests "$1" "$2"; then give_up "$1 passed, but had to fail"; fi
  [[ "$(ran "$1")" == 1 ]] || give_up "$1 didn't run exactly one test"
  [[ "$(names "$1" failed)" == "$2("* ]] || give_up "$1 didn't fail in its test"
  echo "Failed as it had to: $1"
}

build "as it is"
all="$(sed -nE 's/^(@Test )?func ([A-Za-z]+)\(.*/\2/p' "$tests" | sort -u)"
count="$(grep -c '^@Test' "$tests")"
[[ "$(wc -l <<< "$all" | tr -d ' ')" == "$count" ]] || give_up "the list of tests isn't whole"

/usr/bin/python3 -I - "$sandbox" <<'P' || give_up "the first change"
import re, sys
path = sys.argv[1]
text = open(path).read()
for name in ("rm", "rmdir", "security"):
    text, found = re.subn(r"\n {12}" + name + r"\(\) \{\n.*?\n {12}\}(?=\n)", "", text, flags=re.S)
    assert found == 1, name
open(path, "w").write(text)
P
build "without the guard"
must_fail "without the guard" "$guard"
git checkout -q -- Tests

/usr/bin/python3 -I - "$tests" "$usual" <<'P' || give_up "the second change"
import sys
path, name = sys.argv[1:]
text = open(path).read()
start = text.index("func " + name + "(")
line = "    let withUsualKeys = "
at = text.index(line, start)
assert at - start < 700
text = text[:at] + "    try sandbox.takeAwayTheMadeUpKeychain()\n" + text[at:]
open(path, "w").write(text)
P
build "without the made-up command"
must_fail "without the made-up command" "$usual"
grep -q "The script was not started" "$logs/without the made-up command.log" ||
  give_up "it failed for another reason"
git checkout -q -- Tests

git diff --quiet HEAD || give_up "the files aren't as committed"
build "as committed"
result=0
run_tests "all" "$(paste -sd '|' - <<< "$all")" || result=1
echo "All script tests: $(ran all) of $count ran, exit $result"
[[ "$(ran all)" == "$count" ]] || result=1
names all failed | sed 's/^/  failed: /'
names all skipped | sed 's/^/  skipped: /'
for name in "$guard" "$usual" "$proof"; do
  if names all passed | grep -q "^$name("; then
    echo "  passed: $name"
  else
    echo "  NOT SHOWN: $name"
    result=1
  fi
done

git checkout -q "$before" -- scripts/uninstall.sh || give_up "the earlier script"
if run_tests "earlier script" "$(paste -sd '|' - <<< "$all")"; then
  give_up "the tests don't notice the change"
fi
[[ "$(ran "earlier script")" == "$count" ]] || give_up "the earlier script: not every test ran"
echo "Earlier script: $(names "earlier script" failed | wc -l | tr -d ' ') of $count failed, as they had to"
exit "$result"
