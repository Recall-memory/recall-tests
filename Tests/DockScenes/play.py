#!/usr/bin/python3
"""Opens and closes apps on a throwaway cloud Mac and counts what macOS says about its displays. With an app zip, also what a made-up history saved."""
import json, os, pathlib, plistlib, shutil, subprocess, sys, threading, time


def answer_of(*command):
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=30).stdout.strip()
    except subprocess.TimeoutExpired:
        return ""


if os.environ.get("GITHUB_ACTIONS") != "true" or answer_of("/usr/sbin/sysctl", "-n", "kern.hv_vmm_present") != "1":
    sys.exit("Only for a throwaway cloud Mac: it changes the Dock and the displays.")

HERE = pathlib.Path(__file__).resolve().parent
WORK = pathlib.Path("/private/tmp/dockscenes")
OUT = pathlib.Path(os.environ["RUNNER_TEMP"]) / "sealed"
TOOL, DISPLAY = WORK / "notices", WORK / "display"
PART = sys.argv[1]
ZIP = pathlib.Path(sys.argv[2]).resolve() if PART == "record" else None
APP = WORK / "app/Recall.app/Contents/MacOS"
APPS = {"TextEdit": "com.apple.TextEdit", "Calculator": "com.apple.calculator", "Dictionary": "com.apple.Dictionary", "Chess": "com.apple.Chess"}
OTHERS = ["Font Book", "Stickies", "Reminders", "Contacts", "Calendar", "Notes", "Maps", "Photos", "Books", "Clock", "Weather", "Freeform", "Preview", "Home", "News", "Stocks"]
lines, played = [], 0


def note(what, **more):
    lines.append(json.dumps({"what": what, "at": time.time(), **more}))


def quietly(*command, limit=60):
    try:
        return subprocess.run([str(word) for word in command], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=limit).returncode
    except subprocess.TimeoutExpired:
        note("no answer", command=str(command[0]))
        return None


def tool(*words):
    return answer_of(str(TOOL), *map(str, words))


def bundle(name):
    contents = WORK / f"{name}.app/Contents"
    (contents / "MacOS").mkdir(parents=True)
    shutil.copy2(TOOL, contents / "MacOS" / name)
    with open(contents / "Info.plist", "wb") as file:
        plistlib.dump({"CFBundleIdentifier": f"test.example.{name.lower()}", "CFBundleName": name, "CFBundleExecutable": name, "CFBundlePackageType": "APPL", "LSUIElement": True}, file)
    quietly("/usr/bin/codesign", "--force", "--sign", "-", WORK / f"{name}.app")


def place(name):
    return next((path for path in (f"/System/Applications/{name}.app", f"/System/Applications/Utilities/{name}.app") if os.path.isdir(path)), None)


def dock(names, tiles, recents, hidden=False, side="bottom"):
    items = [f"<dict><key>tile-data</key><dict><key>file-data</key><dict><key>_CFURLString</key><string>file://{path.replace(' ', '%20')}/</string><key>_CFURLStringType</key><integer>15</integer></dict></dict><key>tile-type</key><string>file-tile</string></dict>" for path in map(place, names) if path]
    quietly("/usr/bin/defaults", "write", "com.apple.dock", "persistent-apps", "-array", *items)
    quietly("/usr/bin/defaults", "write", "com.apple.dock", "recent-apps", "-array")
    quietly("/usr/bin/defaults", "write", "com.apple.dock", "tilesize", "-int", tiles)
    for key, value in (("show-recents", recents), ("autohide", hidden)):
        quietly("/usr/bin/defaults", "write", "com.apple.dock", key, "-bool", "true" if value else "false")
    quietly("/usr/bin/defaults", "write", "com.apple.dock", "orientation", side)
    quietly("/usr/bin/killall", "Dock")
    time.sleep(12)
    return len(items)


DOCKS = {
    "as it is": None,
    "full, app not in it": lambda: dock(OTHERS, 128, False),
    "full, app in it": lambda: dock(OTHERS[:12] + list(APPS), 128, False),
    "full, with recent apps": lambda: dock(OTHERS, 128, True),
    "room, app not in it": lambda: dock(OTHERS[:5], 32, False),
    "hidden": lambda: dock(OTHERS, 128, False, hidden=True),
    "left": lambda: dock(OTHERS, 128, False, side="left"),
}


