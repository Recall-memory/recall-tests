#!/usr/bin/python3
"""Records two displays with the test app and reads the saved pictures of each one. Only made-up pages on a throwaway cloud Mac."""
import calendar, json, math, os, pathlib, plistlib, re, shutil, signal, subprocess, sys, time, urllib.parse, urllib.request


def answer_of(*command):
    return subprocess.run(command, capture_output=True, text=True).stdout.strip()


if os.environ.get("GITHUB_ACTIONS") != "true" or answer_of("/usr/sbin/sysctl", "-n", "kern.hv_vmm_present") != "1":
    sys.exit("Only for a throwaway cloud Mac.")

HERE = pathlib.Path(__file__).resolve().parent
ZIP, CASES = pathlib.Path(sys.argv[1]).resolve(), sys.argv[2:]
WORK, KEPT = pathlib.Path("/private/tmp/recallcrash"), pathlib.Path(os.environ["RUNNER_TEMP"]) / "kept"
APP = WORK / "app/build/Recall.app/Contents/MacOS"
COMMIT = os.environ.get("APP_COMMIT", "0848a7b03ae8d1fb1c1cd8f6c08737da2e87ee7d")
READER = pathlib.Path(os.environ.get("KEPT_READER", "/nowhere"))
LONGEST_HOLE, PORT = 3.0, 41773
os.environ["RECALL_CLOUD_JOB"] = "1"
children, checks = [], []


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


def spawn(log, *command, env=None):
    with open(log, "w") as out:
        child = subprocess.Popen([str(word) for word in command], env=env, stdin=subprocess.DEVNULL, stdout=out, stderr=out)
    children.append(child)
    return child


def end(child):
    if child and child.poll() is None:
        child.terminate()
        try:
            child.wait(10)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


def stamp(moment):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(moment))


def seconds(text):
    whole, _, part = text.rstrip("Z").partition(".")
    return calendar.timegm(time.strptime(whole, "%Y-%m-%dT%H:%M:%S")) + (float("0." + part) if part else 0)


def prepare():
    if WORK.exists():
        shutil.rmtree(WORK)
    WORK.mkdir(parents=True)
    KEPT.mkdir(exist_ok=True)
    subprocess.run(["/usr/bin/ditto", "-x", "-k", str(ZIP), str(WORK)], check=True)
    built = (WORK / "commit.txt").read_text().strip()
    say("APP", built, "MACOS", answer_of("/usr/bin/sw_vers", "-productVersion"), "CPUS", answer_of("/usr/sbin/sysctl", "-n", "hw.ncpu"))
    if built != COMMIT:
        sys.exit("This app is from another commit.")
    subprocess.run(["/usr/bin/xcrun", "clang", "-fobjc-arc", "-framework", "Cocoa", str(HERE / "display.m"), "-o", str(WORK / "second")], check=True)
    subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-O", str(HERE / "page.swift"), "-o", str(WORK / "page")], check=True)
    for name in ("first", "second"):
        folder = WORK / f"{name}-page.app/Contents"
        (folder / "MacOS").mkdir(parents=True)
        shutil.copy2(WORK / "page", folder / "MacOS/Page")
        with open(folder / "Info.plist", "wb") as file:
            plistlib.dump({"CFBundleIdentifier": f"test.example.{name}page", "CFBundleName": f"{name.title()} page", "CFBundleExecutable": "Page", "CFBundlePackageType": "APPL"}, file)


def displays():
    found = {}
    for line in run(WORK / "page", "displays")[1].splitlines():
        words = line.split()
        if len(words) == 7 and words[0] == "DISPLAY":
            found[int(words[1])] = words[6]
    return found


def add_display(width, height, x, y):
    log = WORK / f"second-{time.time():.0f}.log"
    child = spawn(log, WORK / "second", width, height, x, y)
    for _ in range(150):
        text = log.read_text().strip()
        if text or child.poll() is not None:
            break
        time.sleep(0.2)
    say(" ", text or f"SECOND ended without a word, code {child.poll()}")
    words = text.split()
    if len(words) > 5 and words[1].isdigit():
        for line in run(WORK / "page", "displays")[1].splitlines():
            say(" ", line)
        return child, int(words[1])
    end(child)
    return None, None


