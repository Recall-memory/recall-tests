#!/usr/bin/env bash

set -euo pipefail

BUNDLE_ID="io.github.harsha0912.recall"
REPO="$(cd "$(dirname "$0")/.." && pwd)"

app=""
prefix="$HOME/Applications"
bin_dir="$HOME/.local/bin"
force=false
update=false
attended=false
recovery=false
allow_signature_downgrade=false

usage() {
    cat <<'USAGE'
Installs Recall.app and puts the `recall` command on your PATH. No sudo.

Usage: scripts/install.sh [--app PATH] [--prefix DIR] [--bin-dir DIR] [--update | --force]
                          [--allow-signature-downgrade] [--attended-upgrade | --attended-recovery CURRENT STANDBY]

  --update       Update from a new source ZIP or checkout. Builds and checks
                 the new app first, then asks this copy of Recall to save and
                 quit, replaces it and opens it again only if it was running.
                 Assistant connections stay open for matching schema stamps.
                 If either is missing or they differ, close those connections
                 first. Never force-quits anything.

  --attended-upgrade
                 Replace a stopped signed install with a higher schema.
                 Requires --app. Keep the previous bundle and do not launch.
  --attended-recovery CURRENT STANDBY
                 Exchange stopped signed builds with the same schema. Supply
                 the installed and replacement full revisions in that order.
                 Requires --app. Keep the previous bundle and do not launch.
  --app PATH     Install this Recall.app instead of building one.
  --prefix DIR   Folder to copy Recall.app into. Default: ~/Applications.
                 /Applications works too if you can write to it.
  --bin-dir DIR  Folder for the `recall` link. Default: ~/.local/bin.
  --force        If the installed copy is running, ask it to quit, replace it
                 and open it again. Also replaces a `recall` file that is not
                 our link. Never force-quits: if Recall does not quit, nothing
                 is replaced.
  --allow-signature-downgrade
                 Replace a certificate-signed app with an ad hoc or unsigned
                 build. macOS may ask for permissions and Keychain access again.

USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --app) app="${2:?--app needs a path}"; shift 2 ;;
        --prefix) prefix="${2:?--prefix needs a folder}"; shift 2 ;;
        --bin-dir) bin_dir="${2:?--bin-dir needs a folder}"; shift 2 ;;
        --attended-upgrade|--attended-recovery)
            if [[ "$attended" == true ]]; then
                echo "error: specify only one attended mode" >&2
                exit 2
            fi
            attended=true
            if [[ "$1" == --attended-recovery ]]; then
                recovery=true
                current_pin="${2:?expected installed revision}"
                standby_pin="${3:?expected standby revision}"
                shift 2
            fi
            shift ;;
        --force) force=true; shift ;;
        --update) update=true; shift ;;
        --allow-signature-downgrade) allow_signature_downgrade=true; shift ;;
        -h | --help) usage; exit 0 ;;
        *) echo "error: unknown option $1" >&2; usage >&2; exit 2 ;;
    esac
done

# shellcheck source=scripts/lib/app-process.sh
source "$REPO/scripts/lib/app-process.sh"

if [[ "$attended" == true && ( -z "$app" || "$force" == true || "$allow_signature_downgrade" == true ) ]]; then
    echo "error: attended replacement requires --app and forbids force or signature downgrade" >&2
    exit 1
fi
if [[ "$update" == true && ( "$attended" == true || "$force" == true ) ]]; then
    echo "error: --update cannot be combined with --force or an attended mode" >&2
    exit 2
fi

dest="$prefix/Recall.app"
link="$bin_dir/recall"

physical_folder() {
    (cd "$1" 2>/dev/null && pwd -P)
}

