#!/bin/bash
set -u
W="$RUNNER_TEMP/codex-own-installer"
H="$W/home"
mkdir -p "$W/tmp" "$H" "$W/look"
ran=0
failed=0
check() {
  ran=$((ran + 1))
  if [ "$2" = "$3" ]; then echo "ok    $1: $2"; else failed=$((failed + 1)); echo "WRONG $1: got '$2', expected '$3'"; fi
}
clean() { /usr/bin/env -i HOME="$H" CFFIXED_USER_HOME="$H" USER="$USER" LOGNAME="$USER" SHELL=/bin/zsh TERM=dumb TMPDIR="$W/tmp" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$@"; }
finish() { echo "CHECKS: $ran ran, $failed failed"; [ "$failed" = 0 ]; exit; }

echo "== The app's own look-up, from this commit's unchanged files"
for name in AIAppSetup CodexProfile DesktopProfile ProfileFile; do cp "Sources/RecallKit/$name.swift" "$W/look/"; done
cat > "$W/look/main.swift" <<'S'
import Foundation

enum DataDirectory {
    static let environmentKey = "RECALL_DATA_DIR"
    static func resolve(environment: [String: String]) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("history")
    }
}

let home = FileManager.default.homeDirectoryForCurrentUser
let setup = AIAppSetup(
    recall: URL(fileURLWithPath: CommandLine.arguments[1]),
    dataDirectory: home.appendingPathComponent("history")
)
print(await setup.detect(.codex))
S
xcrun swiftc -package-name recall -o "$W/look-up" "$W"/look/*.swift || { check "look-up built" no yes; finish; }
check "look-up before the installation" "$(clean "$W/look-up" /made/up/recall)" notInstalled

echo "== Codex, with OpenAI's own script"
curl -fsSL --max-time 120 https://chatgpt.com/codex/install.sh -o "$W/install.sh" || { check "script loaded" no yes; finish; }
shasum -a 256 "$W/install.sh"
clean CI=1 sh "$W/install.sh" < /dev/null
check "installation ended with" "$?" 0
ls -l "$H/.local/bin"
found="$(clean /usr/bin/readlink -f "$H/.local/bin/codex")"
echo "the program is really at ${found#"$H"/}"
case "$found" in "$H/.codex/packages/standalone/"*) inside=yes ;; *) inside=no ;; esac
check "the program lies in .codex/packages/standalone" "$inside" yes
check "a new Terminal window finds codex" "$(clean /bin/zsh -lic 'command -v codex' 2>/dev/null | tail -1)" "$H/.local/bin/codex"
clean "$H/.local/bin/codex" --version
check "Settings' look-up after the installation" "$(clean "$W/look-up" /made/up/recall)" notInstalled

echo "== Recall 1.0.5, the public download"
curl -fsSL --max-time 300 "https://github.com/Harsha0912/recall/releases/download/v1.0.5/Recall-1.0.5.zip" -o "$W/Recall.zip" || { check "Recall loaded" no yes; finish; }
check "checksum of the download" "$(shasum -a 256 "$W/Recall.zip" | cut -d' ' -f1)" cc9df18bfff75c31ac00ea5bb95e393105ee738d88ad7bb16e4ec5ab124bc04b
mkdir -p "$W/Applications" && ditto -x -k "$W/Recall.zip" "$W/Applications"
R="$W/Applications/Recall.app/Contents/MacOS/recall"
check "its version" "$(clean "$R" version)" 1.0.5
check "Codex's list before" "$(clean "$H/.local/bin/codex" mcp list --json | python3 -c 'import json,sys; print(sum(x["name"] == "recall" for x in json.load(sys.stdin)))')" 0
clean RECALL_COMMAND="$R" /bin/zsh -lic '"$RECALL_COMMAND" connect --client codex' < /dev/null
check "the command ended with" "$?" 0
clean "$H/.local/bin/codex" mcp list --json > "$W/list.json"
python3 -m json.tool "$W/list.json" | sed "s#$W#<folder>#g"
check "Codex's own list shows Recall, switched on" "$(python3 -c 'import json,sys; print([(x["enabled"], x["transport"]["command"] == sys.argv[2], x["transport"]["args"][:2]) for x in json.load(open(sys.argv[1])) if x["name"] == "recall"])' "$W/list.json" "$R")" "[(True, True, ['mcp', '--data-dir'])]"
check "Settings' look-up afterwards" "$(clean "$W/look-up" "$R")" notInstalled
clean "$H/.local/bin/codex" login status < /dev/null

echo "== To be sure the look-up can find something"
rm "$H/.local/bin/codex" && cp "$found" "$H/.local/bin/codex"
check "the same program as a real file in .local/bin" "$(clean "$W/look-up" "$R")" detected
echo "No Codex session was started: that needs a sign-in."
finish