def cycles(name, count, rest):
    print("DOCK", list(DOCKS).index(name) + 1, flush=True)
    note("dock", name=name, items=DOCKS[name]() if DOCKS[name] else None)
    time.sleep(3)
    for number in range(count):
        app = list(APPS)[number % len(APPS)]
        note("opens", dock=name, app=app, number=number)
        more = [WORK / "note.txt"] if app == "TextEdit" else []
        code = quietly("/usr/bin/open", "-a", app, *more)
        time.sleep(rest)
        there = quietly("/usr/bin/pgrep", "-x", app) == 0
        note("closes", dock=name, app=app, number=number, opened=code, there=there, said=tool("quit", APPS[app]))
        time.sleep(rest)
        if quietly("/usr/bin/pgrep", "-x", app) == 0:
            quietly("/usr/bin/killall", "-KILL", app)
            note("killed", app=app)
            time.sleep(rest)


def with_log(name, *command, wait=True):
    file = open(WORK / f"{name}.log", "a")
    process = subprocess.Popen([str(word) for word in command], stdin=subprocess.DEVNULL, stdout=file, stderr=subprocess.STDOUT)
    if wait:
        try:
            process.wait(120)
        except subprocess.TimeoutExpired:
            process.kill()
            note("no answer", command=name)
    return process


def scene(name, **more):
    global played
    played += 1
    print("SCENE", played, flush=True)
    note("scene", name=name, **more)


def docks():
    note("calm begins")
    time.sleep(60)
    note("calm ends")
    for name in DOCKS:
        cycles(name, 6, 5)


def extra():
    for _ in range(2):
        scene("second display")
        with_log("steps", DISPLAY, "extra")


def blink():
    for wait in (1000, 300, 100, 20, 0):
        for _ in range(4):
            scene("comes and goes", wait=wait)
            with_log("steps", DISPLAY, "blink", wait)


def other_size():
    for _ in range(3):
        scene("another size")
        with_log("steps", DISPLAY, "mode")


def back():
    quietly("/usr/bin/open", "-g", WORK / "Other.app")
    for wait in (1000, 200, 50, 0):
        for _ in range(3):
            scene("goes and comes back", wait=wait)
            steps = with_log("steps", DISPLAY, "back", wait, wait=False)
            time.sleep(5)
            with_log("streams", TOOL, "streams", 22, 16)
            try:
                steps.wait(40)
            except subprocess.TimeoutExpired:
                steps.kill()


