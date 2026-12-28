import json, os, pathlib, plistlib, shutil, subprocess, sys, time, uuid

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from aiapp import FOLDER, fresh, tell
from ticket import drive

HOME = pathlib.Path.home()
HISTORY = HOME / "Library/Application Support/Recall"
SHOP = pathlib.Path("/private/tmp/garden")
DISK = pathlib.Path("/Volumes/Garden")
LOOK = pathlib.Path("/private/tmp/board-look.txt")
FOLDERS = {"downloads": HOME / "Downloads", "desktop": HOME / "Desktop", "documents": HOME / "Documents", "disk": DISK}
result = open(FOLDER / "result.txt", "w", buffering=1)
notes = 0


def note(text):
    result.write(f"{time.strftime('%H:%M:%S', time.gmtime())} {text}\n")


def run(*words, limit=60):
    done = subprocess.run([str(word) for word in words], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit)
    return done.returncode, (done.stdout + done.stderr).strip()


def make(name, number):
    app = SHOP / f"Board {name}.app"
    (app / "Contents/MacOS").mkdir(parents=True)
    (app / "Contents/Frameworks").mkdir()
    (app / "Contents/Resources").mkdir()
    (app / "Contents/Resources/Readme.txt").write_text("A made-up app.\n")
    shutil.copy(SHOP / "board", app / "Contents/MacOS/board")
    fields = {"CFBundleIdentifier": f"example.garden.{name}", "CFBundleName": f"Board {name}", "CFBundleExecutable": "board", "CFBundlePackageType": "APPL", "CFBundleVersion": "1", "CFBundleShortVersionString": "1", "LSMinimumSystemVersion": "14.0", "BoardText": f"The {name} garden board is number {number}."}
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(fields))
    code, text = run("/usr/bin/codesign", "-f", "-s", "-", app)
    if code:
        raise RuntimeError(f"codesign {text}")
    return app


def step(mode, name, seconds=0, limit=120):
    os.environ["WATCH_NAME"], os.environ["WATCH_SECONDS"] = name, str(seconds)
    part = drive(mode, limit)
    lines = [line.split("\t", 1)[1] for line in part.splitlines() if line.startswith("LOG\t") and line.split("\t", 1)[1].split(" ")[0] in ("WATCHED", "ANSWERED", "REOPENED")]
    for line in lines:
        note(f"  {name}: {line}")
    return lines[-1] if lines else ""


def state():
    try:
        status = json.loads((HISTORY / "app-status.json").read_text())
    except (OSError, ValueError) as error:
        return type(error).__name__
    return f"state {status.get('state')}, last capture {status.get('lastCaptureAt')}, {[line for line in status.get('sources', []) if line.startswith(('Screen text', 'Visual record', '  frames'))]}"


def recorded(name, limit=40):
    global notes
    notes += 1
    number = str(7100 + notes * 7)
    file = HOME / "Documents" / f"Kettle{notes}.txt"
    file.write_text(f"The copper kettle code is {number}.\n")
    began = time.time()
    run("/usr/bin/open", "-a", "TextEdit", file)
    while time.time() - began < limit:
        time.sleep(4)
        if f"code is {number}" in fresh("search", q=number).replace("*", ""):
            note(f"  {name}: a new page was saved and found after {time.time() - began:.0f} s; {state()}")
            return True
    note(f"  {name}: a new page was NOT found within {limit} s; {state()}")
    return False


def close(name):
    run("/usr/bin/pkill", "-f", f"Board {name}.app/Contents/MacOS/board")
    time.sleep(2)


def opened(name, app, number, seconds=35, hold=False):
    began = time.time()
    code, text = run("/usr/bin/open", app)
    saw = step("watch-ask", name, seconds, seconds + 40)
    _, where = run("/bin/ps", "-axo", "pid=,command=")
    here = [line.strip() for line in where.splitlines() if f"Board {name}.app/Contents/MacOS/board" in line]
    asked = "question" in saw
    note(f"  {name}: open {code} {text}, running as {here}, {time.time() - began:.0f} s in all; {state()}")
    goes_on = None
    if asked and hold:
        goes_on = recorded(f"{name}, while the question is open", 30)
    answered = step("answer-no", name) if asked else ""
    return asked, saw, answered, goes_on


def text_of(name, number):
    found = False
    for _ in range(4):
        found = str(number) in fresh("search", q=f"{name} garden board")
        if found:
            break
        time.sleep(4)
    return found


def rows(name):
    for file in (HOME / "Library/Application Support/com.apple.TCC/TCC.db", "/Library/Application Support/com.apple.TCC/TCC.db"):
        _, text = run("/usr/bin/sudo", "-n", "/usr/bin/sqlite3", file, "SELECT service, client, auth_value, auth_reason FROM access WHERE client LIKE '%recall%' OR client LIKE 'example.%';")
        note(f"  {name}, permissions: {text.replace(chr(10), ' ; ')}")


