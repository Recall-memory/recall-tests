import ctypes, fcntl, json, os, pathlib, re, signal, struct, subprocess, sys, threading, time
from concurrent.futures import ThreadPoolExecutor

BEGAN = time.time()
HERE = pathlib.Path(__file__).resolve().parent
SOURCE = pathlib.Path.cwd()
OUT = pathlib.Path(os.environ["OUT"])
PLAN = sys.argv[1]
PUBLIC = os.environ.get("GITHUB_ACTIONS") == "true"
LAST = float(sys.argv[2]) * 60
APP, STAGE, DATA = OUT / "Recall.app", OUT / "Stage.app/Contents/MacOS/stage", OUT / "data"
CLI = str(APP / "Contents/MacOS/recall")
NOUNS = (HERE / "stage.swift").read_text().split('let nouns = "')[1].split('"')[0].split()
SENTENCES = 230
APP_ID = "test.example.recall-cut" + os.environ.get("CUT_NAME", "")
if subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1" or os.environ.get("RECALL_CLOUD_JOB") != "1":
    sys.exit("Only for a throwaway cloud Mac.")

LIMITS = """LIMITS, written before the first run. Rules 1, 2, 4 and 7 corrected after it, because the readme says: a pause throws away the open sound, clips of the last minute still waiting for words, and the video in progress; a lock turns Call Mode off
 a run counts only if at least 90% of the sentences before the first interruption are saved
 recorded = the words are saved, or a saved clip covers the sentence. It's looked up right before each interruption and at the end
 1 lock, quit, app swapped: a sentence that ended 5 s or more before it is missing = BAD. Pause: only counted
 2 after resume or unlock (Call Mode switched on again) the first new sentence starts later than 10 s, after opening again later than 20 s = BAD (5 s more allowed, because a sentence comes every 5 s)
 3 crash (killed): a sentence that ended 35 s or more before it is missing = BAD; less is only counted
 4 macOS's recorder or sound service restarted, second recorder, busy Mac, display off, full disk: not saving again 30 s after it's over = BAD. The last 35 s before a pause or crash don't count
 5 a sentence missing during the second recorder or the busy Mac = BAD
 6 the status says recording while no sentence is saved for 15 s or more, outside 1 to 3 = BAD
 7 no new screen text within 15 s, or no new picture within 20 s after going on = BAD. Pictures only if the video could be saved, so not before a pause or crash"""


def say(*parts):
    print(*parts, flush=True)


def out(*command, limit=60, env=None):
    try:
        done = subprocess.run(list(map(str, command)), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit, env=env)
        return (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return "TIMED OUT"


def stop(text):
    say("STOPPED", text)
    sys.exit(1)


def left():
    return BEGAN + LAST - time.time()


def build():
    def once(path, old, new):
        text = (SOURCE / path).read_text()
        if text.count(old) != 1:
            stop(f"{path} looks different")
        (SOURCE / path).write_text(text.replace(old, new))

    (SOURCE / "Sources/RecallCLI/SavedCommand.swift").write_text((HERE / "Saved.swift").read_text())
    line = "    public func readKey(named name: KeyName) throws -> Data? {\n"
    once("Sources/RecallKeychain/KeychainKeyStore.swift", line, line + '        if service.hasPrefix("cuttest.") {\n            return Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &+ name.rawValue.count) })\n        }\n')
    once("Sources/RecallCLI/DebugCommand.swift", "[SimulateCommand.self, RowsCommand.self]", "[SimulateCommand.self, RowsCommand.self, SavedCommand.self]")
    began = time.time()
    with open(OUT / "build.log", "w") as log:
        code = subprocess.run(["scripts/build-app.sh"], cwd=SOURCE, env=dict(os.environ, RECALL_SIGN_IDENTITY="-"), stdin=subprocess.DEVNULL, stdout=log, stderr=log).returncode
    if code:
        lines = (OUT / "build.log").read_text(errors="replace").splitlines()
        stop("no build: " + " | ".join(([l for l in lines if "error" in l] or lines)[-6:]))
    out("/usr/bin/ditto", SOURCE / "build/Recall.app", APP)
    out("/usr/bin/plutil", "-replace", "CFBundleIdentifier", "-string", APP_ID, APP / "Contents/Info.plist")
    out("/usr/bin/codesign", "--force", "--sign", "-", "--identifier", APP_ID, "--preserve-metadata=entitlements,flags,runtime", APP)
    if subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(APP)]).returncode:
        stop("the test copy's signature")
    say("BUILT in", round(time.time() - began), "s", out(CLI, "version"))


