#!/bin/sh
set -u
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RECALL_CLOUD_JOB:-}" != 1 ]; then
    echo "only on a cloud Mac"
    exit 64
fi
here=$(cd "$(dirname "$0")" && pwd)
out=$1
mkdir "$out" || exit 1
clang -O1 -framework AudioToolbox -framework CoreFoundation -o "$out/quiet" "$here/quiet.c" || exit 1
clang -O1 -framework CoreAudio -framework CoreFoundation -o "$out/count" "$here/count.c" || exit 1
/usr/bin/python3 - "$out/quiet.wav" <<'PY' || exit 1
import sys, wave
with wave.open(sys.argv[1], "wb") as file:
    file.setnchannels(1)
    file.setsampwidth(2)
    file.setframerate(48000)
    file.writeframes(bytes(2 * 48000 * 20))
PY
echo "macOS $(sw_vers -productVersion)"
result=0

look() {
    label=$1
    shift
    "$@" >/dev/null 2>&1 &
    player=$!
    "$out/count" "$player" "$label" || result=1
    if [ "$player" -gt 1 ] && kill -0 "$player" 2>/dev/null; then kill "$player"; fi
    wait "$player" 2>/dev/null
}

look "macOS's own player" /usr/bin/afplay "$out/quiet.wav"
look "own tool" "$out/quiet"
exit $result
