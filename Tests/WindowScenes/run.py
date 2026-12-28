#!/usr/bin/python3
"""Plays the same scenes with every window saved and with single windows left out, and counts the saved pictures. Only made-up pages on a throwaway cloud Mac."""
import collections, datetime, http.server, json, os, pathlib, plistlib, re, select, shutil, signal, subprocess, sys, threading, time, traceback, urllib.parse


def answer_of(*command):
    return subprocess.run(command, capture_output=True, text=True).stdout.strip()


if os.environ.get("GITHUB_ACTIONS") != "true" or answer_of("/usr/sbin/sysctl", "-n", "kern.hv_vmm_present") != "1":
    sys.exit("Only for a throwaway cloud Mac.")

HERE = pathlib.Path(__file__).resolve().parent
ZIP, MODES = pathlib.Path(sys.argv[1]).resolve(), sys.argv[2:]
WORK, OUT = pathlib.Path("/private/tmp/recallcrash"), pathlib.Path(os.environ["RUNNER_TEMP"]) / "sealed"
HIDDEN = WORK / "hidden"
APP = WORK / "app/build/Recall.app/Contents/MacOS"
READER, COMMIT = pathlib.Path(os.environ["KEPT_READER"]), os.environ["APP_COMMIT"]
HANDS = WORK / "hands"
SHELL, LEFT_OUT = "com.apple.Terminal", "test.example.leftout"
BROWSERS = {"safari": ("Safari", "com.apple.Safari"), "chrome": ("Google Chrome", "com.google.Chrome")}
CHROME = pathlib.Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
LEAST, LONGEST, WARM = 80, 3.0, 10
MODE_LIMIT = 1500
SCENES = [("tabs.safari", 120), ("title.dots", 60), ("tabs.chrome", 120)]
os.environ["RECALL_CLOUD_JOB"] = "1"
checks, without, asked, drawn, ways = [], [], collections.Counter(), {}, {}


def say(*words):
    print(*words, flush=True)


def check(name, passed, detail=""):
    checks.append(bool(passed))
    say("PASS" if passed else "FAIL", name, detail)
    return passed


def no_result(mode, scene, why):
    without.append(f"{mode} {scene}")
    say("NO RESULT", mode, scene, why)


