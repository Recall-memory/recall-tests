#!/usr/bin/env bash

set -euo pipefail

DEFAULT_SERVICE="io.github.harsha0912.recall"
NO_SUCH_KEY=44
REPO="$(cd "$(dirname "$0")/.." && pwd)"

prefix="$HOME/Applications"
bin_dir="$HOME/.local/bin"
data_choice="ask"
dry_run=false

usage() {
    cat <<'USAGE'
Removes Recall.app, its login item and the `recall` link. Keeps your
recorded history unless you say otherwise. No sudo.

Usage: scripts/uninstall.sh [--prefix DIR] [--bin-dir DIR]
                            [--delete-data | --keep-data] [--dry-run]

  --prefix DIR   Folder Recall.app was installed into. Default: ~/Applications.
  --bin-dir DIR  Folder that holds the `recall` link. Default: ~/.local/bin.
  --delete-data  Also delete Recall's files in the data folder and its
                 Keychain keys, without asking. This cannot be undone.
                 Looks through the folder first, and stops if it finds
                 files it doesn't know.
  --keep-data    Keep them without asking.
  --dry-run      Print what would happen. Asks nothing and changes nothing.
  -h, --help     Show this text.

Without --delete-data or --keep-data it asks in a terminal, and keeps the
data when nobody can answer.

Environment:
  RECALL_DATA_DIR          The data folder. Default: ~/Library/Application Support/Recall,
                           or ~/Recall if it holds an older history.
                           If it's set but empty, nothing is changed. If only
                           this is set, the Keychain keys stay.
  RECALL_KEYCHAIN_SERVICE  The Keychain service whose keys to delete.
                           Default: io.github.harsha0912.recall. With another
                           one, set RECALL_DATA_DIR to its folder too. If
                           that's missing, or is ~/Recall or the default
                           folder, no history or keys are deleted.
USAGE
}

needs_value() {
    if [[ -z "${2//[[:space:]]/}" || "$2" == -* ]]; then
        echo "error: Nothing was changed: $1 needs a folder." >&2
        exit 2
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix) needs_value "$1" "${2:-}"; prefix="$2"; shift 2 ;;
        --bin-dir) needs_value "$1" "${2:-}"; bin_dir="$2"; shift 2 ;;
        --delete-data) data_choice="delete"; shift ;;
        --keep-data) data_choice="keep"; shift ;;
        --dry-run) dry_run=true; shift ;;
        -h | --help) usage; exit 0 ;;
        *) echo "error: unknown option $1" >&2; usage >&2; exit 2 ;;
    esac
done

for name in RECALL_DATA_DIR HOME; do
    value="${!name-not set}"
    if [[ -z "${value//[[:space:]]/}" ]]; then
        echo "error: Nothing was changed: $name is set, but empty. Set it to the folder you mean." >&2
        exit 1
    fi
done

# shellcheck source=scripts/lib/app-process.sh
source "$REPO/scripts/lib/app-process.sh"

run() {
    if [[ "$dry_run" == true ]]; then
        echo "    would run: $*"
    else
        "$@"
    fi
}

holds() {
    local inner
    for inner in / /System /System/Volumes /System/Volumes/Data; do
        [[ "$1" -ef "$inner" ]] && return 0
    done
    inner="$(CDPATH='' cd -- "$2" 2>/dev/null && pwd -P)" || return 1
    while [[ -n "$inner" ]]; do
        [[ "$1" -ef "$inner" ]] && return 0
        inner="${inner%/*}"
    done
    return 1
}

is_usual_folder() {
    local folder path="$1"
    while [[ "$path" == ?*/ ]]; do
        path="${path%/}"
    done
    for folder in "${usual_folders[@]}"; do
        if [[ "$path" == "$folder" ]] || holds "$folder" "$path"; then
            return 0
        fi
    done
    return 1
}

holds_more_than_recall() {
    local folder
    holds "$1" "$HOME/Library/Application Support" && return 0
    for folder in "${usual_folders[@]}"; do
        [[ "$1" -ef "$folder" ]] && continue
        holds "$1" "$folder" && return 0
    done
    return 1
}