def nouns(number):
    return [NOUNS[(number * 3 + k * 1 + (number // 13) * 7) % len(NOUNS)] for k in range(3)]


def voices():
    folder = OUT / "voice"
    folder.mkdir()
    forms = ["The {} is next to the {}, and the {} is behind it.", "Please put the {} beside the {} and the {}.", "We need a {}, a {} and a {} today."]

    def one(number):
        words = forms[number % 3].format(*nouns(number))
        file = folder / f"{number}.wav"
        for choice in (["-v", "Samantha"], []):
            out("/usr/bin/say", *choice, "-o", file, "--file-format=WAVE", "--data-format=LEI16@24000", words, limit=90)
            if file.exists() and file.stat().st_size > 30_000:
                return True
        return False

    with ThreadPoolExecutor(3) as pool:
        good = sum(pool.map(one, range(SENTENCES)))
    say("VOICES", good, "of", SENTENCES)
    contents = OUT / "Stage.app/Contents"
    (contents / "MacOS").mkdir(parents=True)
    said = out("/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "5", HERE / "stage.swift", "-o", STAGE, limit=400)
    if not STAGE.exists():
        stop("stage: " + said[-600:])
    out("/usr/bin/plutil", "-create", "xml1", contents / "Info.plist")
    for key, word in (("CFBundleIdentifier", "test.example.stage"), ("CFBundleName", "Stage"), ("CFBundleExecutable", "stage"), ("CFBundlePackageType", "APPL")):
        out("/usr/bin/plutil", "-insert", key, "-string", word, contents / "Info.plist")
    out("/usr/bin/codesign", "-f", "-s", "-", contents.parent)


ENV = dict(os.environ, RECALL_DATA_DIR=str(DATA), RECALL_MODELS_DIR=str(OUT / "models"), RECALL_KEYCHAIN_SERVICE="cuttest.recall", RECALL_TEST_HOOKS="1")
recall, menu, scenes = None, [], []
kept_so_far, unlocked = {}, {}


def command(*parts, limit=40):
    return out(CLI, *parts, limit=limit, env=ENV)


def status():
    try:
        return json.loads((DATA / "app-status.json").read_text())
    except (OSError, ValueError):
        return {}


def watch_status():
    last = None
    while True:
        now = status()
        alive = recall is not None and recall.poll() is None
        seen = (now.get("state") if alive else "app closed", (now.get("message") or "")[:150] if alive else "")
        if seen != last:
            menu.append((time.time(), *seen))
            last = seen
        time.sleep(0.4)


def open_recall(why):
    global recall
    say(f"ON PURPOSE open {why} at {time.time():.1f}")
    log = open(OUT / "app.log", "a")
    recall = subprocess.Popen([str(APP / "Contents/MacOS/RecallApp")], env=ENV, stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
    say("  pid", recall.pid)


def quit_recall(why):
    began = time.time()
    say(f"ON PURPOSE quit {why} at {began:.1f} pid {recall.pid}")
    said = command("quit", "--app-only", limit=60)
    try:
        recall.wait(30)
    except subprocess.TimeoutExpired:
        say("BAD quit takes over 30 s, killed at", round(time.time(), 1))
        recall.kill()
        recall.wait()
    say("  quit took", round(time.time() - began, 1), "s, code", recall.returncode, "|", said[:120].replace("\n", " "))


def kill_recall(why):
    say(f"ON PURPOSE kill {why} at {time.time():.1f} pid {recall.pid}")
    recall.kill()
    recall.wait()


def saved(start, end):
    said = command("debug", "saved", start, end, limit=90)
    try:
        return json.loads(said.splitlines()[-1])
    except (ValueError, IndexError):
        say("  can't read:", said[-200:])
        return {}


def spoken():
    rows = []
    for line in (OUT / "stage.log").read_text().splitlines():
        words = line.split()
        if words[:1] == ["SAID"] and words[4] == "true":
            rows.append((int(words[1]), float(words[2]), float(words[2]) + float(words[3])))
    return rows


def slides():
    return [(line.split()[1], float(line.split()[2])) for line in (OUT / "stage.log").read_text().splitlines() if line.startswith("SLIDE")]


def has(row, words):
    number, begin, end = row
    near = " ".join(text for a, b, text in words if a < end + 4 and b > begin - 4).lower()
    return sum(noun in near for noun in nouns(number)) >= 2


def collect(start):
    for key, rows in saved(start, time.time()).items():
        known = kept_so_far.setdefault(key, [])
        known.extend(row for row in rows if row not in known)


def sources():
    lines = [line.strip() for part in status().get("sources") or [] for line in part.splitlines()]
    return " | ".join(line[:150] for line in lines if line.startswith(("Audio:", "system audio", "Visual record:")) and "surveys" not in line)[:380]


def model():
    return "".join(" | " + line.strip()[:110] for part in status().get("sources") or [] for line in part.splitlines() if line.strip().startswith("Transcription:"))


def arrival(name, moment, limit=50):
    done = [row for row in spoken() if row[2] < moment - 0.3]
    if not done:
        return
    row, began = done[-1], time.time()
    while time.time() - began < limit:
        if has(row, saved(row[1] - 40, row[2] + 40).get("words", [])):
            return say(f"ARRIVAL {name}: the last whole sentence (it ended {moment - row[2]:.1f} s before) can be read {time.time() - moment:.1f} s after")
        time.sleep(2)
    say(f"ARRIVAL {name}: the last whole sentence (it ended {moment - row[2]:.1f} s before) can't be read after {limit} s")


def scene(name, kind, during, after=60):
    need = 110 + after
    if left() < need:
        return say("SKIPPED", name, "no time left")
    say(f"SCENE {name} at {time.time() - BEGAN:.0f} s, menu bar: {out(STAGE, 'menu', recall.pid, limit=15)[:160]}")
    collect(BEGAN)
    off = time.time()
    on = during() or time.time()
    scenes.append((name, kind, off, on))
    for wait in (6, 15, 25, 40, 55, after - 2) if PLAN in ("early", "loading") else (6, 25, after - 2):
        if wait > after - 2:
            continue
        time.sleep(max(0, wait - (time.time() - on)))
        say(f"   {time.time() - on:.0f} s after: {sources()}{model()}")


def pause(seconds):
    def run():
        began = time.time()
        say("  ", command("pause")[:100].replace("\n", " "))
        time.sleep(max(0, began + seconds - time.time()))
        now = time.time()
        command("resume")
        return now
    return run


def pause_often():
    for _ in range(6):
        command("pause")
        time.sleep(0.5)
        now = time.time()
        command("resume")
        time.sleep(1.5)
    return now


def lock():
    say("  ", command("debug", "simulate", "lock")[:150].replace("\n", " "))
    time.sleep(16)
    unlocked["lock (simulated)"] = time.time()
    say("  ", command("debug", "simulate", "unlock")[:150].replace("\n", " "))
    time.sleep(1)
    now = time.time()
    say("  Call Mode on again:", command("call-mode", "on")[:120].replace("\n", " "))
    return now


def restart():
    began = time.time()
    quit_recall("restart")
    time.sleep(3)
    now = time.time()
    open_recall("restart")
    threading.Thread(target=arrival, args=("quit and open", began), daemon=True).start()
    return now


def crash():
    began = time.time()
    kill_recall("crash")
    time.sleep(8)
    now = time.time()
    open_recall("after the crash")
    threading.Thread(target=arrival, args=("crash and open", began), daemon=True).start()
    return now


def swap():
    quit_recall("swap the app")
    out("/bin/mv", APP, OUT / "Old.app")
    out("/usr/bin/ditto", OUT / "Old.app", APP)
    now = time.time()
    open_recall("swapped")
    return now


def recorder_restart():
    found = out("/usr/bin/pgrep", "-x", "replayd").split()
    say(f"  ON PURPOSE macOS's recorder {found} ended at {time.time():.1f}")
    for pid in found:
        say("  ", out("/usr/bin/sudo", "-n", "/bin/kill", "-9", str(int(pid))) or "ended")


def sound_restart():
    found = out("/usr/bin/pgrep", "-x", "coreaudiod").split()
    say(f"  ON PURPOSE macOS's sound service {found} ended at {time.time():.1f}")
    for pid in found:
        say("  ", out("/usr/bin/sudo", "-n", "/bin/kill", "-9", str(int(pid))) or "ended")


def answers():
    while True:
        said = out(STAGE, "answer", limit=20)
        if said:
            say("  macOS asked:", said[:120])
        time.sleep(3)


def second_recorder():
    say("  second recorder:", out("/usr/sbin/screencapture", "-v", "-V", "20", OUT / "second.mov", limit=60)[-150:], (OUT / "second.mov").exists())


def busy():
    count = (os.cpu_count() or 4) * 3
    work = [subprocess.Popen(["/usr/bin/yes"], stdout=subprocess.DEVNULL) for _ in range(count)]
    time.sleep(45)
    for each in work:
        each.kill()
        each.wait()


def display():
    out("/usr/bin/pmset", "displaysleepnow")
    time.sleep(16)
    unlocked["display off 16 s"] = time.time()
    out("/usr/bin/caffeinate", "-u", "-t", "2")
    say("  ", out(STAGE, "access"))
    time.sleep(2)
    now = time.time()
    say("  Call Mode on again:", command("call-mode", "on")[:120].replace("\n", " "))
    return now


def full_disk():
    file = DATA.parent / "filler"
    free = lambda: os.statvfs(file.parent).f_bavail * os.statvfs(file.parent).f_frsize
    before = free()
    with open(file, "wb") as handle:
        total, size = 0, before
        while size > 1 << 16:
            try:
                fcntl.fcntl(handle, 42, struct.pack("=Iiqqq", 4, 3, 0, size, 0))
                total += size
                os.ftruncate(handle.fileno(), total)
                size = min(size, free())
            except OSError:
                size //= 2
        try:
            while True:
                handle.write(b"\0" * 65536)
                handle.flush()
        except OSError as error:
            pass
    say(f"  disk: {before / 1e6:.0f} MB free before, {free() / 1e6:.2f} MB free now, at {time.time():.1f}")
    for _ in range(5):
        time.sleep(7)
        say(f"  full: {free() / 1e6:.2f} MB free, state {status().get('state')}, app runs {recall.poll() is None}, menu bar: {out(STAGE, 'menu', recall.pid, limit=15)[:140]}")
    now = time.time()
    file.unlink(missing_ok=True)
    say(f"  freed: {free() / 1e6:.0f} MB")
    return now


PLANS = {
    "early": [("restart", "open", restart, 32), ("pause 8 s soon after the start", "pause", pause(8), 80), ("restart 2", "open", restart, 24), ("pause 8 s soon after the start 2", "pause", pause(8), 80), ("restart 3", "open", restart, 40), ("pause 3 s soon after the start", "pause", pause(3), 80), ("pause 8 s with the model loaded", "pause", pause(8), 70), ("last restart", "open", restart, 60)],
    "loading": [("pause 35 s soon after the first start", "pause", pause(35), 75), ("restart", "open", restart, 24), ("pause 8 s soon after the start", "pause", pause(8), 75), ("restart 2", "open", restart, 40), ("pause 35 s soon after the start", "pause", pause(35), 75), ("restart 3", "open", restart, 32), ("pause 3 s soon after the start", "pause", pause(3), 75), ("last restart", "open", restart, 60)],
    "stop": [("restart", "open", restart), ("pause 20 s", "pause", pause(20)), ("lock (simulated)", "lock", lock), ("pause 3 s", "pause", pause(3)), ("crash", "crash", crash), ("6 short pauses", "pause", pause_often), ("app swapped", "open", swap), ("pause 16 s", "pause", pause(16)), ("second crash", "crash", crash), ("second restart", "open", restart)],
    "mac": [("second recorder 20 s", "beside", second_recorder), ("busy Mac 45 s", "beside", busy), ("full disk 35 s", "mac", full_disk), ("second recorder again", "beside", second_recorder), ("display off 16 s", "mac", display)],
    "service": [("macOS's recorder restarted", "mac", recorder_restart), ("macOS's sound service restarted", "mac", sound_restart), ("macOS's recorder restarted again", "mac", recorder_restart), ("restart", "open", restart), ("macOS's sound service restarted again", "mac", sound_restart)],
}
if PLAN == "service" and os.environ.get("GITHUB_ACTIONS") != "true":
    stop("this plan is only for GitHub's Macs")


def judge(first):
    end = time.time()
    collect(BEGAN)
    found = {key: [row for row in rows if (row[1] if key in ("clips", "words", "video") else row[0] if key == "moments" else row) >= first - 5] for key, rows in kept_so_far.items()}
    words, bad = found.get("words", []), 0
    rows, shown, frames = spoken(), slides(), sorted(found.get("frames", []))
    seen = {page for _, text, _ in kept_so_far.get("moments", []) for page in re.findall(r"Slide (\d{4})", text)}
    texts = sorted(at for name, at in shown if name in seen)
    covered = lambda row: any(a <= row[1] + 0.5 and b >= row[2] - 0.5 for a, b in found.get("clips", []))
    good = {row[0]: has(row, words) or covered(row) for row in rows}
    base = [row for row in rows if first <= row[1] and row[2] < scenes[0][2] - (35 if scenes[0][1] in ("pause", "crash") else 2)]
    share = sum(good[row[0]] for row in base) / max(1, len(base))
    if not PUBLIC:
        say(f"BASE {share:.0%} of {len(base)} sentences, {len(found.get('clips', []))} clips, {len(words)} texts, {len(found.get('moments', []))} screen texts, {len(frames)} pictures, {len(found.get('video', []))} videos")
    silent = [each for each in scenes if each[1] == "lock" or (each[1] == "pause" and "short" not in each[0]) or "display" in each[0]]
    kept, unchecked = [], []
    for name, _, off, on in silent:
        on = unlocked.get(name, on)
        kept += [(name, "sentence", round(r[1] - off, 1)) for r in rows if r[1] >= off + 4 and r[2] <= on - 4 and has(r, words)]
        kept += [(name, "sound", round(a - off, 1), round(b - off, 1)) for a, b in found.get("clips", []) if min(b, on) - max(a, off) > 3]
        kept += [(name, "picture", round(at - off, 1)) for at in frames if off + 3 < at < on - 1]
        kept += [(name, "screen text", round(at - off, 1)) for at, _, _ in found.get("moments", []) if off + 3 < at < on - 1]
        inside = [(page, at) for (page, at), (_, gone) in zip(shown, shown[1:]) if at > off + 3 and gone < on - 1]
        kept += [(name, "page", round(at - off, 1)) for page, at in inside if page in seen]
        if len(inside) < 2:
            unchecked.append(name)
    if share < 0.9 or (PUBLIC and kept):
        say("RUN DOESN'T COUNT")
        if PUBLIC:
            return
    else:
        say("RUN COUNTS")
    say("SCREEN TEXT NOT CHECKED in:", unchecked or "nothing, all silences had two pages or more")
    if not PUBLIC:
        say("KEPT while it should be silent:", kept[:12] or "nothing")

    def wrong(number, name, text):
        nonlocal bad
        bad += 1
        say(f"BAD {number} {name}: {text}")

    for index, (name, kind, off, on) in enumerate(scenes):
        start = scenes[index - 1][3] + 12 if index else first
        until = scenes[index + 1][2] if index + 1 < len(scenes) else end - 45
        line = "".join(("+" if good[r[0]] else "-") if r[2] <= off or r[1] >= on else ("o" if good[r[0]] and not (PUBLIC and (name, kind, off, on) in silent) else ".") for r in rows if start <= r[1] and r[2] < until)
        before = [r for r in rows if start <= r[1] and r[2] <= off]
        lost = [off - r[2] for r in before if not good[r[0]]]
        after = [r for r in rows if r[1] >= on and r[2] < until]
        again = next((r[1] - on for r in after if good[r[0]]), None)
        gone = [r for r in after if not good[r[0]]]
        text = next((at - on for at in texts if on <= at < until), None)
        picture = next((at - on for at in frames if on <= at < until), None)
        last_picture = next((off - at for at in reversed(frames) if at <= off), None)
        show = lambda number: "never" if number is None else f"{number:.1f} s"
        say(f"RESULT {name} | off {on - off:.1f} s | {line} | lost before: {[round(x, 1) for x in lost]} s before the end | speech again after {show(again)}, {len(gone)} of {len(after)} later ones missing | screen text again after {show(text)} | last picture {show(last_picture)} before, next {show(picture)} after")
        for at, state, message in [m for m in menu if off - 1 <= m[0] < until][:7]:
            say(f"   status {at - off:+.1f} s: {state} {message}")
        limit = {"crash": 35, "pause": 999}.get(kind, 5)
        if any(x >= limit for x in lost):
            wrong(3 if kind == "crash" else 1, name, f"{sum(x >= limit for x in lost)} sentences lost that ended {limit} s or more before")
        wait = {"pause": 10, "lock": 10, "open": 20, "crash": 20}.get(kind, 30)
        if again is None or again > wait + 5:
            wrong(2 if kind in ("pause", "lock", "open", "crash") else 4, name, f"speech again after {show(again)}")
        near = 0 if index + 1 == len(scenes) else 35 if scenes[index + 1][1] in ("crash", "pause") else 5
        late = [r for r in gone if r[1] - on > wait + 5 and r[2] < until - near]
        if late:
            wrong(4, name, f"{len(late)} sentences missing later, {[round(r[1] - on) for r in late][:12]} s after")
        if kind == "beside" and (missing := [r for r in rows if off <= r[1] and r[2] <= on and not good[r[0]]]):
            wrong(5, name, f"{len(missing)} sentences missing meanwhile")
        if text is None or text > 15:
            wrong(7, name, f"screen text again after {show(text)}")
        if (index + 1 == len(scenes) or scenes[index + 1][1] not in ("crash", "pause")) and (picture is None or picture > 20):
            wrong(7, name, f"pictures again after {show(picture)}")
    states = [(at, state, menu[k + 1][0] if k + 1 < len(menu) else end) for k, (at, state, _) in enumerate(menu)]
    calm = lambda row: not any(off - {"pause": 75, "crash": 35}.get(kind, 5) <= row[2] and row[1] <= on + {"pause": 15, "lock": 15, "open": 25, "crash": 25}.get(kind, 0) for _, kind, off, on in scenes)
    run = []
    for row in [r for r in rows if first <= r[1] and r[2] < end - 50] + [None]:
        if row and not good[row[0]] and calm(row) and any(state == "recording" and a <= row[1] and row[2] <= b for a, state, b in states):
            run.append(row)
            continue
        if len(run) >= 3:
            wrong(6, "status", f"says recording from {run[0][1] - first:.0f} to {run[-1][2] - first:.0f} s, {len(run)} sentences in a row are missing")
        run = []
    if not PUBLIC:
        say("SOUND saved:", " ".join(f"{a - first:.0f}-{b - first:.0f}" for a, b in found.get("clips", []))[:900])
        say("PICTURE gaps over 10 s:", " ".join(f"{a - first:.0f}-{b - first:.0f}" for a, b in zip(frames, frames[1:]) if b - a > 10)[:500])
        say("SCREEN TEXT gaps over 15 s:", " ".join(f"{a - first:.0f}-{b - first:.0f}" for a, b in zip(texts, texts[1:]) if b - a > 15)[:500])
        say("SCENES at", " ".join(f"{name}:{off - first:.0f}-{on - first:.0f}" for name, _, off, on in scenes)[:600])
    say("BAD in all", bad)


def main():
    global DATA, ENV
    say(LIMITS)
    say("PLAN", PLAN)
    with ThreadPoolExecutor(1) as side:
        made = side.submit(voices)
        build()
        made.result()
    say(out(STAGE, "access"))
    if PLAN == "mac":
        mount = OUT / "disk"
        mount.mkdir()
        say(out("/usr/bin/hdiutil", "create", "-size", "40g", "-type", "SPARSE", "-fs", "APFS", "-volname", "Stage", OUT / "disk.sparseimage", limit=120)[-100:])
        say(out("/usr/bin/hdiutil", "attach", OUT / "disk.sparseimage", "-nobrowse", "-mountpoint", mount, limit=120)[-100:])
        if not os.path.ismount(mount):
            stop("no disk image")
        DATA = mount / "data"
        ENV["RECALL_DATA_DIR"] = str(DATA)
    DATA.mkdir(mode=0o700)
    (DATA / "lock-check.json").write_text(json.dumps({"build": out("/usr/sbin/sysctl", "-n", "kern.osversion"), "learnedAt": "2026-12-22T00:00:00Z"}))
    (DATA / "lock-check.json").chmod(0o600)
    awake = subprocess.Popen(["/usr/bin/caffeinate", "-di", "-w", str(os.getpid())])
    seconds = int(max(60, left() - 45))
    watcher = subprocess.Popen(["/bin/bash", str(HERE / "watch-recall.sh"), str(OUT / "watch"), str(seconds)], stdout=open(OUT / "watch.txt", "w"), stderr=subprocess.STDOUT, start_new_session=True)
    open_recall("first start")
    threading.Thread(target=watch_status, daemon=True).start()
    if os.environ.get("GITHUB_ACTIONS") == "true":
        threading.Thread(target=answers, daemon=True).start()
    time.sleep(8)
    for title in ("Start recording", "Done"):
        say("  press", title, out(STAGE, "press", recall.pid, title))
        time.sleep(3)
    say("  ", command("call-mode", "on")[:200].replace("\n", " "))
    began = time.time()
    say("  speech model:", command("transcribe", str(OUT / "voice/0.wav"), limit=300)[-160:].replace("\n", " "), round(time.time() - began), "s")
    for turn in range(30):
        if status().get("state") == "recording":
            break
        if turn == 10:
            say("  resume:", command("resume")[:120].replace("\n", " "))
        time.sleep(1)
    say("  state", status().get("state"), status().get("message"))
    for line in status().get("sources") or []:
        say("   ", line.replace("\n", " ")[:200])
    if status().get("state") != "recording":
        stop("Recall doesn't record")
    stage = subprocess.Popen([str(STAGE), "talk", str(OUT / "voice")], stdin=subprocess.DEVNULL, stdout=open(OUT / "stage.log", "w"), stderr=subprocess.STDOUT)
    time.sleep(10)
    first = time.time()
    time.sleep(50)
    for each in PLANS[PLAN]:
        scene(*each)
    say("  waiting for the last texts")
    time.sleep(45)
    for line in status().get("sources") or []:
        say("   ", line.replace("\n", " ")[:200])
    quit_recall("end")
    judge(first)
    stage.kill()
    log = (OUT / "app.log").read_text(errors="replace").strip()
    say("APP LOG", len(log) if PUBLIC else log[-300:].replace("\n", " | "), "characters" if PUBLIC else "")
    try:
        watcher.wait(max(5, left()))
    except subprocess.TimeoutExpired:
        os.killpg(watcher.pid, signal.SIGTERM)
        say("WATCHER cut off")
    watched = (OUT / "watch.txt").read_text(errors="replace")
    if PUBLIC:
        watched = "\n".join(line for line in watched.splitlines() if line.startswith(("REPORTS", "FREEZES", "WATCH")))
    say(watched[-9000:])
    awake.kill()
    say("INTERRUPT FINISHED")


main()