def show_page(name, display, how="window"):
    color = "red" if name == "first" else "magenta"
    log = WORK / f"page-{name}-{time.time():.0f}.log"
    child = spawn(log, WORK / f"{name}-page.app/Contents/MacOS/Page", "page", display, color, how)
    time.sleep(7)
    say(" ", name, log.read_text().strip() or "PAGE said nothing")
    return child


class Recall:
    def __init__(self, name, pieces=30):
        self.data = WORK / name / "data"
        self.data.mkdir(parents=True, mode=0o700)
        self.env = dict(os.environ, RECALL_DATA_DIR=str(self.data), RECALL_MODELS_DIR=str(WORK / "models"), RECALL_KEYCHAIN_SERVICE=f"crashtest.displays.{name}", RECALL_TEST_HOOKS="1")
        if pieces:
            self.env["RECALL_VIDEO_SEGMENT_SECONDS"] = str(pieces)
        config = self.data / "config.json"
        config.write_text(json.dumps({"visualRecord": {"maxFramesPerSecond": 1}, "server": {"port": PORT + 1}}))
        config.chmod(0o600)
        self.log = WORK / name / "app.log"
        self.process = spawn(self.log, APP / "RecallApp", env=self.env)
        time.sleep(10)
        for title in ("Start recording", "Done"):
            for _ in range(25):
                said = run(WORK / "work", "press", self.process.pid, title)[1]
                if said.endswith(" 0"):
                    break
                time.sleep(2)
            say(" ", said)
            time.sleep(3)

    def save_every_window(self):
        self.quit()
        file = self.data / "control.json"
        state = json.loads(file.read_text())
        state["visualTrial"] = {**(state.get("visualTrial") or {}), "saveEveryWindow": True}
        for target, content in ((self.data / "record-choice.json", {"choice": "everyWindow"}), (file, state)):
            part = target.with_suffix(".part")
            part.write_text(json.dumps(content))
            part.chmod(0o600)
            part.replace(target)
        self.switched = time.time()
        self.process = spawn(self.log, APP / "RecallApp", env=self.env)
        time.sleep(10)

    def saves_every_window(self):
        try:
            state = json.loads((self.data / "control.json").read_text())
            choice = json.loads((self.data / "record-choice.json").read_text())
            return state["visualTrial"]["saveEveryWindow"] is True and choice["choice"] == "everyWindow"
        except (OSError, ValueError, KeyError, TypeError):
            return False

    def kept(self, since, until, name="local"):
        folder = KEPT / name
        folder.mkdir(exist_ok=True)
        code, text = run(READER, "debug", "kept-pictures", since, until, folder, env=self.env, limit=900)
        found, files, ordinary = {}, {}, None
        for line in text.splitlines():
            words = line.split(" ", 3)
            if words[0] == "KEPT":
                found.setdefault(int(words[1]), []).append(float(words[2]))
            elif words[0] == "FILE":
                files.setdefault(int(words[1]), []).append((float(words[2]), pathlib.Path(words[3])))
            elif words[0] == "ORDINARY":
                ordinary = int(words[1])
        closed = [line for line in text.splitlines() if line.startswith("CLOSED")]
        opened = sum(line.startswith("OPENED") for line in text.splitlines())
        check(f"{name}: every kept picture opens", code == 0 and "ALL TRIED" in text and opened and not closed, f"{opened} opened, {len(closed)} not, of {sum(map(len, found.values()))}")
        for line in closed[:40]:
            say("   ", line)
        if code != 0 or ordinary is None:
            say("  reader:", code, text[-400:])
        return found, files, ordinary

    def state(self):
        try:
            return json.loads((self.data / "app-status.json").read_text())
        except (OSError, ValueError):
            return {}

    def video(self):
        lines = [line.replace("\n", " ")[:260] for line in self.state().get("sources") or []]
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
            end(self.process)

    def serve(self):
        self.server_log = self.data.parent / "server.log"
        self.server = spawn(self.server_log, APP / "recall", "server", "run", "--port", PORT, env=self.env)
        self.token = run(APP / "recall", "server", "token", "--show", env=self.env)[1].splitlines()[-1].strip()
        for _ in range(100):
            if "Listening" in self.server_log.read_text():
                return True
            time.sleep(0.3)
        say("  server:", self.server_log.read_text().strip()[-300:])
        return False

    def ask(self, path, **words):
        address = f"http://127.0.0.1:{PORT}{path}?{urllib.parse.urlencode(words)}"
        request = urllib.request.Request(address, headers={"Authorization": f"Bearer {self.token}"})
        with urllib.request.urlopen(request, timeout=60) as answer:
            return answer.read()

    def pictures(self, display, since, until):
        found = json.loads(self.ask("/v1/frames", since=stamp(since - 1), until=stamp(until + 1), display=display, limit=1000))
        rows = [(seconds(row["capturedAt"]), row["id"], row["displayID"]) for row in found["frames"]]
        if any(row[2] != display for row in rows):
            check("the list holds only the display asked for", False)
        return sorted(row[:2] for row in rows if since <= row[0] <= until)

    def total(self, since, until):
        return run(APP / "recall", "debug", "rows", "--from", stamp(since), "--to", stamp(until + 1), env=self.env)[1]