is_recalls_own() {
    local id='[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}'
    local names='recall\.db(-(wal|shm|journal|keys\.lock|schema\.lock|purge\.lock|purge-pending))?'
    names+='|recall\.db-upgrading\.json|recall\.db-backup-[0-9]{8}-[0-9]{6}(-(wal|shm|clean))*'
    names+='|media|coverage|discarded-video|recording-copies|backup-staging|models|sessions|relay'
    names+='|update-(requests|way-back|session)|pending-update|Current\.app|media-lost\.log'
    names+='|(config|control|onboarding|settings-mark|cleanup-dates|lock-check|own-windows)\.json(\.lock)?'
    names+='|((app|claude|update)-status|update-runner|screen-images|remote-link)\.json(\.lock)?'
    names+='|(personal-remote-mcp|full-backup|full-backup-source|restore-unfinished)\.json(\.lock)?'
    names+='|config-before-restore(-[0-9]+)?\.json|mcp-(claudeDesktop|codex)(-initialized)?\.json'
    names+='|visual-(claude-code|codex|t3)(-connected)?\.json|(updates|cadence)\.(sealed|lock)'
    names+='|google-drive-(on|kept|forget)|google-setup|full-backup-left|server-token'
    names+='|(recall-backup|recall-new-file|full-backup-recordings|google-drive-forget)\.lock'
    names+='|update-(guard|worker|runner)\.lock|\.(schema|key-creation)\.lock|\.DS_Store'
    names+="|google-drive-forget-$id(\\.new)?|\\.(pending|retained)-$id"
    names+='|\.server-token\.partial|\.dat\.nosync[A-Za-z0-9.]+'
    local files="\\.[a-z][a-z0-9-]*(\\.json)?[.-]$id(\\.partial)?"
    local name="${1##*/}"
    name="${name#._}"
    name="${name%.sb-????????-??????}"
    [[ "$name" =~ ^($names)$ ]] || [[ ! -d "$1" && "$name" =~ ^($files)$ ]]
}