is_our_link() {
    local target here there
    [[ -L "$link" ]] || return 1
    target="$(readlink "$link")" || return 1
    [[ "$target" == /* ]] || target="$(dirname "$link")/$target"
    [[ "$(basename "$target")" == recall ]] || return 1
    here="$(physical_folder "$(dirname "$target")")" || return 1
    there="$(physical_folder "$dest/Contents/MacOS")" || return 1
    [[ -n "$here" && "$here" == "$there" ]]
}

if [[ "$update" == true ]]; then
    if [[ ! -x "$dest/Contents/MacOS/RecallApp" || ! -x "$dest/Contents/MacOS/recall" ]]; then
        echo "error: there is no Recall.app to update at $dest. For a first install, run scripts/install.sh. If Recall is installed in another folder, pass that folder with --prefix." >&2
        exit 1
    fi
    if [[ ( -e "$link" || -L "$link" ) ]] && ! is_our_link; then
        echo "error: $link is not the command link for $dest. Pass the --prefix and --bin-dir you installed with, or move $link away and run again." >&2
        exit 1
    fi
fi

if [[ -z "$app" ]]; then
    echo "==> Building Recall.app"
    "$REPO/scripts/build-app.sh"
    app="$REPO/build/Recall.app"
fi
app="${app%/}"
if [[ ! -x "$app/Contents/MacOS/RecallApp" || ! -x "$app/Contents/MacOS/recall" ]]; then
    echo "error: $app is not a Recall.app build (Contents/MacOS/RecallApp and recall are missing)" >&2
    exit 1
fi

mkdir -p "$prefix" "$bin_dir"
if [[ ! -w "$prefix" ]]; then
    echo "error: cannot write to $prefix. Pick another folder with --prefix." >&2
    exit 1
fi

if [[ -d "$link" && ! -L "$link" ]]; then
    echo "error: $link is a directory. Pick another folder with --bin-dir." >&2
    exit 1
fi
if [[ -e "$link" && ! -L "$link" && "$force" != true ]]; then
    echo "error: $link exists and is not a link. Move it away or pass --force." >&2
    exit 1
fi

signature_kind() {
    local details
    if details="$(LC_ALL=C codesign -dvv "$1" 2>&1)"; then
        if grep -qx 'Signature=adhoc' <<<"$details"; then
            echo "ad hoc"
            return
        elif grep -q '^Authority=' <<<"$details"; then
            echo "certificate"
            return
        fi
    elif [[ "$details" == *": code object is not signed at all" ]]; then
        echo "unsigned"
        return
    fi
    echo "error: could not determine the code signature of $1. Check it with codesign -dvv before installing." >&2
    return 1
}

was_running=false
replaced=false
link_stage=""
remove_stage() {
    rm -rf "$1" || echo "warning: could not remove $1" >&2
}

rollback_install() {
    if [[ -n "$link_stage" ]]; then
        remove_stage "$link_stage"
    fi
    if [[ "$replaced" == true ]]; then
        mv "$dest" "$stage/Recall.app" || return 1
    fi
    if [[ -e "$stage/previous.app" || -L "$stage/previous.app" ]]; then
        mv "$stage/previous.app" "$dest" || return 1
    fi
    remove_stage "$stage"
    if [[ "$was_running" == true ]]; then
        echo "==> Opening the Recall that was running again" >&2
        open_app "$dest"
    fi
}

stage="$(mktemp -d "$prefix/.recall-install.XXXXXXXX")"
trap rollback_install EXIT
ditto "$app" "$stage/Recall.app"

plist="$stage/Recall.app/Contents/Info.plist"
if ! /usr/bin/plutil -lint "$plist" >/dev/null 2>&1; then
    echo "error: missing or invalid app Info.plist" >&2
    exit 1
fi
if /usr/bin/plutil -type RecallVerificationOnly "$plist" >/dev/null 2>&1; then
    echo "error: cannot install a verification-only build" >&2
    exit 1
fi

incoming="$(signature_kind "$stage/Recall.app")"
if [[ "$incoming" == certificate ]]; then
    if ! codesign --verify --deep --strict "$stage/Recall.app"; then
        echo "error: signature verification failed for the staged Recall.app. Rebuild it before installing." >&2
        exit 1
    fi
else
    cat >&2 <<WARN
WARNING: This Recall.app build is $incoming. After a rebuild, macOS may ask
for Keychain access again. You may need to grant Accessibility, Screen
Recording and Microphone permissions again.
To use a consistent signing identity, rebuild with an Apple Development
certificate. See "Why the signing step matters" in README.md.
WARN
    if [[ -e "$dest" ]]; then
        installed="$(signature_kind "$dest")"
        if [[ "$installed" == certificate && "$allow_signature_downgrade" != true ]]; then
            echo "error: keeping the certificate-signed app. To accept this risk, pass --allow-signature-downgrade. --force alone will not downgrade it." >&2
            exit 1
        fi
    fi
fi

schema() {
    local value kind
    if kind="$(/usr/bin/plutil -type RecallSchemaVersion "$1" 2>/dev/null)"; then
        [[ "$kind" == integer ]] || { echo "error: invalid schema stamp type" >&2; return 1; }
        value="$(/usr/bin/plutil -extract RecallSchemaVersion raw -expect integer "$1")" || return 1
        [[ "$value" =~ ^[1-9][0-9]{0,8}$ ]] || return 1
        echo "$value"
    else
        echo unknown
    fi
}

signed_identity() {
    local bundle="$1" info="$1/Contents/Info.plist" details team revision key
    [[ ! -L "$bundle" && -x "$bundle/Contents/MacOS/RecallApp" && -x "$bundle/Contents/MacOS/recall" ]] || return 1
    for key in RecallVerificationOnly RecallVerificationRevision; do
        if /usr/bin/plutil -type "$key" "$info" >/dev/null 2>&1; then return 1; fi
    done
    [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -expect string "$info")" == "$BUNDLE_ID" ]] || return 1
    revision="$(/usr/bin/plutil -extract RecallRevision raw -expect string "$info")" || return 1
    [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || return 1
    local target requirement signer=""
    printf '%s\n' "$revision"
    for target in "$bundle" "$bundle/Contents/MacOS/recall"; do
        [[ ! -L "$target" ]] || return 1
        codesign --verify --deep --strict "$target" || return 1
        details="$(LC_ALL=C codesign -dvv -r- "$target" 2>&1)" || return 1
        team="$(sed -n 's/^TeamIdentifier=//p' <<<"$details")"
        requirement="$(sed -n 's/^designated => //p' <<<"$details")"
        [[ "$team" =~ ^[A-Z0-9]{10}$ && -n "$requirement" && "$requirement" != *$'\n'* ]] || return 1
        grep -Fxq "Identifier=$BUNDLE_ID" <<<"$details" || return 1
        [[ -z "$signer" || "$team" == "$signer" ]] || return 1
        signer="$team"
        printf '%s %s\n' "$team" "$requirement"
    done
}

require_absent() {
    local output
    if output="$("$@" 2>&1)"; then
        return 1
    else
        [[ $? == 1 && -z "$output" ]]
    fi
}

require_stopped() {
    local binary pattern
    for binary in RecallApp recall; do
        pattern="$(app_binary_pattern "$dest" "$binary")" || return 1
        require_absent pgrep -f -- "$pattern" || return 1
    done
    require_absent pgrep -u "$UID" -x 'RecallApp|recall' || return 1
    require_absent lsof -nP -a -u "$UID" -Fp -- "$dest/Contents/MacOS/RecallApp" "$dest/Contents/MacOS/recall"
}

if [[ "$attended" == true || ( -d "$dest" && ( "$incoming" == certificate || "${installed:-}" == certificate ) ) ]]; then
    previous="$dest/Contents/Info.plist"
    old="$(schema "$previous")"
    new="$(schema "$plist")"
    if [[ "$attended" == false && "$old" != "$new" ]]; then
        echo "error: schema differs ($old to $new). Review both signed builds before --attended-upgrade." >&2
        exit 1
    fi
    if [[ "$attended" == true ]]; then
        if [[ "$old" == unknown || "$new" == unknown ||
              ( "$recovery" == true && "$old" != "$new" ) ||
              ( "$recovery" == false && "$new" -le "$old" ) ||
              "$incoming" != certificate || "$(signature_kind "$dest")" != certificate ||
              "$dest" != /* || ! -L "$link" || "$(readlink "$link")" != "$dest/Contents/MacOS/recall" ]]; then
            echo "error: check signed builds, schema compatibility and the existing Recall command link" >&2
            exit 1
        fi
        if ! prior="$(signed_identity "$dest")" || ! next="$(signed_identity "$stage/Recall.app")"; then
            echo "error: could not verify both release identities" >&2
            exit 1
        fi
        if [[ "${prior#*$'\n'}" != "${next#*$'\n'}" || "$prior" == "$next" ]]; then
            echo "error: expected distinct revisions and unchanged app and CLI signing identities" >&2
            exit 1
        fi
        if [[ "$recovery" == true && ( "${prior%%$'\n'*}" != "$current_pin" || "${next%%$'\n'*}" != "$standby_pin" ) ]]; then
            echo "error: installed or standby revision does not match the reviewed pair" >&2
            exit 1
        fi
        mv "$stage/Recall.app" "$stage/previous"
        require_stopped || { echo "error: confirm Recall and its command are stopped" >&2; exit 1; }
        echo "Exchange location: $stage/previous"
        if [[ "$recovery" == true ]]; then
            echo "Keep the displaced bundle stopped pending independent review."
        else
            echo "Use the previous bundle for pre-migration recovery only."
            echo "Never restore or run it after the new app or command may have opened the database."
        fi
        trap - EXIT
        /usr/bin/python3 -IB - "$dest" "$stage/previous" <<'SWAP'
import ctypes
import os
import sys

swap = ctypes.CDLL(None, use_errno=True).renamex_np
swap.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
RENAME_SWAP = 2
if swap(os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2]), RENAME_SWAP):
    sys.exit("error: atomic exchange failed: " + os.strerror(ctypes.get_errno()))
SWAP
        echo "Installed schema $new. No launch requested. Validate the new app and history before removing the previous bundle."
        exit 0
    fi
fi

binaries=("$dest/Contents/MacOS/RecallApp" "$dest/Contents/MacOS/recall")
app_pattern="$(app_binary_pattern "$dest")"
terminate_script='function run(argv) {
    ObjC.import("AppKit");
    const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(argv[0]));
    if (app.isNil()) return "gone";
    const url = app.executableURL;
    if (url.isNil() || app.bundleIdentifier.js !== argv[2]) return "other";
    if (url.URLByResolvingSymlinksInPath.path.js.replace(/^\/private\//, "/") !== argv[1]) return "other";
    if (argv[3] === "check") return "ours";
    return app.terminate ? "asked" : "refused";
}'

own_app_pids() {
    pgrep -u "$UID" -f -- "$app_pattern" || true
}

user_app_pids() {
    pgrep -u "$UID" -x RecallApp | sort -n || true
}

copy_in_use() {
    ! require_absent lsof -nP -a -u "$UID" -Fp -- "$@"
}

app_in_use() {
    ! require_absent lsof -nP -a -u "$UID" -Fp -- "${binaries[0]}"
}

same_schema() {
    local old new
    old="$(schema "$dest/Contents/Info.plist" 2>/dev/null)" || return 1
    new="$(schema "$plist" 2>/dev/null)" || return 1
    [[ "$old" != unknown && "$old" == "$new" ]]
}

ask_to_quit() {
    local pid verdict executable command="" waited=0
    executable="$(physical_folder "$dest/Contents/MacOS")" || executable=""
    if [[ "$executable" == */Contents/MacOS && -f "$executable/recall" && ! -L "$executable/recall" && -x "$executable/recall" &&
          "$(user_app_pids)" == "$(sort -n <<<"$1")" ]] &&
        codesign --verify --deep --strict "${executable%/Contents/MacOS}" >/dev/null 2>&1; then
        command="$executable/recall"
    fi
    if [[ "$executable" == /private/* ]]; then
        executable="${executable#/private}"
    fi
    for pid in $1; do
        echo "==> Asking Recall to save and quit (pid $pid)"
        if [[ -n "$command" && "$(osascript -l JavaScript -e "$terminate_script" "$pid" "$executable/RecallApp" "$BUNDLE_ID" check 2>/dev/null)" == ours ]] &&
            "$command" quit --app-only --app-pid "$pid" </dev/null >/dev/null 2>&1; then
            continue
        fi
        verdict="$(osascript -l JavaScript -e "$terminate_script" "$pid" "$executable/RecallApp" "$BUNDLE_ID" 2>/dev/null)" || verdict=""
        if [[ "$verdict" != asked && "$verdict" != refused && "$verdict" != gone ]]; then
            echo "error: could not confirm that pid $pid is Recall from $dest, so nothing was changed. Quit Recall from its menu bar icon, then run the same command again." >&2
            return 1
        fi
    done
    while [[ -n "$(own_app_pids)" && $waited -lt 80 ]]; do
        sleep 1
        waited=$((waited + 1))
    done
    if [[ -n "$(own_app_pids)" ]]; then
        cat >&2 <<STILL
error: Recall is still running from $dest, so nothing was changed.
If it is asking about your meeting notes, copy or discard them first.
If it shows a message about a delete, answer that first.
It may still be saving, and it may quit by itself once it finishes. If it does, open it again.
Wait for saving to finish, or quit Recall from its menu bar icon, then run the same command again.
STILL
        return 1
    fi
    was_running=true
}

wait_until_unused() {
    local waited=0 pids
    while copy_in_use "$@"; do
        if [[ $waited -ge 15 ]]; then
            pids="$(lsof -nP -a -u "$UID" -Fp -- "$@" 2>/dev/null | sed -n 's/^p//p' | tr '\n' ' ')" || true
            if [[ -n "${pids// /}" ]]; then
                echo "error: a program from $dest is still running (pid ${pids% }), so nothing was replaced." >&2
            else
                echo "error: could not confirm that nothing from $dest is still running, so nothing was replaced." >&2
                echo "Check with: lsof -- $*" >&2
            fi
            cat >&2 <<BUSY
A Recall command or an assistant app may still be using this copy. Wait for the command
to finish, or close its Recall connection. If your version offers Quit & Close AI Connections,
you can use it to close Recall and its helpers. After quitting manually, rerun the update
and open Recall again.
BUSY
            return 1
        fi
        sleep 1
        waited=$((waited + 1))
    done
}

link_stage="$(mktemp -d "$bin_dir/.recall-link.XXXXXXXX")"
running="$(own_app_pids)"
for pid in $(app_pids "$dest"); do
    if ! grep -qx "$pid" <<<"$running"; then
        echo "error: another user on this Mac is running Recall from $dest, so nothing was changed. Install into your own folder with --prefix, or run again after they quit Recall." >&2
        exit 1
    fi
done
if [[ -n "$running" && "$force" != true && "$update" != true ]]; then
    echo "error: Recall is running from $dest. Quit it from its menu, or run again with --update." >&2
    exit 1
fi
if [[ "$update" == true && -z "$running" ]] && app_in_use; then
    echo "error: could not confirm that Recall from $dest is closed, so nothing was changed. If it is open, quit it from its menu bar icon, then run the same command again." >&2
    echo "Check with: lsof -- ${binaries[0]}" >&2
    exit 1
fi
if [[ "$update" == true && -n "$running" ]] && ! same_schema; then
    wait_until_unused "${binaries[1]}" || exit 1
fi
if [[ -n "$running" ]]; then
    ask_to_quit "$running" || exit 1
fi
keeps_connections=false
if [[ "$update" == true ]]; then
    if same_schema; then
        if copy_in_use "${binaries[@]}"; then
            keeps_connections=true
        fi
    else
        wait_until_unused "${binaries[@]}" || exit 1
    fi
fi

echo "==> Installing Recall.app at $dest"
if [[ -e "$dest" || -L "$dest" ]]; then
    mv "$dest" "$stage/previous.app"
fi
mv "$stage/Recall.app" "$dest"
replaced=true

echo "==> Linking $link"
ln -s "$dest/Contents/MacOS/recall" "$link_stage/recall"
mv -fh "$link_stage/recall" "$link"
trap - EXIT
remove_stage "$stage"
remove_stage "$link_stage"

if [[ "$was_running" == true ]]; then
    echo "==> Opening Recall again"
    open_app "$dest"
fi

echo ""
echo "Installed $dest (bundle ID $BUNDLE_ID)."
case ":$PATH:" in
    *":$bin_dir:"*) echo "The recall command is ready: recall status" ;;
    *)
        echo "Add $bin_dir to your PATH to use the recall command:"
        echo "  echo 'export PATH=\"$bin_dir:\$PATH\"' >> ~/.zshrc   # then open a new terminal"
        ;;
esac
echo ""
echo "Start Recall:     open \"$dest\""
echo "Start at login:   on for new installs. To change it: the welcome window, or recall login-item enable or disable"
echo "Update later:     Extract the next source ZIP into a new folder or update your Git checkout."
echo "                  From there, run scripts/install.sh --update with the original --prefix and --bin-dir."
echo "                  For a ZIP, close Recall connections first. Your chat apps can stay open."
echo "                  Use the same signing identity. macOS may ask for permissions again."
if [[ "$keeps_connections" == true ]]; then
    echo "Assistant connections that were already open stay connected. Each may keep using the"
    echo "previous version until its app reconnects."
fi
echo ""
"$dest/Contents/MacOS/recall" permissions