class Recall:
    def __init__(self):
        self.data = WORK / "history"
        self.data.mkdir(mode=0o700)
        self.env = dict(os.environ, RECALL_DATA_DIR=str(self.data), RECALL_MODELS_DIR=str(WORK / "models"), RECALL_KEYCHAIN_SERVICE="crashtest.dock", RECALL_TEST_HOOKS="1", RECALL_VIDEO_SEGMENT_SECONDS="60")
        config = self.data / "config.json"
        config.write_text(json.dumps({"visualRecord": {"maxFramesPerSecond": 1}}))
        config.chmod(0o600)
        self.open()
        for title in ("Start recording", "Done"):
            for _ in range(25):
                if tool("press", self.process.pid, title) == "PRESS 0":
                    break
                time.sleep(2)
            time.sleep(3)
        subprocess.run([str(APP / "recall"), "quit"], env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
        self.process.wait(60)
        self.open()
        self.said, self.ends = "", False
        threading.Thread(target=self.listen, daemon=True).start()

    def open(self):
        with open(WORK / "app.log", "a") as out:
            self.process = subprocess.Popen([str(APP / "RecallApp")], env=self.env, stdin=subprocess.DEVNULL, stdout=out, stderr=out)
        time.sleep(10)

    def listen(self):
        while not self.ends:
            try:
                state = json.loads((self.data / "app-status.json").read_text())
                line = next((line for line in state.get("sources") or [] if line.startswith("Visual record")), "nothing")
            except (OSError, ValueError):
                line = self.said
            if line != self.said:
                self.said = line
                note("video says", line=line[:160])
            time.sleep(0.2)

    def saved(self, since):
        done = subprocess.run([str(APP / "recall"), "debug", "saved-times", str(since), str(time.time())], env=self.env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300)
        rows = [line.split() for line in done.stdout.splitlines()]
        if done.returncode or rows[-1:] != [["ALL"]]:
            note("reader failed", code=done.returncode)
        return {"pictures": [float(row[1]) for row in rows if row[0] == "PICTURE"], "videos": [[float(row[1]), float(row[2])] for row in rows if row[0] == "VIDEO"]}


def record():
    quietly("/usr/bin/open", "-g", WORK / "Clock.app")
    time.sleep(3)
    began = time.time()
    recall = Recall()
    moving = threading.Event()

    def move():
        step = 0
        while not moving.wait(2):
            step = (step + 7) % 200
            tool("nudge", step)

    threading.Thread(target=move, daemon=True).start()
    for _ in range(60):
        if "kept" in recall.said:
            break
        time.sleep(1)
    note("video started", line=recall.said[:160])
    time.sleep(15)
    note("calm begins")
    time.sleep(60)
    note("calm ends")
    cycles("as it is", 10, 12)
    cycles("full, with recent apps", 10, 12)
    for name in ("full, app not in it", "full, app in it", "room, app not in it", "hidden"):
        cycles(name, 4, 12)
    note("calm begins")
    time.sleep(60)
    note("calm ends")
    subprocess.run([str(APP / "recall"), "quit"], env=recall.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
    try:
        recall.process.wait(60)
    except subprocess.TimeoutExpired:
        note("the app stays")
        recall.process.kill()
    recall.ends = True
    moving.set()
    note("saved", **recall.saved(began))


def prepare():
    if WORK.exists():
        shutil.rmtree(WORK)
    WORK.mkdir()
    subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-O", str(HERE / "notices.swift"), "-o", str(TOOL)], check=True, timeout=300)
    subprocess.run(["/usr/bin/xcrun", "clang", "-fobjc-arc", "-framework", "Cocoa", str(HERE / "display.m"), "-o", str(DISPLAY)], check=True, timeout=300)
    bundle("Clock")
    bundle("Other")
    (WORK / "note.txt").write_text("made-up words about gardens\n")
    if ZIP:
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(ZIP), str(WORK / "app")], check=True, timeout=300)
        built = (WORK / "app/commit.txt").read_text().strip()
        if built != os.environ["APP_COMMIT"]:
            sys.exit("This app is from another commit.")
    note("mac", system=answer_of("/usr/bin/sw_vers", "-productVersion"), processors=answer_of("/usr/sbin/sysctl", "-n", "hw.ncpu"), dock=answer_of("/usr/bin/defaults", "read", "com.apple.dock"))


def seal():
    for log in ("watch", "steps", "streams"):
        file = WORK / f"{log}.log"
        if file.exists():
            lines.append(f"LOG {log}")
            lines.append(file.read_text(errors="replace"))
    packed, half = WORK / "result.txt", WORK / "result.sealed"
    packed.write_text("\n".join(lines) + "\n")
    subprocess.run(["/usr/bin/openssl", "smime", "-encrypt", "-binary", "-aes256", "-outform", "DER", "-in", str(packed), "-out", str(half), str(HERE / "lock.pem")], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60, check=True)
    OUT.mkdir(parents=True, exist_ok=True)
    shutil.move(str(half), str(OUT / "result.sealed"))


prepare()
watch = with_log("watch", TOOL, "watch", wait=False)
done = False
try:
    time.sleep(5)
    {"record": record, "docks": docks, "extra": extra, "blink": blink, "back": back, "size": other_size}[PART]()
    done = True
except Exception as error:
    note("failed", kind=type(error).__name__, line=error.__traceback__.tb_lineno)
finally:
    watch.kill()
    seal()
print("FINISHED" if done else "STOPPED EARLY", flush=True)
sys.exit(0 if done else 1)
