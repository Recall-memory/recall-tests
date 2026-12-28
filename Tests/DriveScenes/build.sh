#!/bin/bash
set -euo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] && [ "$(sysctl -n kern.hv_vmm_present)" = 1 ] || { echo "Only for cloud Macs."; exit 3; }
here=$(cd "$(dirname "$0")" && pwd)
read -r commit _ < "$here/app.txt"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "app.txt needs a full commit"; exit 3; }
/usr/bin/python3 -B "$here/test_pieces.py"
work=$RUNNER_TEMP/build
mkdir -p "$work/pack/app/build" "$work/pack/models"
git clone -q --no-checkout "$(git -C "$here" rev-parse --show-toplevel)" "$work/src"
cd "$work/src"
git cat-file -e "$commit^{commit}" 2> /dev/null || git fetch -q "https://github.com/$GITHUB_REPOSITORY.git" "$commit"
git -c advice.detachedHead=false checkout -q --detach "$commit"
[ "$(git rev-parse HEAD)" = "$commit" ]
echo "APP $commit"
cp "$here/Saved.swift" Sources/RecallCLI/SavedTimesCommand.swift
/usr/bin/python3 -I - <<'P'
def once(path, old, new):
    text = open(path).read()
    assert text.count(old) == 1, path
    open(path, "w").write(text.replace(old, new))
line = "    public func readKey(named name: KeyName) throws -> Data? {\n"
once("Sources/RecallKeychain/KeychainKeyStore.swift", line, line + '        if service.hasPrefix("crashtest.") {\n            return Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &+ name.rawValue.count) })\n        }\n')
once("Sources/RecallCLI/DebugCommand.swift", "[SimulateCommand.self, RowsCommand.self]", "[SimulateCommand.self, RowsCommand.self, SavedTimesCommand.self]")
P
git diff --stat
for try in 1 2 3 4; do
    swift package resolve > "$work/resolve.log" 2>&1 && break
    echo "DOWNLOAD FAILED, try $try"
    [ "$try" != 4 ] || { tail -5 "$work/resolve.log"; exit 4; }
    sleep 45
done
RECALL_SIGN_IDENTITY=- scripts/build-app.sh > "$work/build.log" 2>&1 || { grep error: "$work/build.log" | head; tail -5 "$work/build.log"; exit 5; }
app=build/Recall.app
/usr/bin/plutil -replace CFBundleIdentifier -string test.example.recall-crash "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign - --identifier test.example.recall-crash --preserve-metadata=entitlements,flags,runtime "$app"
/usr/bin/codesign --verify --deep --strict "$app"
ditto "$app" "$work/pack/app/build/Recall.app"
echo "$commit" > "$work/pack/commit.txt"
ditto -c -k "$work/pack" "$RUNNER_TEMP/Recall-test-only.zip"
echo "BUILT $(shasum -a 256 "$app/Contents/MacOS/RecallApp" | cut -c1-16)"
