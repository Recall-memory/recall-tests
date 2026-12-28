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
WEB, SHELL, LEFT_OUT = "com.google.Chrome", "com.apple.Terminal", "test.example.leftout"
LEAST, LONGEST, WARM = 80, 3.0, 10
MODE_LIMIT, PROFILE = 1020, None
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
SCENES = [("title.fixed", 60), ("tabs", 110), ("tips", 110), ("page.count", 60), ("title.dots", 60)]
os.environ["RECALL_CLOUD_JOB"] = "1"
checks, asked = [], collections.Counter()


def say(*words):
    print(*words, flush=True)


def check(name, passed, detail=""):
    checks.append(bool(passed))
    say("PASS" if passed else "FAIL", name, detail)
    return passed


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
        self.process = subprocess.Popen([str(HANDS), "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        self.answers = collections.Counter()

    def __call__(self, line):
        self.process.stdin.write(line + "\n")
        self.process.stdin.flush()
        if not select.select([self.process.stdout], [], [], 30)[0]:
            raise TimeoutError("hands: " + line.split()[0])
        answer = self.process.stdout.readline().strip()
        if line.startswith("focus"):
            self.answers[answer] += 1
        return answer


class Pages(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = urllib.parse.urlparse(self.path).path.strip("/") or "start"
        asked[name] += 1
        lines = "".join(f"<p>Paragraph {i} of {name} about gardens, budgets and travel plans.</p>" for i in range(60))
        count = "<script>let n=0;setInterval(()=>{document.title='(' + (++n) + ') messages'},500)</script>" if name.startswith("count") else ""
        tips = "".join(f"<button title='Tip {i} for {name}' style='margin:12px;padding:14px'>Button {i}</button>" for i in range(12))
        body = f"<!doctype html><meta charset=utf-8><title>Page {name}</title><style>body{{font:16px system-ui;margin:2em}}</style><h1>{name}</h1>{tips}{lines}{count}".encode()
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
    if not pathlib.Path("/Applications/Google Chrome.app").exists():
        sys.exit("There is no Chrome on this Mac, so nothing was measured.")
    say(answer_of("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "--version"))
    for one in ("com.apple.Terminal", "com.apple.TextEdit"):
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

    def pictures(self, since, until):
        folder = HIDDEN / self.mode / "kept"
        folder.mkdir(parents=True, exist_ok=True)
        code, text = run(READER, "debug", "kept-pictures", since, until, folder, area(30), area(330), env=self.env, limit=1200)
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


def browse(path):
    global PROFILE
    if subprocess.run(["/usr/bin/pgrep", "-x", "Google Chrome"], capture_output=True).returncode:
        PROFILE = WORK / f"chrome-{time.time():.0f}"
    subprocess.Popen([CHROME, "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", f"--user-data-dir={PROFILE}", BASE + path], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    time.sleep(4)


def try_the_browser():
    hands = Hands()
    browse("/first")
    for _ in range(40):
        if asked["first"] and int(hands("shows Google Chrome")) > 0:
            break
        time.sleep(1)
    say("BROWSER pages", asked["first"], "windows", hands("shows Google Chrome"), "in front", hands("focus " + WEB), hands("title"))
    ready = asked["first"] > 0 and int(hands("shows Google Chrome")) > 0 and hands("focus " + WEB) == "ok"
    hands.process.kill()
    close("Google Chrome")
    time.sleep(2)
    return ready


def too_long(*_):
    raise TimeoutError("this mode took too long")


def terminal(kind):
    close("Terminal")
    time.sleep(1)
    script = WORK / f"{kind}.command"
    title = lambda text: f"printf '\\033]0;%s\\007' \"{text}\""
    change = {
        "dots": "S=('' . .. ...); " + title("Thinking${S[$((i % 4))]}"),
        "fixed": "[ $i -gt 0 ] || " + title("Fix the tests"),
    }[kind]
    script.write_text(f"#!/bin/bash\ni=0\nwhile true; do\n  {change}\n  [ $((i % 20)) != 0 ] || echo \"step $((i / 20)) {kind} compiled another file\"\n  i=$((i + 1))\n  sleep 0.1\ndone\n")
    script.chmod(0o755)
    quietly("/usr/bin/open", "-F", "-a", "Terminal", script)
    time.sleep(1.5)


class Scene:
    def __init__(self, name, seconds):
        self.name, self.seconds, self.steps, self.popups, self.titles, self.marks = name, seconds, 0, 0, [], []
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
            browse("/countpage" if self.kind == "page" else "/start")
            time.sleep(4)
            hands("focus " + WEB)
        time.sleep(WARM)
        self.patches = [hands("shows Leftout"), hands("shows Shown")]
        self.start = time.time()
        self.end = self.start + self.seconds
        getattr(self, "do_" + self.kind)(hands)
        time.sleep(max(0, self.left()))
        self.patches += [hands("shows Leftout"), hands("shows Shown")]
        close("Leftout")

    def do_title(self, hands):
        while self.left() > 0:
            hands("move 400 400")
            self.titles.append(hands("title"))
            self.rest(2.3)
            hands("move 410 405")
            self.titles.append(hands("title"))
            self.rest(2.4)

    do_page = do_title

    def do_tabs(self, hands):
        while self.left() > 6:
            mark = f"tabsm{self.steps:03d}z"
            hands("key 17 cmd")
            self.rest(1)
            hands("type " + BASE.replace("http://", "") + "/" + mark)
            hands("key 36")
            self.marks.append(mark)
            self.rest(4)
            if self.steps % 3 == 2:
                hands("key 13 cmd")
                self.rest(1)
            self.steps += 1

    def do_tips(self, hands):
        usual = int(hands("count"))
        while self.left() > 4:
            turn = self.steps % 4
            if turn == 0:
                hands(f"move {90 + self.steps * 37 % 700} {230 + self.steps % 3 * 2}")
                self.rest(2.5)
            elif turn == 1:
                hands("menu 500 450")
                self.rest(1)
                self.popups += int(hands("count")) > usual
                self.rest(1)
                hands("key 53")
            elif turn == 2:
                hands("click 130 12")
                self.rest(1)
                self.popups += int(hands("count")) > usual
                self.rest(1)
                hands("key 53")
            else:
                hands("key 37 cmd")
                hands("type gard")
                self.rest(2)
                hands("key 53")
                hands("key 53")
            self.rest(1)
            self.steps += 1

    def happened(self):
        if "0" in self.patches:
            return False, f"made-up windows on screen {self.patches}"
        if self.kind == "tabs":
            loaded = sum(asked[mark] > 0 for mark in self.marks)
            return self.steps >= 12 and loaded >= 0.8 * self.steps, f"{loaded} of {self.steps} pages loaded"
        if self.kind == "tips":
            tries = sum(step % 4 in (1, 2) for step in range(self.steps))
            return self.steps >= 20 and self.popups >= 0.7 * tries, f"{self.steps} steps, {self.popups} of {tries} menus seen"
        different = len(set(self.titles))
        if set(self.titles) == {"title"}:
            return self.kind == "title" or asked["countpage"] > 0, "macOS gave no titles"
        if self.way == "fixed":
            return True, f"{different} title"
        return different >= 2, f"{different} different titles of {len(self.titles)}"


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


def judge(mode, scenes, pictures, lines, twin):
    same = [one for one in pictures if twin[0] <= one["at"] <= twin[1]]
    pictures = [one for one in pictures if one["at"] < twin[2]]
    recognized = sum(one["left"] > 50 for one in same)
    check(f"{mode}: the same window from an app that belongs in is recognized", recognized >= 10, f"{recognized} of {len(same)} pictures")
    for scene in scenes:
        inside = [one for one in pictures if scene.start <= one["at"] < scene.end]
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
        check(f"{mode}, {scene.name}: the scene really happened", done, detail)
        if mode == "on":
            check(f"{mode}, {scene.name}: at least {LEAST}% of the pictures", share >= LEAST, f"{len(inside)} of {scene.seconds}")
            check(f"{mode}, {scene.name}: every picture stays on this Mac", all(one["kind"] == "local" for one in inside))
        seen = [one for one in inside if one["way"] != "closed"]
        found = sum(one["shown"] >= 50 for one in seen)
        check(f"{mode}, {scene.name}: the window that belongs in is found", seen and found >= 0.95 * len(seen), f"{found} of {len(seen)}")
        blind = len(inside) - len(seen)
        check(f"{mode}, {scene.name}: every picture could be looked at", inside and not blind, f"{blind} could not")
    left_out = [one for one in pictures if one["left"] > 5 or one["anywhere"] > 0.3]
    hide(mode, "left-out.txt", f"{len(left_out)} of {len(pictures)} pictures, most {max((one['anywhere'] for one in pictures), default=0):.2f}% of a picture\n" + "\n".join(json.dumps(one) for one in left_out))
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
    for name, seconds in SCENES:
        scene = Scene(name, seconds)
        scene.play(hands)
        scenes.append(scene)
        say("  PLAYED", name, recall.video())
        if not check(f"{mode}, {name}: Recall still runs", recall.process.poll() is None):
            break
    before = time.time()
    quietly("/usr/bin/open", "-g", WORK / "Twin.app")
    time.sleep(10)
    since = time.time()
    time.sleep(20)
    until = time.time()
    check(f"{mode}: the choice is right at the end", recall.saves_every_window() is (mode == "on"))
    time.sleep(6)
    lines = log_lines(began, time.time())
    recall.quit()
    hands.process.kill()
    for name in ("Google Chrome", "Terminal", "Clock", "Shown", "Leftout", "Twin"):
        close(name)
    say("  FOCUS", dict(hands.answers), "LOG", len(lines))
    pictures = recall.pictures(began, until)
    if check(f"{mode}: the saved pictures can be read", pictures is not None):
        judge(mode, scenes, pictures, lines, (since, until, before))


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
threading.Thread(target=server.serve_forever, daemon=True).start()
BASE = f"http://127.0.0.1:{server.server_address[1]}"
prepare()
say(run(HANDS, "access")[1])
if not check("the browser opens and comes to the front", try_the_browser()):
    sys.exit("Without the browser nothing is measured.")
signal.signal(signal.SIGALRM, too_long)
for mode in MODES:
    try:
        asked.clear()
        signal.alarm(MODE_LIMIT)
        measure(mode)
    except Exception as error:
        check(f"{mode}: ran to its end", False, type(error).__name__)
        hide(mode, "error.txt", traceback.format_exc())
        signal.alarm(0)
        for name in ("RecallApp", "Google Chrome", "Terminal", "Clock", "Shown", "Leftout", "Twin"):
            close(name)
    signal.alarm(0)
    seal(mode)
    time.sleep(5)
say(f"CHECKS: {len(checks)} ran, {checks.count(False)} failed")
sys.exit(0 if checks and all(checks) else 1)
