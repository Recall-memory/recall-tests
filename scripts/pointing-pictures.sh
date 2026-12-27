#!/bin/bash
set -u -o pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for GitHub's Macs: it opens windows, moves the pointer and records the screen."; exit 3; }
part=${1:-}
case $part in native | slow | chrome | every | every-chrome | every-long) ;; *) echo "native, slow, chrome, every, every-chrome or every-long"; exit 64 ;; esac
here=$(cd "$(dirname "$0")/.." && pwd)
cd "$here" || exit 1
work=$(mktemp -d) && work=$(cd "$work" && pwd -P) && [ -n "$work" ] || exit 1
export PERF_CLOUD_MAC=1 PERF_DIR="$work/data"
mkdir -p "$PERF_DIR"
server=
failed=0
clean() {
    [ -z "$server" ] || kill "$server" 2>/dev/null
    pkill -f "$work/" 2>/dev/null
    rm -rf "$work"
}
trap clean EXIT
echo "START $part MACOS $(sw_vers -productVersion) $(sw_vers -buildVersion) CORES $(sysctl -n hw.ncpu) COMMIT $(git rev-parse HEAD)"
swift build --disable-keychain -c release -Xswiftc -enable-testing --product PointingPage > "$work/build.log" 2>&1 || {
    grep -E 'error:|fatal' "$work/build.log" | sort -u | cut -c1-400 | head -40
    tail -5 "$work/build.log" | cut -c1-300
    echo "BUILD FAILED"
    exit 1
}
echo "BUILT AT $SECONDS s"
built=$(swift build --disable-keychain -c release -Xswiftc -enable-testing --product PointingPage --show-bin-path)
tool="$built/PointingPage"
"$tool" check || exit 1