is_surely_absent() {
    local parent="$1"
    [[ ! -e "$1" && ! -L "$1" ]] || return 1
    while [[ "$parent" == */* ]]; do
        parent="${parent%/*}"
        [[ -e "${parent:-/}" || -L "$parent" ]] || continue
        [[ -d "${parent:-/}" && -x "${parent:-/}" ]]
        return
    done
    return 1
}

is_one_of_the_usual() {
    local folder
    for folder in "${usual_folders[@]}"; do
        [[ "$1" == "$folder" || "$1" -ef "$folder" ]] && return 0
    done
    return 1
}

look_into() {
    local folder="$1" item name place marked=false odd=""
    local places=()
    own_items=()
    problem=""
    if is_surely_absent "$folder"; then
        if [[ -n "$custom_data_dir" ]]; then
            problem="$folder isn't there."
            [[ "$service" == "$DEFAULT_SERVICE" ]] || problem+=$'\n'"       $LEFT_KEYS"
        fi
        return 0
    fi
    if [[ ! -e "$folder" && ! -L "$folder" ]]; then
        problem="$folder can't be looked into. Check the folders above it: their"$'\n'
        problem+="       permissions, and links that lead nowhere."
    elif [[ -L "$folder" ]]; then
        problem="$folder is a link. Set RECALL_DATA_DIR to the folder it"$'\n'
        problem+="       leads to, or remove the link if that folder is gone."
    elif holds "$folder" "$HOME"; then
        problem="$folder holds your home folder. $MEANT"
    elif holds_more_than_recall "$folder"; then
        problem="$folder holds more than Recall's own folder. $MEANT"
    elif [[ "$folder/" == */../* ]]; then
        problem="$folder has .. in it. Set RECALL_DATA_DIR to the plain path."
    elif [[ ! -d "$folder" || ! -r "$folder" || ! -x "$folder" ]]; then
        problem="$folder can't be read as a folder. Check its permissions."
    elif [[ -e "$folder/.git" ]]; then
        problem="$folder is a git checkout. $MEANT"
    elif ! find "$folder" -mindepth 1 -maxdepth 1 >/dev/null 2>&1; then
        problem="$folder can't be read in full. Check its permissions."
    fi
    [[ -z "$problem" ]] || return 0

    while IFS= read -r -d '' item; do
        name="${item##*/}"
        if ! is_recalls_own "$item" || [[ -L "$item" && "$name" != models ]]; then
            [[ ! -L "$item" ]] || name+=" (a link)"
            odd+="$name"$'\n'
            continue
        fi
        own_items+=("$item")
    done < <(find "$folder" -mindepth 1 -maxdepth 1 -print0)
    for place in media coverage; do
        [[ -d "$folder/$place" ]] && places+=("$folder/$place")
    done
    if [[ ${#places[@]} -gt 0 ]]; then
        odd+="$(find "${places[@]}" ! -type d ! -name '*.enc' ! -name '.*.row' \
            ! -name '.*.partial' ! -name '._*' ! -name '.dat.nosync*' ! -name .DS_Store 2>&1 || true)"
    fi
    for name in "${marks[@]}"; do
        [[ -f "$folder/$name" ]] && marked=true
    done
    if [[ -n "$odd" ]]; then
        problem="$folder also holds things this script doesn't know as Recall's:"$'\n'
        problem+="$(echo "$odd" | sed -n '/./{s/^ *$/(a name of spaces)/;s/[[:cntrl:]]/?/g;s/^/         /;p;}' | sed -n '1,5p')"
        problem+=$'\n'"       Move them out and run this again. Look where a link leads first:"
        problem+=$'\n'"       what is there stays."
    elif [[ "$marked" == false ]] && ! is_one_of_the_usual "$folder"; then
        problem="$folder doesn't look like a Recall data folder. If it is one, look into it"$'\n'
        problem+="       and delete it yourself."
    fi
}

may_hold_history() {
    local file
    is_surely_absent "$1" && return 1
    [[ -e "$1" ]] || return 0
    [[ -d "$1" && ! ( -r "$1" && -x "$1" ) ]] && return 0
    for file in "$1"/recall.db* "$1/media"; do
        [[ -e "$file" || -L "$file" ]] && return 0
    done
    return 1
}

find_other_history() {
    local folder
    other_history=""
    for folder in "${usual_folders[@]}"; do
        [[ "$folder" == "$data_dir" || "$folder" -ef "$data_dir" ]] && continue
        if may_hold_history "$folder"; then
            other_history="$folder"
        fi
    done
}

delete_data() {
    local item name left="" round
    if [[ -n "$(other_recalls)" ]]; then
        echo "error: No history was deleted: another Recall is running. Quit it from its menu" >&2
        echo "       and run this again." >&2
        exit 1
    fi
    for round in 1 2 3; do
        look_into "$data_dir"
        if [[ -n "$problem" ]]; then
            if [[ "$round" -eq 1 ]]; then
                echo "error: No history was deleted: $problem" >&2
            else
                echo "error: Only a part was deleted. The rest and the Keychain keys stay:" >&2
                echo "       $problem" >&2
            fi
            exit 1
        fi
        [[ "$round" -gt 1 ]] || echo "==> Deleting Recall's files in $data_dir"
        for item in ${own_items[@]+"${own_items[@]}"}; do
            for name in "${marks[@]}"; do
                [[ "$item" == "$data_dir/$name" ]] && continue 2
            done
            run rm -rf "$item" || true
        done
        [[ "$dry_run" == false && -d "$data_dir" ]] || break
        left="$(find "$data_dir" -mindepth 1 -maxdepth 1 ! -name recall.db \
            ! -name settings-mark.json ! -name recall.db-keys.lock 2>&1)" || true
        [[ -n "$left" ]] || break
    done
    if [[ -z "$left" ]]; then
        for name in "${marks[@]}"; do
            [[ -e "$data_dir/$name" ]] || continue
            run rm -f "$data_dir/$name" || left="$name"
            [[ -z "$left" ]] || break
        done
    fi
    if [[ -n "$left" ]]; then
        echo "error: Some files in $data_dir can't be deleted or keep coming back, so" >&2
        echo "       they and the Keychain keys stay. Quit every Recall and run this again." >&2
        exit 1
    fi
    [[ -d "$data_dir" ]] || return 0
    if ! run rmdir "$data_dir"; then
        echo "error: $data_dir isn't empty, so it and the Keychain keys stay. Look into" >&2
        echo "       it and delete it yourself." >&2
        exit 1
    fi
}

other_recalls() {
    local pid ours=""
    [[ "$had_app" == false ]] || ours=" $(app_pids "$dest" | tr '\n' ' ') "
    for pid in $(pgrep -f -- "/Contents/MacOS/RecallApp( |$)" || true); do
        [[ "$ours" == *" $pid "* ]] || echo "$pid"
    done
}

delete_key() {
    local status=0
    echo "==> Deleting Keychain item $service / $1"
    security delete-generic-password -s "$service" -a "$1" >/dev/null 2>&1 || status=$?
    case "$status" in
        0) return 0 ;;
        "$NO_SUCH_KEY") echo "    (not found)" ;;
        *) echo "    (could not be deleted)" ;;
    esac
    return 1
}

delete_remote_keys() {
    local item account status
    while true; do
        status=0
        item="$(security find-generic-password -s "$service" 2>/dev/null)" || status=$?
        account="$(echo "$item" | sed -n 's/^ *"acct"<blob>="\(remote-authorization-[0-9A-Fa-f-]*\)"$/\1/p')"
        [[ "$status" -eq 0 && -n "$account" ]] || break
        delete_key "$account" || break
    done
    if [[ "$status" -ne "$NO_SUCH_KEY" ]]; then
        echo "    Some keys may be left. To delete them, search for Recall in Keychain Access. Delete"
        echo "    only items that say $service under Where."
    fi
}

told_about_drive=false
tell_about_drive() {
    [[ "$told_about_drive" == false ]] || return 0
    told_about_drive=true
    local stays=false
    if [[ -e "$data_dir/google-drive-on" || -e "$data_dir/google-drive-kept" ]]; then
        stays=true
        echo "==> Copies of older video and audio may stay on Google Drive."
    fi
    if [[ -e "$data_dir/full-backup.json" ]]; then
        stays=true
        echo "==> The copy that Back Up Everything keeps on Google Drive stays there."
        if [[ "$data_choice" == "delete" ]]; then
            echo "    Without this history, Recall can't remove it for you."
        else
            echo "    To have Recall remove it, keep the history for now, install Recall again,"
            echo "    turn the backup off in its Settings and wait until it's off."
        fi
    fi
    if [[ -e "$data_dir/full-backup-source.json" || -e "$data_dir/full-backup-left" ]]; then
        stays=true
        echo "==> An earlier full backup may stay on Google Drive."
    fi
    [[ "$stays" == true ]] || return 0
    echo "    To delete that yourself, open Google Drive in a browser with the Google account you"
    echo "    used. Choose Settings, then Manage apps. Find Recall there, or your own Google"
    echo "    project if you built Recall with one. Choose Options, then Delete hidden app data."
    echo "    That deletes everything Recall keeps in that account: video, audio and full"
    echo "    backups, also from your other Macs."
}

marks=(settings-mark.json recall.db-keys.lock recall.db)
usual_folders=("$HOME/Library/Application Support/Recall" "$HOME/Recall")
dest="$prefix/Recall.app"
had_app=false
[[ ! -d "$dest" ]] || had_app=true
link="$bin_dir/recall"
custom_data_dir="${RECALL_DATA_DIR:-}"
if [[ -z "${custom_data_dir//[[:space:]]/}" ]]; then
    custom_data_dir=""
    data_dir="$HOME/Library/Application Support/Recall"
    if [[ ! -e "$data_dir/recall.db" && -f "$HOME/Recall/recall.db" && ! -e "$HOME/Recall/.git" ]]; then
        data_dir="$HOME/Recall"
    fi
elif [[ "$custom_data_dir" == \~ || "$custom_data_dir" == \~/* ]]; then
    data_dir="$HOME${custom_data_dir#\~}"
else
    data_dir="$custom_data_dir"
fi
[[ "$data_dir" == /* ]] || data_dir="$PWD/$data_dir"
while [[ "$data_dir" == ?*/ || "$data_dir" == ?*/. ]]; do
    data_dir="${data_dir%.}"
    data_dir="${data_dir%/}"
done
service="${RECALL_KEYCHAIN_SERVICE:-$DEFAULT_SERVICE}"
MEANT="Set RECALL_DATA_DIR to the folder you mean."
LEFT_KEYS="If you deleted it, its keys may be left: items in Keychain Access with $service under Where."

needs_folder=false
if [[ "$service" != "$DEFAULT_SERVICE" ]] && is_usual_folder "$data_dir"; then
    needs_folder=true
elif [[ -z "$custom_data_dir" && -n "${RECALL_KEYCHAIN_SERVICE+set}" && -z "$RECALL_KEYCHAIN_SERVICE" ]]; then
    needs_folder=true
fi
delete_question="Delete all recorded history in $data_dir and Recall's Keychain keys?"
find_other_history
if [[ -n "$custom_data_dir" && -z "${RECALL_KEYCHAIN_SERVICE:-}" ]] ||
    [[ "$service" == "$DEFAULT_SERVICE" && -n "$other_history" ]]; then
    delete_question="Delete all recorded history in $data_dir? The Keychain keys stay."
fi
would_ask=false
if [[ "$data_choice" == "ask" && -t 0 && -e "$data_dir" ]]; then
    would_ask=true
fi
if [[ "$needs_folder" == true ]] && [[ "$data_choice" == "delete" || "$would_ask" == true ]]; then
    echo "error: Nothing was deleted: RECALL_KEYCHAIN_SERVICE is set, but the folder is Recall's" >&2
    echo "       usual one or inside it, so this could delete your real history. To delete a test" >&2
    echo "       history in another folder, set RECALL_DATA_DIR to that folder. To remove only the app, use" >&2
    echo "       --keep-data." >&2
    exit 1
fi

if [[ "$data_choice" == "delete" || "$would_ask" == true ]]; then
    look_into "$data_dir"
    if [[ -z "$problem" && -z "$custom_data_dir" && -n "$other_history" ]]; then
        problem="There may be a Recall history in both of these folders,"$'\n'
        problem+="       and both need the same Keychain keys:"$'\n'
        problem+="         $data_dir"$'\n'"         $other_history"$'\n'
        problem+="       To delete one, set RECALL_DATA_DIR to it. The keys then stay."
    fi
    if [[ -z "$problem" && -n "$(other_recalls)" ]]; then
        problem="Another Recall is running. Quit it from its menu first."
    fi
    if [[ -n "$problem" ]]; then
        echo "error: Nothing was deleted: $problem" >&2
        echo "       To remove only the app, use --keep-data." >&2
        exit 1
    fi
fi

if [[ -d "$dest" ]]; then
    if [[ -n "$(app_pids "$dest")" ]]; then
        if [[ "$dry_run" == true ]]; then
            echo "    would quit Recall running from $dest"
        else
            quit_app "$dest"
        fi
    fi

    for pid in $(app_pids "$dest" recall); do
        echo "==> Stopping recall (pid $pid), started by an assistant or \`recall server\`"
        run kill -TERM "$pid" 2>/dev/null || true
    done

    echo "==> Turning off Start at login"
    if ! run "$dest/Contents/MacOS/recall" login-item disable; then
        echo "    Could not turn it off. Remove Recall in System Settings > General > Login Items."
    fi

    echo "==> Removing $dest"
    run rm -rf "$dest"
else
    echo "==> No Recall.app in $prefix"
fi

if [[ -L "$link" && "$(readlink "$link")" == "$dest/Contents/MacOS/recall" ]]; then
    echo "==> Removing $link"
    run rm -f "$link"
fi

if [[ "$data_choice" == "ask" ]]; then
    data_choice="keep"
    if [[ "$dry_run" == true && "$needs_folder" == false ]]; then
        if [[ -n "$custom_data_dir" || -z "$other_history" ]]; then
            echo "==> Would ask: $delete_question"
        fi
    elif [[ "$would_ask" == true && -e "$data_dir" ]]; then
        echo ""
        tell_about_drive
        echo "$delete_question"
        echo "This cannot be undone."
        read -r -p "Type yes to delete, anything else keeps it: " answer
        [[ "$answer" == "yes" ]] && data_choice="delete"
    fi
fi

tell_about_drive

if [[ "$data_choice" == "delete" ]]; then
    delete_data
    find_other_history
    if [[ "$service" == "$DEFAULT_SERVICE" && -n "$other_history" ]]; then
        echo "    Keeping the Keychain keys, because $other_history may hold a history that"
        echo "    needs them."
    elif [[ -n "$custom_data_dir" && -z "${RECALL_KEYCHAIN_SERVICE:-}" ]]; then
        echo "    Keeping the Keychain keys: RECALL_DATA_DIR is set, and another"
        echo "    history may need them. The README's Uninstall section says how to delete them once"
        echo "    you need no Recall history any more."
    else
        for account in database-key media-key google-refresh-token; do
            if [[ "$dry_run" == true ]]; then
                echo "==> Deleting Keychain item $service / $account"
                echo "    would run: security delete-generic-password -s $service -a $account"
            else
                delete_key "$account" || true
            fi
        done
        if [[ "$dry_run" == true ]]; then
            echo "==> Would look for Keychain items $service / remote-authorization-… and delete them"
        else
            delete_remote_keys
        fi
    fi
else
    echo "==> Keeping $data_dir and the Keychain keys"
    if [[ -z "$custom_data_dir" && "$service" == "$DEFAULT_SERVICE" && "$needs_folder" == false ]]; then
        echo "    Delete them later with: scripts/uninstall.sh --delete-data"
    fi
fi

for pid in $(other_recalls); do
    echo "Note: another Recall is still running (pid $pid). Quit it from its menu."
done

echo ""
echo "Done. macOS still remembers the permission switches for Recall. To clear"
echo "them too, run this yourself:"
echo "  tccutil reset All $DEFAULT_SERVICE"