def judge(recall, title, display, own, since, until, longest=LONGEST_HOLE):
    other = "magenta" if own == "red" else "red"
    since, until = math.floor(since), math.floor(until)
    pictures = recall.pictures(display, since, until)
    times = [at for at, _ in pictures]
    if not check(f"{title}: display has saved pictures", pictures, f"{len(pictures)} in {until - since:.0f} s"):
        return
    edges = [since, *times, until]
    holes = [after - before for before, after in zip(edges, edges[1:])]
    long_ones = [f"{hole:.1f} s at {before - since:.0f} s" for before, hole in zip(edges, holes) if hole > longest]
    check(f"{title}: no hole over {longest:.0f} s", not long_ones, f"longest {max(holes):.0f} s in whole seconds, {len(long_ones)} too long {long_ones[:6]}")
    chosen = pictures[:: max(1, len(pictures) // 12)][:14]
    wrong, bars, sizes = [], set(), set()
    for index, (at, number) in enumerate(chosen):
        file = KEPT / f"{title.replace(' ', '-').replace(',', '')}-{index}.jpg"
        try:
            file.write_bytes(recall.ask("/v1/frame", id=number, display=display))
        except OSError as error:
            wrong.append(f"{at - since:.0f} s {error}")
            continue
        words = run(WORK / "page", "look", file)[1].split()
        if len(words) != 9:
            wrong.append(f"{at - since:.0f} s {' '.join(words)}")
            continue
        shares = {words[3]: float(words[4]), words[5]: float(words[6])}
        sizes.add(f"{words[1]}x{words[2]}")
        bars.add(round(float(words[8])))
        if shares[own] < 15 or shares[other] > 1:
            wrong.append(f"{at - since:.0f} s {shares}")
        if index not in (0, len(chosen) // 2):
            file.unlink()
    check(f"{title}: every looked at picture shows its own page", not wrong, f"{len(chosen) - len(wrong)} of {len(chosen)}, size {sorted(sizes)} {wrong[:5]}")
    check(f"{title}: the page changes from picture to picture", len(bars) >= 3, f"{len(bars)} different")


def judge_marks(recall, name, until):
    _, _, ordinary = recall.kept(recall.switched, until, f"{name}-from-the-switch")
    check(f"{name}: no picture without the mark since the start with the choice on", ordinary == 0, f"{ordinary} ordinary pictures in {until - recall.switched:.0f} s")
    if check(f"{name}: the saved history opens", recall.serve()):
        listed = json.loads(recall.ask("/v1/frames", since=stamp(math.ceil(recall.switched)), until=stamp(until + 1), limit=1000))["frames"]
        check(f"{name}: the local server lists none of them", not listed, f"{len(listed)} listed")
        end(recall.server)


def judge_kept(title, own, times, files, since, until, longest=LONGEST_HOLE):
    other = "magenta" if own == "red" else "red"
    if not check(f"{title}: display has pictures kept only on this Mac", times, f"{len(times)} in {until - since:.0f} s"):
        return
    edges = [since, *sorted(times), until]
    holes = [after - before for before, after in zip(edges, edges[1:])]
    long_ones = [f"{hole:.2f} s at {before - since:.0f} s" for before, hole in zip(edges, holes) if hole > longest]
    check(f"{title}: no hole over {longest:.0f} s", not long_ones, f"longest {max(holes):.2f} s, {len(long_ones)} too long {long_ones[:6]}")
    wrong, bars = [], set()
    for at, file in files:
        words = run(WORK / "page", "look", file)[1].split()
        if len(words) != 9:
            wrong.append(f"{at - since:.0f} s {' '.join(words)}")
            continue
        shares = {words[3]: float(words[4]), words[5]: float(words[6])}
        bars.add(round(float(words[8])))
        if shares[own] < 15 or shares[other] > 1:
            wrong.append(f"{at - since:.0f} s {shares}")
    check(f"{title}: every looked at picture shows its own page", files and not wrong, f"{len(files) - len(wrong)} of {len(files)} {wrong[:5]}")
    check(f"{title}: the page changes from picture to picture", len(bars) >= 3, f"{len(bars)} different")


def every_window(name):
    main = main_display()
    second, number = add_display(1600, 1000, 5000, 0)
    if not check(f"{name}: a second display starts", number):
        return
    recall = Recall(name)
    recall.save_every_window()
    pages = [show_page("second", number), show_page("first", main)]
    check(f"{name}: video starts", recall.wait_until_filming(), recall.video())
    time.sleep(8)
    since = time.time()
    check(f"{name}: the choice is on at the start", recall.saves_every_window())
    time.sleep(75)
    pages[0].send_signal(signal.SIGUSR1)
    say("  HALFWAY", recall.video())
    time.sleep(75)
    until = time.time()
    check(f"{name}: the choice is still on at the end", recall.saves_every_window())
    still = set(displays()) == {main, number}
    recall.quit()
    for child in pages:
        end(child)
    found, files, ordinary = recall.kept(since, until)
    check(f"{name}: no picture without the mark", ordinary == 0, f"{ordinary} ordinary pictures")
    judge_kept(f"{name}, main display", "red", found.get(main, []), files.get(main, []), since, until)
    judge_kept(f"{name}, second display", "magenta", found.get(number, []), files.get(number, []), since, until)
    judge_marks(recall, name, until)
    check(f"{name}: both displays were there until the end", still)
    end(second)


def every_change(name):
    main = main_display()
    recall = Recall(name)
    recall.save_every_window()
    first = show_page("first", main)
    check(f"{name}: video starts", recall.wait_until_filming(), recall.video())
    check(f"{name}: the choice is on at the start", recall.saves_every_window())
    time.sleep(8)
    began, turns, moving = time.time(), [], []
    time.sleep(25)
    for turn in (1, 2):
        asked = time.time()
        second, number = add_display(1440, 900, 5000, 0)
        if not check(f"{name}: a second display starts, turn {turn}", number):
            break
        page = show_page("second", number)
        time.sleep(60)
        left = time.time()
        say(f"  TURN {turn}", recall.video())
        end(second)
        time.sleep(3)
        end(page)
        turns.append((turn, number, asked, left))
        moving.append((left, time.time() + 5))
        time.sleep(30)
    until = time.time()
    check(f"{name}: the choice is still on at the end", recall.saves_every_window())
    recall.quit()
    end(first)
    found, files, ordinary = recall.kept(began, until, name)
    check(f"{name}: no picture without the mark", ordinary == 0, f"{ordinary} ordinary pictures")
    times = sorted(found.get(main, []))
    settled = [one for one in files.get(main, []) if not any(start <= one[0] <= stop for start, stop in moving)]
    say(f"  main display: {len(files.get(main, [])) - len(settled)} pictures not looked at, taken while the second page closed")
    judge_kept(f"{name}, main display all the time", "red", times, settled, began, until, longest=15)
    for turn, number, asked, left in turns:
        for word, moment in (("added", asked), ("removed", left)):
            near = [(before, after) for before, after in zip(times, times[1:]) if after > moment - 1 and before < moment + 20]
            say(f"  TURN {turn} {word}, main display without a picture for over 2 s:", [f"{after - before:.1f} s at {before - moment:.1f} s" for before, after in near if after - before > 2])
        shown = sorted(at for at in found.get(number, []) if asked <= at <= left)
        say(f"  TURN {turn} display {number}, first picture", f"{shown[0] - asked:.1f} s after it was asked for" if shown else "never")
        since = asked + 25
        judge_kept(f"{name}, second display turn {turn}", "magenta", [at for at in shown if at >= since], [one for one in files.get(number, []) if since <= one[0] <= left], since, left)
    judge_marks(recall, name, until)


def open_all(recall, name, since, until):
    folder = KEPT / name
    folder.mkdir(exist_ok=True)
    log = KEPT / f"{name}-pictures.txt"
    command = [str(word) for word in (READER, "debug", "kept-pictures", since - 3600, until + 3600, folder)]
    tried = closed = None
    ways, kept = {}, 0
    with open(log, "w") as out:
        reading = subprocess.Popen(command, env=recall.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        children.append(reading)
        for line in reading.stdout:
            out.write(line)
            kept += line.startswith("KEPT")
            if line.startswith(("CLOSED", "    ", "GROUP", "WAY", "PIECES", "ROUNDED", "ORDINARY", "SO FAR", "ALL TRIED", "Error")):
                say("  ", line.rstrip()[:1400])
            if line.startswith("WAY"):
                words = line.split()
                ways[words[1]] = (int(words[2]), int(words[4]))
            if line.startswith("ALL TRIED"):
                words = line.replace(",", "").split()
                tried, closed = int(words[2]), int(words[4])
        reading.wait()
    check(f"{name}: every saved picture was tried", reading.returncode == 0 and tried, f"{tried} tried, code {reading.returncode}")
    say(f"   {kept} of {tried} only on this Mac")
    for way in ("memory", "file"):
        count, shut = ways.get(way, (0, 0))
        check(f"{name}: every saved picture opens from {way}", count and shut == 0, f"{shut} of {count} stay closed at the first try")
    check(f"{name}: no saved picture stays closed either way", tried and closed == 0, f"{closed} of {tried}")


def count_all(name, pieces, alone, turns, together, every=False):
    main = main_display()
    recall = Recall(name, pieces)
    if every:
        recall.save_every_window()
    first = show_page("first", main)
    check(f"{name}: video starts", recall.wait_until_filming(), recall.video())
    since = time.time()
    time.sleep(alone)
    for turn in range(1, turns + 1):
        say(f"  ADDING at {time.time():.1f}")
        second, number = add_display(1440, 900, 5000, 0)
        if not check(f"{name}: a second display starts, turn {turn}", number):
            break
        page = show_page("second", number)
        time.sleep(together)
        say(f"  REMOVING at {time.time():.1f}", recall.video())
        end(second)
        time.sleep(3)
        end(page)
        time.sleep(20)
    until = time.time()
    if every:
        check(f"{name}: the choice is still on at the end", recall.saves_every_window())
    recall.quit()
    end(first)
    say("  ROWS", recall.total(since - 3600, until + 3600))
    open_all(recall, name, since, until)


def replay_still(name):
    recall = Recall(name, 10)
    recall.save_every_window()
    page = show_page("first", main_display(), "still")
    check(f"{name}: video starts", recall.wait_until_filming(), recall.video())
    time.sleep(480)
    say("  RECORDED", recall.video())
    check(f"{name}: the choice is still on at the end", recall.saves_every_window())
    subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-O", str(HERE.parent / "ReplayStill/hand.swift"), "-o", str(WORK / "hand")], check=True)
    env = dict(os.environ, HAND_PID=str(recall.process.pid))
    told = subprocess.run(["/usr/bin/python3", "-B", str(HERE.parent / "ReplayStill/replay.py"), "Recall", str(WORK / "hand")], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=1500)
    for line in (told.stdout + told.stderr).splitlines():
        say("  ", line)
    if told.returncode == 2:
        say(run(WORK / "hand", "list", "Recall", env=env)[1][:6000])
        run("/usr/sbin/screencapture", "-x", KEPT / f"{name}.png")
    wanted = os.environ["REPLAY_SHOULD_BE"]
    last = (told.stdout.strip().splitlines() or ["nothing"])[-1]
    check(f"{name}: the answer is {wanted}", last.startswith(wanted + ":"), last)
    recall.quit()
    end(page)


def main_display():
    return next(number for number, place in displays().items() if place == "main")


def finish(recall, *running):
    recall.quit()
    for child in running:
        end(child)
    if check("the saved history opens", recall.serve()):
        return True
    return False


def two_displays(name, width, height, x, y, how, length):
    main = main_display()
    second, number = add_display(width, height, x, y)
    if not check(f"{name}: a second display starts", number):
        return
    recall = Recall(name)
    pages = [show_page("second", number, how), show_page("first", main)]
    if not check(f"{name}: video starts", recall.wait_until_filming(), recall.video()):
        say("  ", recall.log.read_text()[-600:])
    time.sleep(8)
    since = time.time()
    time.sleep(length / 2)
    pages[0].send_signal(signal.SIGUSR1)
    say("  HALFWAY", recall.video())
    time.sleep(length / 2)
    until = time.time()
    still = set(displays()) == {main, number}
    if finish(recall, *pages):
        say("  ROWS", recall.total(since, until))
        judge(recall, f"{name}, main display", main, "red", since, until)
        judge(recall, f"{name}, second display", number, "magenta", since, until)
        end(recall.server)
    check(f"{name}: both displays were there until the end", still)
    end(second)
    time.sleep(5)


def coming_and_going(name):
    main = main_display()
    recall = Recall(name)
    first = show_page("first", main)
    check(f"{name}: video starts", recall.wait_until_filming(), recall.video())
    began, turns = time.time(), []
    time.sleep(25)
    for turn in (1, 2):
        asked = time.time()
        second, number = add_display(1440, 900, 5000, 0)
        if not check(f"{name}: a second display starts, turn {turn}", number):
            break
        page = show_page("second", number)
        time.sleep(60)
        left = time.time()
        say(f"  TURN {turn}", recall.video())
        end(second)
        time.sleep(3)
        end(page)
        turns.append((turn, number, asked, left))
        time.sleep(30)
    until = time.time()
    if finish(recall, first):
        say("  ROWS", recall.total(began, until))
        judge(recall, f"{name}, main display all the time", main, "red", began, until, longest=15)
        times = [at for at, _ in recall.pictures(main, began, until)]
        for turn, _, asked, left in turns:
            for word, moment in (("added", asked), ("removed", left)):
                near = [(before, after) for before, after in zip(times, times[1:]) if after > moment - 1 and before < moment + 20]
                say(f"  TURN {turn} {word}, main display without a picture for over 2 s:", [f"{after - before:.0f} s at {before - moment:.0f} s" for before, after in near if after - before > 2])
        for turn, number, asked, left in turns:
            shown = recall.pictures(number, asked, left)
            say(f"  TURN {turn} display {number}, first picture", f"{shown[0][0] - asked:.0f} s after it was asked for" if shown else "never")
            judge(recall, f"{name}, second display turn {turn}", number, "magenta", asked + 25, left)
        end(recall.server)


CASE = {
    "start": lambda: two_displays("start", 1600, 1000, 5000, 0, "window", 150),
    "change": lambda: coming_and_going("change"),
    "place": lambda: two_displays("place", 1280, 720, -5000, -300, "window", 80),
    "every": lambda: every_window("every"),
    "every-change": lambda: every_change("every-change"),
    "short": lambda: count_all("short", 10, 30, 1, 150),
    "count": lambda: count_all("count", 30, 45, 2, 220),
    "normal": lambda: count_all("normal", None, 10, 1, 330),
    "short-every": lambda: count_all("short-every", 10, 30, 1, 210, every=True),
    "count-every": lambda: count_all("count-every", 30, 45, 2, 220, every=True),
    "normal-every": lambda: count_all("normal-every", None, 10, 1, 330, every=True),
    "replay-still": lambda: replay_still("replay-still"),
    "full": lambda: two_displays("full", 1600, 1000, 5000, 0, "full", 80),
}

try:
    prepare()
    for case in CASES:
        say("CASE", case)
        mouse = WORK / f"mouse-{case}.log"
        if case != "replay-still":
            spawn(mouse, WORK / "page", "mouse")
        try:
            CASE[case]()
        except Exception as error:
            check(f"{case}: ran to its end", False, f"{type(error).__name__} {error}")
        say(" ", mouse.read_text().strip().splitlines()[-1:] if mouse.exists() else "no mouse")
        for child in children:
            end(child)
finally:
    for child in children:
        end(child)
    say(f"CHECKS: {len(checks)} ran, {checks.count(False)} failed")
sys.exit(0 if checks and all(checks) else 1)