bundle() {
    local name=$1 id=$2 app="$work/$1.app/Contents" item
    mkdir -p "$app/MacOS" "$app/Frameworks/Made Up.framework/Resources"
    : > "$app/Frameworks/Made Up.framework/Resources/chrome_100_percent.pak"
    cp "$tool" "$app/MacOS/$name"
    for item in "$built"/*.framework; do [ ! -e "$item" ] || cp -R "$item" "$app/MacOS/"; done
    /usr/bin/plutil -create xml1 "$app/Info.plist"
    /usr/bin/plutil -insert CFBundleIdentifier -string "$id" "$app/Info.plist"
    /usr/bin/plutil -insert CFBundleName -string "$name" "$app/Info.plist"
    /usr/bin/plutil -insert CFBundleExecutable -string "$name" "$app/Info.plist"
    /usr/bin/plutil -insert CFBundlePackageType -string APPL "$app/Info.plist"
}
bundle Browser test.example.browser
bundle Other test.example.other
bundle Vault test.example.vault
bundle Helper test.example.helper
bundle Twin test.example.browser

step() { echo "STEP $1 AT $SECONDS s"; }
stop() {
    local pid=$1 count
    kill "$pid" 2>/dev/null
    for count in 1 2 3 4 5; do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    kill -9 "$pid" 2>/dev/null && echo "STOPPED BY FORCE"
    wait "$pid" 2>/dev/null
}
finish() {
    local label=$1 pid=$2 code count
    for count in $(seq 1 230); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid"
        echo "HANGS $label"
    fi
    wait "$pid"
    code=$?
    grep '^POINT' "$work/$label.log" | cut -c1-900
    [ "$code" -eq 0 ] || {
        failed=1
        echo "RUN FAILED $label $code"
        grep -v '^POINT' "$work/$label.log" | tail -8 | cut -c1-300
    }
    return "$code"
}
enough() {
    [ $((3400 - SECONDS)) -ge 200 ] && return 0
    echo "NO TIME for $1"
    failed=1
    return 1
}
made() {
    local kind=$1 way=$2 delay=$3 label="$1-$2-$3-$4" second=${5:-Helper} stage point ghosts= others= code
    enough "$label" || return 1
    echo "RUN $label AT $SECONDS s"
    rm -f "$work/go"
    "$work/Browser.app/Contents/MacOS/Browser" stage "$kind" "$work/go" > "$work/stage.log" 2>&1 &
    stage=$!
    sleep 5
    if [ "$kind" = apps ]; then
        "$tool" ghosts "$work/go" 1 "$work/Other.app/Contents/MacOS/Other" ghost > "$work/ghosts.log" 2>&1 &
        ghosts=$!
    elif [ "$kind" = vault ]; then
        "$tool" ghosts "$work/go" 1 "$work/Vault.app/Contents/MacOS/Vault" vault \
            "$work/$second.app/Contents/MacOS/$second" > "$work/ghosts.log" 2>&1 &
        ghosts=$!
        if [ "$delay" = 14 ] && [ "$second" = Helper ]; then
            "$tool" ghosts "$work/go" 1 "$work/Other.app/Contents/MacOS/Other" ghost > "$work/others.log" 2>&1 &
            others=$!
        fi
    fi
    PERF_TWIN=$([ "$second" = Twin ] && echo 1) \
        "$tool" point "$label" "$kind" "$way" "$delay" "$work/go" test.example.browser > "$work/$label.log" 2>&1 &
    point=$!
    finish "$label" "$point"
    code=$?
    grep '^POINT' "$work/stage.log"
    if [ -n "$ghosts" ]; then
        stop "$ghosts"
        [ -z "$others" ] || { stop "$others"; grep '^POINT' "$work/others.log"; }
        grep '^POINT' "$work/ghosts.log"
    fi
    stop "$stage"
    sleep 3
    return "$code"
}
real() {
    local kind=$1 way=$2 delay=$3 label="chrome-$1-$2-$3" browser point pointer ghosts= code count
    enough "$label" || return 1
    echo "RUN $label AT $SECONDS s"
    rm -f "$work/go"
    : > "$work/server.log"
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --user-data-dir="$work/profile-$label" --no-first-run \
        --no-default-browser-check --use-mock-keychain --password-store=basic \
        --window-position=40,40 --window-size=1000,640 "http://127.0.0.1:8765/stripes.html?kind=$kind" \
        > "$work/chrome.log" 2>&1 < /dev/null &
    browser=$!
    for count in $(seq 1 40); do
        grep -q 'GET /stripes.html' "$work/server.log" && break
        kill -0 "$browser" 2>/dev/null || break
        sleep 1
    done
    if ! kill -0 "$browser" 2>/dev/null || ! grep -q 'GET /stripes.html' "$work/server.log"; then
        echo "CHROME DID NOT OPEN THE PAGE in $count s, lines in its log: $(wc -l < "$work/chrome.log" | tr -d ' ')"
        stop "$browser"
        pkill -9 -x "Google Chrome" 2>/dev/null
        failed=1
        return 1
    fi
    step "page open"
    sleep 8
    "$tool" pointer "$browser" "$work/go" > "$work/pointer.log" 2>&1 &
    pointer=$!
    if [ "$kind" = apps ]; then
        "$tool" ghosts "$work/go" 8 "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
            --headless --user-data-dir=FOLDER --no-first-run --no-default-browser-check \
            --use-mock-keychain --password-store=basic --remote-debugging-port=0 about:blank > "$work/ghosts.log" 2>&1 &
        ghosts=$!
    fi
    "$tool" point "$label" "$kind" "$way" "$delay" "$work/go" com.google.Chrome > "$work/$label.log" 2>&1 &
    point=$!
    step "recording started"
    finish "$label" "$point"
    code=$?
    step "recording ended"
    stop "$pointer"
    grep '^POINT' "$work/pointer.log"
    if [ -n "$ghosts" ]; then
        stop "$ghosts"
        grep '^POINT' "$work/ghosts.log"
    fi
    echo "POINT $label the page saw the pointer on $(grep -oE 'GET /seen/[0-9]+' "$work/server.log" | sort -u | wc -l | tr -d ' ') of 37 marked days, $(grep -c 'GET /seen/' "$work/server.log") times"
    stop "$browser"
    pkill -9 -x "Google Chrome" 2>/dev/null
    sleep 3
    step "Chrome closed"
    return "$code"
}

case $part in
    native | slow)
        delay=0
        [ "$part" = native ] || delay=4.1
        made plain steady "$delay" 1 || { echo "THE FIRST RUN FAILED, the rest is skipped"; exit 1; }
        [ -z "${GITHUB_OUTPUT:-}" ] || echo "go=yes" >> "$GITHUB_OUTPUT"
        for kind in apps tooltip link title; do made "$kind" steady "$delay" 1; done
        for kind in plain tooltip apps; do made "$kind" plain "$delay" 1; done
        for kind in apps title link tooltip plain; do made "$kind" steady "$delay" 2; done
        ;;
    every)
        made plain every 0 1 || { echo "THE FIRST RUN FAILED, the rest is skipped"; exit 1; }
        [ -z "${GITHUB_OUTPUT:-}" ] || echo "go=yes" >> "$GITHUB_OUTPUT"
        for kind in vault apps tooltip link title; do made "$kind" every 4.1 1; done
        for kind in vault apps; do made "$kind" every 0 1; done
        for kind in vault apps; do made "$kind" every 14 1; done
        made apps steady 4.1 1
        if grep -q ' VERDICT .* lost [0-2]\.[0-9] of' "$work/apps-steady-4.1-1.log"; then
            echo "THE CONTROL LOST NOTHING, so this test proves nothing"
            failed=1
        fi
        for kind in vault apps plain; do made "$kind" every 4.1 2; done
        for delay in 4.1 14; do made vault every "$delay" twin Twin; done
        if enough bare; then
            "$work/Browser.app/Contents/MacOS/Browser" bare > "$work/bare.log" 2>&1 &
            finish bare $!
        fi
        ;;
    every-long)
        "$work/Browser.app/Contents/MacOS/Browser" longstage "$work/quiet" > "$work/stage.log" 2>&1 &
        stage=$!
        sleep 4
        (
            while [ ! -e "$work/done" ]; do
                "$work/Vault.app/Contents/MacOS/Vault" vault "$work/Helper.app/Contents/MacOS/Helper" > /dev/null 2>&1 &
                sleep 11
                [ -e "$work/quiet" ] || "$work/Other.app/Contents/MacOS/Other" ghost > /dev/null 2>&1 &
                sleep 11
            done
        ) &
        ghosts=$!
        "$tool" long "${LONG_MINUTES:-125}" "$work/quiet" 2> "$work/long.err" || {
            failed=1
            tail -8 "$work/long.err" | cut -c1-300
        }
        touch "$work/done"
        kill "$ghosts" "$stage" 2>/dev/null
        wait "$ghosts" "$stage" 2>/dev/null
        ;;
    chrome | every-chrome)
        [ -d "/Applications/Google Chrome.app" ] || { echo "NO CHROME ON THIS MAC"; exit 1; }
        echo "CHROME $(/usr/bin/defaults read "/Applications/Google Chrome.app/Contents/Info" CFBundleShortVersionString)"
        mkdir "$work/pages"
        cp Tests/PointingPage/stripes.html "$work/pages/"
        /usr/bin/python3 -I -m http.server 8765 --bind 127.0.0.1 --directory "$work/pages" >> "$work/server.log" 2>&1 < /dev/null &
        server=$!
        sleep 2
        if [ "$part" = every-chrome ]; then
            real plain every 4.1 || { echo "THE FIRST RUN FAILED, the rest is skipped"; exit 1; }
            for kind in apps tooltip link title; do real "$kind" every 4.1; done
            for kind in apps title; do real "$kind" every 14; done
            for kind in apps tooltip; do real "$kind" every 0; done
        else
        for delay in 0 4.1; do
            for kind in plain apps tooltip link title; do real "$kind" steady "$delay"; done
        done
        for kind in plain tooltip; do real "$kind" plain 4.1; done
        fi
        ;;
esac
echo "SUMMARY"
grep -h ' RESULT ' "$work"/*.log | cut -c1-700
grep -h ' VERDICT ' "$work"/*.log | cut -c1-500
echo "FINISHED $part failed=$failed AT $SECONDS s"
exit "$failed"
