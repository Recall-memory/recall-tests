#!/bin/bash
set -u
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${CLOUD_JOB:-}" != 1 ]; then
    echo "only on a cloud Mac"
    exit 64
fi
here=$(cd "$(dirname "$0")" && pwd)
folder="$HOME/browser-page-test"
mkdir "$folder" || exit 1
for number in 1 2 3; do
    link=""
    length=40
    [ "$number" = 1 ] && length=6
    [ "$number" = 1 ] && link='<p><a href="page-2.html" target="_blank">Second page</a></p>'
    cat > "$folder/page-$number.html" <<PAGE || exit 1
<!doctype html><meta charset="utf-8"><title>Page $number</title>
<style>body { font: 28px sans-serif; margin: 40px } button, a { font: inherit; padding: 12px 24px }</style>
<h1>Page $number</h1><p><button id="start">Start</button></p>$link
<script>
const button = document.getElementById("start");
button.onclick = () => {
  button.disabled = true;
  const context = new AudioContext(), source = context.createOscillator();
  source.connect(context.destination);
  source.start();
  source.stop($length);
  context.resume();
  const timer = setInterval(() => { document.title = "Page $number " + context.state + " " + Math.floor(context.currentTime); }, 500);
  source.onended = () => {
    clearInterval(timer);
    context.close();
    document.title = "Page $number ended";
    button.disabled = false;
  };
};
</script>
PAGE
done
swiftc -O -o "$RUNNER_TEMP/pages" "$here/pages.swift" || exit 1
echo "macOS $(sw_vers -productVersion), Safari $(defaults read /Applications/Safari.app/Contents/Info CFBundleShortVersionString)"
"$RUNNER_TEMP/pages" "$folder"
