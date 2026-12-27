#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || { echo "Only for GitHub's own Macs"; exit 2; }
commit=${1:?}
p=/private/tmp/recallclean
[ ! -e "$p" ] || exit 18
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$p"
echo "START $(date +%s) MACOS $(sw_vers -productVersion) CPUS $(sysctl -n hw.ncpu)"
git clone -q --no-checkout "$(git -C "$here" rev-parse --show-toplevel)" "$p/src" && cd "$p/src" || exit 20
git cat-file -e "$commit^{commit}" 2>/dev/null || git fetch -q https://github.com/Recall-memory/recall-tests.git "$commit" || exit 21
git -c advice.detachedHead=false checkout -q --detach "$commit" || exit 21
echo "APP $(git rev-parse HEAD) TOOLS $(git -C "$here" rev-parse HEAD)"
cp "$here"/app/*.swift Sources/RecallApp/
mkdir -p Tests/KnownHistory && cp "$here/Pages.swift" "$here/Stage.swift" Tests/KnownHistory/
/usr/bin/python3 -I - <<'P' || { echo "FAIL the test does not fit this version"; exit 22; }
path = "Sources/RecallApp/AppDelegate.swift"
text = open(path).read()
for line, new in (("                findEarlierRecordings()\n", "                try await KnownTrial.begin(self, context)\n"), ("                runRetentionIfDue()\n", "                KnownTrial.run(self, context)\n")):
    assert text.count(line) == 1, line
    text = text.replace(line, line + new)
open(path, "w").write(text)
P
began=$(date +%s)
swift build -c release -Xswiftc -enable-testing --disable-keychain --product RecallApp > "$p/build.log" 2>&1
code=$?
echo "BUILD EXIT $code SECONDS $(($(date +%s) - began))"
[ "$code" = 0 ] || { grep -E 'error:|fatal' "$p/build.log" | cut -c1-300 | sort -u | head -20; exit 23; }
cp "$here/run.sh" "$p/night.sh"
: > "$p/night.log"
for round in 1 2 3; do
    from=$(($(wc -l < "$p/night.log") + 1))
    echo "ROUND $round"
    /bin/bash "$p/night.sh" today > "$p/run.out" 2>&1
    sed -n "$from,\$p" "$p/night.log"
done
reports=$(ls -1 "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports 2>/dev/null | grep -i recall | sort -u)
echo "REPORTS $(echo "$reports" | tr '\n' ' ')"
echo "STORAGE FINISHED 0 AT $(date +%s)"