def run(*command, env=None, limit=60):
    try:
        done = subprocess.run([str(word) for word in command], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit)
        return done.returncode, (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return None, f"no answer in {limit} s"


def quietly(*command, limit=30):
    try:
        subprocess.run([str(word) for word in command], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=limit)
    except subprocess.TimeoutExpired:
        say("  NO ANSWER", pathlib.Path(str(command[0])).name, f"in {limit} s")


def close(name):
    quietly("/usr/bin/killall", "-KILL", name)


def hide(mode, name, text):
    (HIDDEN / mode).mkdir(parents=True, exist_ok=True)
    (HIDDEN / mode / name).write_text(text + "\n")


def seal(mode):
    packed, half = WORK / f"{mode}.tar", WORK / f"{mode}.sealed"
    try:
        subprocess.run(["/usr/bin/tar", "-C", str(HIDDEN / mode), "-cf", str(packed), "."], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
        subprocess.run(["/usr/bin/openssl", "smime", "-encrypt", "-binary", "-aes256", "-outform", "DER", "-in", str(packed), "-out", str(half), str(HERE / "lock.pem")], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
        OUT.mkdir(parents=True, exist_ok=True)
        shutil.move(str(half), str(OUT / f"{mode}.sealed"))
        say("SEALED", mode)
    except Exception as error:
        say("NOT SEALED, so none of it is uploaded:", mode, type(error).__name__)


class Hands:
    def __init__(self):
        self.answers = collections.Counter()
        self.start()

    def start(self):
        self.process = subprocess.Popen([str(HANDS), "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)

    def __call__(self, line):
        self.process.stdin.write(line + "\n")
        self.process.stdin.flush()
        word = line.split()[0]
        if not select.select([self.process.stdout], [], [], 12)[0]:
            say("  NO ANSWER in 12 s to", word)
            self.answers["none"] += 1
            self.process.kill()
            self.process.wait()
            self.start()
            return "0" if word in ("count", "shows") else "late"
        answer = self.process.stdout.readline().strip()
        if line.startswith("focus"):
            self.answers[answer] += 1
        return answer


class Pages(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = urllib.parse.urlparse(self.path).path.strip("/") or "start"
        if name.startswith("drawn/"):
            drawn.setdefault(name[6:], time.time())
            self.send_response(204)
            self.end_headers()
            return
        asked[name] += 1
        lines = "".join(f"<p>Paragraph {i} of {name} about gardens, budgets and travel plans.</p>" for i in range(60))
        told = f"<script>addEventListener('load',()=>requestAnimationFrame(()=>requestAnimationFrame(()=>fetch('/drawn/{name}'))))</script>"
        tips = "".join(f"<button title='Tip {i} for {name}' style='margin:12px;padding:14px'>Button {i}</button>" for i in range(12))
        body = f"<!doctype html><meta charset=utf-8><title>Page {name}</title><style>body{{font:16px system-ui;margin:2em}}</style><h1>{name}</h1>{tips}{lines}{told}".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def prepare():
    if WORK.exists():
        shutil.rmtree(WORK)
    WORK.mkdir(parents=True)
    subprocess.run(["/usr/bin/ditto", "-x", "-k", str(ZIP), str(WORK)], check=True)
    built = (WORK / "commit.txt").read_text().strip()
    say("APP", built, "MACOS", answer_of("/usr/bin/sw_vers", "-productVersion"), "CPUS", answer_of("/usr/sbin/sysctl", "-n", "hw.ncpu"))
    if built != COMMIT:
        sys.exit("This app is from another commit.")
    subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-O", str(HERE / "hands.swift"), "-o", str(HANDS)], check=True)
    for name in ("Clock", "Shown", "Leftout", "Twin"):
        quietly("/usr/bin/defaults", "write", f"test.example.{name.lower()}", "ApplePersistenceIgnoreState", "-bool", "true")
        folder = WORK / f"{name}.app/Contents"
        (folder / "MacOS").mkdir(parents=True)
        shutil.copy2(HANDS, folder / "MacOS" / name)
        with open(folder / "Info.plist", "wb") as file:
            plistlib.dump({"CFBundleIdentifier": f"test.example.{name.lower()}", "CFBundleName": name, "CFBundleExecutable": name, "CFBundlePackageType": "APPL"}, file)
        quietly("/usr/bin/codesign", "--force", "--sign", "-", WORK / f"{name}.app")
    for one in ("com.apple.Terminal", "com.apple.TextEdit", "com.apple.Safari"):
        quietly("/usr/bin/defaults", "write", one, "NSQuitAlwaysKeepsWindows", "-bool", "false")


class Recall:
    def __init__(self, mode):
        self.mode, self.data = mode, WORK / mode / "data"
        self.data.mkdir(parents=True, mode=0o700)
        self.env = dict(os.environ, RECALL_DATA_DIR=str(self.data), RECALL_MODELS_DIR=str(WORK / "models"), RECALL_KEYCHAIN_SERVICE=f"crashtest.scenes.{mode}", RECALL_TEST_HOOKS="1", RECALL_VIDEO_SEGMENT_SECONDS="60")
        config = self.data / "config.json"
        config.write_text(json.dumps({"excludedBundleIDs": [LEFT_OUT], "visualRecord": {"maxFramesPerSecond": 1}}))
        config.chmod(0o600)
        self.log = WORK / mode / "app.log"
        self.open()
        for title in ("Start recording", "Done"):
            for _ in range(25):
                said = run(HANDS, "press", self.process.pid, title)[1]
                if said.endswith(" 0"):
                    break
                time.sleep(2)
            say(" ", said)
            time.sleep(3)
        self.quit()
        if mode == "on":
            self.save_every_window()
        self.open()

    def open(self):
        with open(self.log, "a") as out:
            self.process = subprocess.Popen([str(APP / "RecallApp")], env=self.env, stdin=subprocess.DEVNULL, stdout=out, stderr=out)
        time.sleep(10)

    def save_every_window(self):
        file = self.data / "control.json"
        state = json.loads(file.read_text())
        state["visualTrial"] = {**(state.get("visualTrial") or {}), "saveEveryWindow": True}
        for target, content in ((self.data / "record-choice.json", {"choice": "everyWindow"}), (file, state)):
            part = target.with_suffix(".part")
            part.write_text(json.dumps(content))
            part.chmod(0o600)
            part.replace(target)

    def saves_every_window(self):
        try:
            state = json.loads((self.data / "control.json").read_text())
            return (state.get("visualTrial") or {}).get("saveEveryWindow") is True
        except (OSError, ValueError, AttributeError):
            return None

    def video(self):
        try:
            state = json.loads((self.data / "app-status.json").read_text())
        except (OSError, ValueError):
            return "no status"
        lines = [line.replace("\n", " ")[:260] for line in state.get("sources") or []]
        return next((line for line in lines if line.startswith("Visual record")), "Visual record: nothing said")

    def wait_until_filming(self, limit=90):
        began = time.time()
        while time.time() - began < limit and self.process.poll() is None:
            kept = re.search(r"recording.* (\d+) frames? kept", self.video())
            if kept and int(kept[1]) > 0:
                return True
            time.sleep(1)
        return False

    def quit(self):
        say("  AT THE END", self.video())
        run(APP / "recall", "quit", env=self.env)
        try:
            self.process.wait(45)
        except subprocess.TimeoutExpired:
            say("  did not quit in 45 s")
            self.process.kill()
            self.process.wait()

    def pictures(self, since, until, title):
        folder = HIDDEN / self.mode / "kept"
        folder.mkdir(parents=True, exist_ok=True)
        code, text = run(READER, "debug", "kept-pictures", since, until, folder, area(30), area(330), "--title-from", title[0], "--title-to", title[1], env=self.env, limit=1200)
        hide(self.mode, "reader.txt", text)
        found, all_of_them = [], None
        for line in text.splitlines():
            words = line.split()
            if words[:1] == ["SEEN"] and len(words) == 8:
                found.append({"at": float(words[2]), "kind": words[3], "way": words[4], "left": float(words[5]), "shown": float(words[6]), "anywhere": float(words[7])})
            elif words[:1] == ["ALL"]:
                all_of_them = int(words[1])
        say("  reader:", code, all_of_them, len(found))
        if code != 0 or all_of_them != len(found):
            return None
        return found


def screen_size():
    size = run(HANDS, "access")[1].split("screens ")[-1].split()[0]
    return tuple(int(part) for part in size.split("x"))


def area(x):
    width, height = screen_size()
    return ",".join(f"{part:.5f}" for part in ((x + 12) / width, (height - 110 - 160 + 12) / height, (240 - 24) / width, (160 - 24) / height))


class Browser:
    def __init__(self, name):
        self.name, (self.app, self.id), self.folder = name, BROWSERS[name], None

    def open(self, path):
        if self.name == "safari":
            quietly("/usr/bin/open", "-a", "Safari", BASE + path)
            return
        self.folder = self.folder or WORK / f"chrome-{time.time():.0f}"
        subprocess.Popen([str(CHROME), f"--user-data-dir={self.folder}", "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", BASE + path], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)

    def start(self, hands, page):
        self.close()
        self.folder = None
        self.open("/" + page)
        self.wait_for(page, 40)
        front = hands("focus " + self.id)
        hands("click 500 450")
        return page in drawn and front == "ok"

    def wait_for(self, page, limit):
        began = time.time()
        while page not in drawn and time.time() - began < limit:
            time.sleep(0.2)
        return page in drawn

    def new_tab(self, hands, page, way):
        hands("focus " + self.id)
        if way == "opened":
            self.open("/" + page)
            return
        hands("key 17 cmd")
        time.sleep(1)
        hands(f"type {BASE}/{page}")
        hands("key 36")

    def close(self):
        close(self.app)
        time.sleep(2)


def way_to_open(name):
    hands, browser = Hands(), Browser(name)
    try:
        started = browser.start(hands, f"{name}first")
        for way in ("typed", "opened"):
            for turn in range(2):
                page = f"{name}{way}{turn}"
                if started:
                    browser.new_tab(hands, page, way)
                if started and browser.wait_for(page, 10):
                    return way
        say("  ", name, "started", started, "asked", {page: count for page, count in asked.items() if page.startswith(name)})
        return None
    except (OSError, ValueError) as error:
        say("  ", name, type(error).__name__)
        return None
    finally:
        hands.process.kill()
        browser.close()


def too_long(*_):
    raise TimeoutError("this mode took too long")


def terminal(kind):
    close("Terminal")
    time.sleep(1)
    script = WORK / f"{kind}.command"
    title = lambda text: f"printf '\\033]0;%s\\007' \"{text}\""
    change = "S=('' . .. ...); " + title("Thinking${S[$((i % 4))]}")
    script.write_text(f"#!/bin/bash\ni=0\nwhile true; do\n  {change}\n  [ $((i % 20)) != 0 ] || echo \"step $((i / 20)) {kind} compiled another file\"\n  i=$((i + 1))\n  sleep 0.1\ndone\n")
    script.chmod(0o755)
    quietly("/usr/bin/open", "-F", "-a", "Terminal", script)
    time.sleep(1.5)


class Scene:
    def __init__(self, name, seconds):
        self.name, self.seconds, self.titles, self.pages = name, seconds, [], []
        self.kind, _, self.way = name.partition(".")

    def left(self):
        return self.end - time.time()

    def rest(self, seconds):
        time.sleep(max(0, min(seconds, self.left())))

    def play(self, hands):
        quietly("/usr/bin/open", "-g", WORK / "Leftout.app")
        say("  PLAYS", self.name)
        if self.kind == "title":
            terminal(self.way)
            hands("focus " + SHELL)
        else:
            self.browser = Browser(self.way)
            self.started = self.browser.start(hands, f"{self.way}start")
        keep_moving(hands, WARM)
        self.patches = [hands("shows Leftout"), hands("shows Shown")]
        self.start = time.time()
        self.end = self.start + self.seconds
        getattr(self, "do_" + self.kind)(hands)
        time.sleep(max(0, self.left()))
        self.patches += [hands("shows Leftout"), hands("shows Shown")]
        close("Leftout")
        close("Terminal" if self.kind == "title" else self.browser.app)
        time.sleep(3)

    def do_title(self, hands):
        while self.left() > 0:
            for place in ("400 400", "410 405"):
                hands("move " + place)
                self.titles.append(run(HANDS, "titles", SHELL, limit=10)[1])
                self.rest(2)

    def do_tabs(self, hands):
        while self.left() > 9:
            began, page = time.time(), f"{self.way}{len(self.pages):03d}z"
            self.browser.new_tab(hands, page, ways[self.way])
            keep_moving(hands, min(began + 8 + len(self.pages) % 2 - time.time(), self.left()))
            self.pages.append((page, time.time()))

    def loaded(self):
        return [(drawn[page], left) for page, left in self.pages if page in drawn and left - drawn[page] >= 3]

    def happened(self):
        if "0" in self.patches:
            return False, f"made-up windows on screen {self.patches}"
        if self.kind == "tabs":
            loaded = len(self.loaded())
            return self.started and len(self.pages) >= 12 and loaded >= 0.8 * len(self.pages), f"{loaded} of {len(self.pages)} pages on screen for 3 s or more, {ways[self.way]}"
        different = len(set(self.titles))
        changes = sum(one != other for one, other in zip(self.titles, self.titles[1:]))
        return different >= 3 and changes >= len(self.titles) / 2, f"{different} different titles, {changes} changes in {len(self.titles)} readings, {sorted(set(self.titles))[:4]}"


def log_lines(start, end):
    text = subprocess.run(["/usr/bin/log", "show", "--style", "syslog", "--start", f"@{int(start)}", "--end", f"@{int(end) + 1}", "--predicate", 'subsystem == "io.github.harsha0912.recall"'], capture_output=True, text=True).stdout
    found = []
    for line in text.splitlines():
        match = re.match(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+)([+-]\d{4})\s+.*?\]: (?:\([^)]*\) )?\[[^\]]*:(\w+)\] (.*)", line)
        if match and match[4].startswith("visual frames:"):
            found.append((datetime.datetime.strptime(match[1] + match[2], "%Y-%m-%d %H:%M:%S.%f%z").timestamp(), match[4]))
    return found


def drops(lines, start, end):
    count = collections.Counter()
    for at, text in lines:
        if start <= at <= end:
            released = re.search(r"(\d+) released", text)
            count["released"] += int(released[1]) if released else 0
            inside = re.search(r"\((.*)\)", text)
            for number, why in re.findall(r"(\d+) ([a-z ]+)", inside[1] if inside else ""):
                count[why.strip()] += int(number)
    return dict(count)


def within(pictures, since, until):
    return [one for one in pictures if since <= one["at"] < until]


def keep_moving(hands, seconds):
    until, turn = time.time() + seconds, 0
    while time.time() < until:
        hands("move 400 400" if turn % 2 else "move 410 405")
        turn += 1
        time.sleep(max(0, min(2, until - time.time())))


def counter_check(hands):
    marks = []
    for name in ("Leftout", "Twin"):
        opened = time.time()
        quietly("/usr/bin/open", "-g", WORK / f"{name}.app")
        keep_moving(hands, 8)
        there, since = [hands("shows " + name), hands("shows Shown")], time.time()
        keep_moving(hands, 40)
        until = time.time()
        there += [hands("shows " + name), hands("shows Shown")]
        close(name)
        time.sleep(5)
        marks.append((opened, since, until, time.time(), "0" not in there))
    return marks


def judge_counter_check(mode, pictures, lines, marks):
    (_, since, until, _, there), (_, twin_since, twin_until, _, twin_there) = marks
    without_it, with_twin = within(pictures, since, until), within(pictures, twin_since, twin_until)
    allowed = sum(one["shown"] >= 50 for one in without_it)
    recognized = sum(one["left"] > 50 and one["shown"] >= 50 for one in with_twin)
    say("COUNTER-CHECK", mode, "allowed window", allowed, "of", len(without_it), "same window from an app that belongs in", recognized, "of", len(with_twin), "why", json.dumps([drops(lines, since, until), drops(lines, twin_since, twin_until)]))
    if not there or not twin_there:
        no_result(mode, "counter-check", "a made-up window was missing")
    elif min(allowed, recognized) < 10:
        no_result(mode, "counter-check", "fewer than 10 pictures to compare")
    return without_it


def left_out_line(name, pictures):
    found = [one for one in pictures if one["left"] > 5 or one["anywhere"] > 0.3]
    return f"{name}: {len(found)} of {len(pictures)} pictures, most {max((one['anywhere'] for one in pictures), default=0):.2f}% of a picture", found


def judge(mode, scenes, pictures, lines, marks):
    alone = judge_counter_check(mode, pictures, lines, marks)
    pictures = [one for one in pictures if not marks[1][0] <= one["at"] < marks[1][3]]
    for scene in scenes:
        inside = within(pictures, scene.start, scene.end)
        times = [scene.start, *(one["at"] for one in inside), scene.end]
        gaps = [after - before for before, after in zip(times, times[1:]) if after - before > LONGEST]
        share = 100 * len(inside) / scene.seconds
        say("SCENE", json.dumps({
            "mode": mode, "scene": scene.name, "seconds": scene.seconds, "saved": len(inside), "percent": round(share),
            "opened": sum(one["way"] == "exact" for one in inside), "opened_near": sum(one["way"] == "near" for one in inside), "closed": sum(one["way"] == "closed" for one in inside),
            "gaps": len(gaps), "gap_seconds": round(sum(gaps), 1), "longest_gap": round(max(gaps, default=0), 1),
            "why": drops(lines, scene.start, scene.end),
        }))
        done, detail = scene.happened()
        if not done:
            no_result(mode, scene.name, detail)
            continue
        say("  HAPPENED", mode, scene.name, detail)
        if scene.kind == "tabs":
            loaded = scene.loaded()
            seen = [len(within(pictures, since, until)) for since, until in loaded]
            with_one = sum(count > 0 for count in seen)
            say("PAGES", json.dumps({"mode": mode, "scene": scene.name, "loaded": len(loaded), "with_a_picture": with_one, "seconds": round(sum(until - since for since, until in loaded), 1), "pictures": sum(seen)}))
            if mode == "on":
                check(f"{mode}, {scene.name}: loaded pages have a picture", with_one >= 0.9 * len(loaded), f"{with_one} of {len(loaded)}")
        if mode == "on":
            check(f"{mode}, {scene.name}: at least {LEAST}% of the pictures", share >= LEAST, f"{len(inside)} of {scene.seconds}")
            check(f"{mode}, {scene.name}: every picture stays on this Mac", all(one["kind"] == "local" for one in inside))
        if not inside:
            say("  NO PICTURES to look at", mode, scene.name)
            continue
        seen = [one for one in inside if one["way"] != "closed"]
        found = sum(one["shown"] >= 50 for one in seen)
        check(f"{mode}, {scene.name}: the window that belongs in is found", seen and found >= 0.95 * len(seen), f"{found} of {len(seen)}")
        blind = len(inside) - len(seen)
        check(f"{mode}, {scene.name}: every picture could be looked at", not blind, f"{blind} could not")
    first, _ = left_out_line("counter-check", alone)
    second, found = left_out_line("whole run", pictures)
    hide(mode, "left-out.txt", "\n".join([first, second, *map(json.dumps, found)]))
    say(f"NOTE {mode}: left-out window checked, the result is in the sealed file")


def measure(mode):
    say("MODE", mode)
    quietly("/usr/bin/open", "-g", WORK / "Clock.app")
    quietly("/usr/bin/open", "-g", WORK / "Shown.app")
    time.sleep(3)
    recall, hands = Recall(mode), Hands()
    check(f"{mode}: video starts", recall.wait_until_filming(), recall.video())
    check(f"{mode}: the choice is right at the start", recall.saves_every_window() is (mode == "on"))
    began, scenes = time.time(), []
    marks = counter_check(hands)
    say("  COUNTER-CHECK played", recall.video())
    for name, seconds in SCENES:
        kind, _, browser = name.partition(".")
        if kind == "tabs" and ways[browser] is None:
            no_result(mode, name, "the browser didn't open a page")
            continue
        scene = Scene(name, seconds)
        scene.play(hands)
        scenes.append(scene)
        say("  PLAYED", name, recall.video())
        if not check(f"{mode}, {name}: Recall still runs", recall.process.poll() is None):
            break
    until = time.time()
    check(f"{mode}: the choice is right at the end", recall.saves_every_window() is (mode == "on"))
    time.sleep(6)
    lines = log_lines(began, time.time())
    recall.quit()
    hands.process.kill()
    for name in ("Clock", "Shown"):
        close(name)
    say("  FOCUS", dict(hands.answers), "LOG", len(lines))
    title = next(((scene.start, scene.end) for scene in scenes if scene.kind == "title"), (0, 0))
    pictures = recall.pictures(began, until, title)
    if check(f"{mode}: the saved pictures can be read", pictures is not None):
        judge(mode, scenes, pictures, lines, marks)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
threading.Thread(target=server.serve_forever, daemon=True).start()
BASE = f"http://127.0.0.1:{server.server_address[1]}"
prepare()
say(run(HANDS, "access")[1])
quietly("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", CHROME.parents[2])
for name in BROWSERS:
    ways[name] = way_to_open(name)
    say("BROWSER", name, ways[name] or "didn't open a page")
signal.signal(signal.SIGALRM, too_long)
for mode in MODES:
    try:
        asked.clear()
        drawn.clear()
        signal.alarm(MODE_LIMIT)
        measure(mode)
    except Exception as error:
        check(f"{mode}: ran to its end", False, type(error).__name__)
        hide(mode, "error.txt", traceback.format_exc())
        signal.alarm(0)
        for name in ("RecallApp", "Safari", "Google Chrome", "Terminal", "Clock", "Shown", "Leftout", "Twin"):
            close(name)
    signal.alarm(0)
    seal(mode)
    time.sleep(5)
say(f"CHECKS: {len(checks)} ran, {checks.count(False)} failed. NO RESULT: {', '.join(without) or 'none'}")
sys.exit(0 if checks and all(checks) else 1)