def main():
    (FOLDER / "pics").mkdir(exist_ok=True)
    SHOP.mkdir()
    code, text = run("/usr/bin/swiftc", "-swift-version", "5", "-O", HERE / "board.swift", "-o", SHOP / "board", limit=180)
    if code:
        raise RuntimeError(f"swiftc {text[:400]}")
    code, text = run("/usr/bin/hdiutil", "create", "-size", "40m", "-fs", "HFS+", "-volname", "Garden", SHOP / "garden.dmg", limit=120)
    run("/usr/bin/hdiutil", "attach", SHOP / "garden.dmg", limit=120)
    note(f"disk image there: {DISK.exists()}")
    FOLDERS["downloads"].mkdir(exist_ok=True)
    look, seen = make("look", 6100), {}
    for name, folder in FOLDERS.items():
        LOOK.unlink(missing_ok=True)
        run("/usr/bin/open", "-n", look, "--args", folder)
        saw = step("watch-ask", f"look-{name}", 12)
        if "question" in saw:
            step("answer-no", f"look-{name}")
            time.sleep(1)
        seen[name] = "question" in saw
        note(f"CONTROL {name}: question {seen[name]}, result {LOOK.read_text().strip() if LOOK.exists() else 'none'}")
        run("/usr/bin/pkill", "-f", "Board look.app/Contents/MacOS/board")
    tell("NOTE", "step 1 done")
    drive("way-ready", 420)
    recorded("before any board")
    tell("NOTE", "step 2 done")
    findings = {}
    app = pathlib.Path("/Applications/Board applications.app")
    shutil.copytree(make("applications", 6101), app)
    findings["applications"] = opened("applications", app, 6101)
    note(f"PLACE applications: question {findings['applications'][0]}, its text was saved {text_of('applications', 6101)}")
    close("applications")
    tell("NOTE", "step 3 done")
    marked = FOLDERS["downloads"] / "Board marked.app"
    shutil.copytree(make("marked", 6102), marked)
    run("/usr/bin/xattr", "-w", "com.apple.quarantine", f"01c3;{int(time.time()):x};Safari;{uuid.uuid4()}", marked)
    asked, saw, answered, _ = opened("marked", marked, 6102)
    note(f"PLACE downloads, marked as downloaded: question {asked}, its text was saved {text_of('marked', 6102)}, {saw} {answered}")
    close("marked")
    if asked:
        run("/usr/bin/tccutil", "reset", "SystemPolicyDownloadsFolder", "io.github.harsha0912.recall")
        step("reopen", "after-marked")
    tell("NOTE", "step 4 done")
    held = False
    for index, (name, folder) in enumerate(FOLDERS.items()):
        number = 6110 + index
        app = folder / f"Board {name}.app"
        shutil.copytree(make(name, number), app)
        asked, saw, answered, goes_on = opened(name, app, number, hold=not held)
        held = held or asked
        after = recorded(f"{name}, afterwards")
        findings[name] = (asked, saw, answered, goes_on)
        note(f"PLACE {name}: question {asked}, control {seen[name]}, recording while open {goes_on}, recording afterwards {after}, its text was saved {text_of(name, number)}")
        close(name)
        if asked:
            again = opened(name, app, number, 25)
            note(f"PLACE {name}, opened again: question {again[0]}")
            close(name)
        tell("NOTE", f"step {5 + index} done")
    rows("before opening Recall again")
    step("reopen", "again")
    for name in [name for name in FOLDERS if findings[name][0]] or ["downloads"]:
        again = opened(name, FOLDERS[name] / f"Board {name}.app", 0, 25)
        note(f"PLACE {name}, after Recall was opened again: question {again[0]}")
        close(name)
    note(f"END recording {recorded('at the end')}")
    rows("at the end")
    tell("NOTE", "step 9 done")
    try:
        _, text = run("/usr/bin/sudo", "-n", "/usr/bin/log", "show", "--last", "18m", "--info", "--style", "compact", "--predicate", "process == 'tccd' AND eventMessage CONTAINS 'SystemPolicy'", limit=100)
        (FOLDER / "tcc.txt").write_text(text)
        note(f"tcc lines {len(text.splitlines())}")
    except subprocess.TimeoutExpired:
        note("the system log took too long")
    tell("COMPLETE", "all steps ran")


try:
    main()
except BaseException as error:
    note(f"STOPPED {type(error).__name__} {error}")
    tell("NOTE", "stopped early")
    sys.exit(3)
