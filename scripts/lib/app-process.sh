# shellcheck shell=bash

app_binary_pattern() {
    local app="$1" binary="${2:-RecallApp}" folder physical escaped
    folder="$(cd "$(dirname "$app")" 2>/dev/null && pwd -P)" || folder="$(dirname "$app")"
    physical="$folder/$(basename "$app")/Contents/MacOS/$binary"
    physical="${physical#/private}"
    # shellcheck disable=SC2016
    escaped="$(printf '%s' "$physical" | sed 's/[][\.*^$()+?{}|]/\\&/g')"
    printf '^(/private)?%s( |$)' "$escaped"
}

app_pids() {
    pgrep -f -- "$(app_binary_pattern "$1" "${2:-RecallApp}")" || true
}

quit_app() {
    local app="$1" pid waited
    for pid in $(app_pids "$app"); do
        echo "==> Quitting Recall (pid $pid)"
        osascript -l JavaScript -e "ObjC.import('AppKit');
            \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid).terminate" \
            >/dev/null 2>&1 || true
        waited=0
        while kill -0 "$pid" 2>/dev/null && [[ $waited -lt 35 ]]; do
            sleep 1
            waited=$((waited + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            echo "    Recall did not quit in 35 seconds; sending SIGTERM."
            kill -TERM "$pid" 2>/dev/null || true
        fi
    done
}

open_app() {
    local app="$1"
    local args=(-n "$app")
    local name
    for name in RECALL_DATA_DIR RECALL_KEYCHAIN_SERVICE; do
        if [[ -n "${!name:-}" ]]; then
            args+=(--env "$name=${!name}")
        fi
    done
    open "${args[@]}"
}
