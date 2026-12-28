#!/usr/bin/python3
"""Plays scenes with a made-up network drive and counts what a made-up Recall history saved. Only on a throwaway cloud Mac."""
import json, os, pathlib, plistlib, re, secrets, shutil, signal, subprocess, sys, threading, time, traceback


def answer_of(*command):
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=30).stdout.strip()
    except subprocess.TimeoutExpired:
        return ""


if os.environ.get("GITHUB_ACTIONS") != "true" or answer_of("/usr/sbin/sysctl", "-n", "kern.hv_vmm_present") != "1":
    sys.exit("Only for a throwaway cloud Mac: it sets up a drive and cuts it off.")

HERE = pathlib.Path(__file__).resolve().parent
ZIP, SCENES = pathlib.Path(sys.argv[1]).resolve(), [part.split(":") for part in sys.argv[2:]]
WORK = pathlib.Path("/private/tmp/recallcrash")
APP = WORK / "app/build/Recall.app/Contents/MacOS"
READER, COMMIT = pathlib.Path(os.environ["SAVED_READER"]), os.environ["APP_COMMIT"]
HANDS, TOOL, SHARE, DRIVE = WORK / "hands", WORK / "tool", WORK / "share", WORK / "drive"
LEAVE_OUT, EVERY = "Leave private windows out", "Record private windows too"
OUT = pathlib.Path(os.environ["RUNNER_TEMP"]) / "sealed"
LATE, LONGEST, LAST_START, STARTED = 2.0, 900, 4200, time.time()
LEAST_WAIT = 60
secret = secrets.token_hex(8)
can_return, lines, results = False, [], []


def say(*words):
    print(*words, flush=True)


def note(*words):
    lines.append(" ".join(str(word) for word in words))


def stop(process):
    try:
        process.kill()
    except PermissionError:
        subprocess.Popen(["sudo", "/bin/kill", "-KILL", str(process.pid)], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def seal():
    try:
        return seal_now()
    except Exception:
        return False


def seal_now():
    packed, half = WORK / "result.txt", WORK / "result.sealed"
    packed.write_text("\n".join(lines) + "\nRESULTS " + json.dumps(results) + "\n")
    done = subprocess.run(["/usr/bin/openssl", "smime", "-encrypt", "-binary", "-aes256", "-outform", "DER", "-in", str(packed), "-out", str(half), str(HERE / "lock.pem")], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
    if done.returncode:
        return False
    OUT.mkdir(parents=True, exist_ok=True)
    shutil.move(str(half), str(OUT / "result.sealed"))
    return True


def check(name, passed, detail=""):
    note("PASS" if passed else "FAIL", name, detail)
    return bool(passed)


def run(*command, env=None, limit=60):
    began = time.time()
    process = subprocess.Popen([str(word) for word in command], env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
    try:
        text = process.communicate(timeout=limit)[0]
        return process.returncode, text.strip(), time.time() - began
    except subprocess.TimeoutExpired:
        stop(process)
        return None, f"no answer in {limit} s", time.time() - began


def hands(*words, limit=40):
    return run(HANDS, *words, limit=limit)[1]


def quietly(*command, limit=60):
    process = subprocess.Popen([str(word) for word in command], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        return process.wait(limit)
    except subprocess.TimeoutExpired:
        stop(process)
        note("  NO ANSWER", pathlib.Path(str(command[0])).name, f"in {limit} s")
        return None


def close(name):
    quietly("/usr/bin/killall", "-KILL", name)


def mounted():
    return str(DRIVE) in run("/sbin/mount", limit=20)[1]


def pid_of(name):
    found = answer_of("/usr/bin/pgrep", "-x", name).split()
    return int(found[0]) if found else 0


def bundle(folder, name):
    contents = folder / f"{name}.app/Contents"
    (contents / "MacOS").mkdir(parents=True)
    shutil.copy2(HANDS, contents / "MacOS" / name)
    info = {"CFBundleIdentifier": f"test.example.{name.lower()}", "CFBundleName": name, "CFBundleExecutable": name, "CFBundlePackageType": "APPL"}
    if name == "Late":
        info["LSUIElement"] = True
    with open(contents / "Info.plist", "wb") as file:
        plistlib.dump(info, file)
    quietly("/usr/bin/codesign", "--force", "--sign", "-", folder / f"{name}.app")
    quietly("/usr/bin/defaults", "write", info["CFBundleIdentifier"], "ApplePersistenceIgnoreState", "-bool", "true")


def prepare():
    if WORK.exists():
        shutil.rmtree(WORK)
    SHARE.mkdir(parents=True)
    DRIVE.mkdir()
    subprocess.run(["/usr/bin/ditto", "-x", "-k", str(ZIP), str(WORK)], check=True, timeout=300)
    built = (WORK / "commit.txt").read_text().strip()
    say("APP", built, "MACOS", answer_of("/usr/bin/sw_vers", "-productVersion"), "CPUS", answer_of("/usr/sbin/sysctl", "-n", "hw.ncpu"))
    if built != COMMIT:
        sys.exit("This app is from another commit.")
    subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-O", str(HERE / "hands.swift"), "-o", str(HANDS)], check=True, timeout=300)
    subprocess.run(["/usr/bin/xcrun", "clang", "-O1", "-Wall", "-Werror", "-o", str(TOOL), str(HERE / "main.c")], check=True, timeout=300)
    bundle(WORK, "Clock")
    bundle(SHARE, "Drive")
    bundle(SHARE, "Late")
    (SHARE / "unread").write_text("made-up words\n" * 400)
    for folder in (WORK, SHARE):
        folder.chmod(0o755)
    shared = f"/System/Volumes/Data{SHARE}"
    if not pathlib.Path(shared).is_dir():
        shared = str(SHARE)
    line = f'"{shared}" -mapall={answer_of("/usr/bin/id", "-un")} localhost\n'
    subprocess.run(["sudo", "/usr/bin/tee", "/etc/exports"], input=line, text=True, stdout=subprocess.DEVNULL, check=True, timeout=300)
    (WORK / "rules").write_text("block drop quick on lo0 proto tcp from any to any port 2049\nblock drop quick on lo0 proto tcp from any port 2049 to any\n")
    quietly("sudo", "/sbin/nfsd", "enable", limit=20)
    quietly("sudo", "/sbin/nfsd", "restart", limit=20)
    time.sleep(5)
    quietly("/usr/bin/defaults", "write", "com.apple.Terminal", "NSQuitAlwaysKeepsWindows", "-bool", "false")
    words = "The purple elephant ordered nineteen pancakes. Our garden budget needs another look before spring."
    quietly("/usr/bin/say", "-o", WORK / "voice.wav", "--data-format=LEI16@16000", words)
    env = dict(os.environ, RECALL_DATA_DIR=str(WORK / "voice-data"), RECALL_MODELS_DIR=str(WORK / "models"), RECALL_KEYCHAIN_SERVICE="crashtest.drive.voice", RECALL_TEST_HOOKS="1")
    code, text, took = run(APP / "recall", "transcribe", WORK / "voice.wav", env=env, limit=420)
    note("SPEECH MODEL", code, f"{took:.0f} s", "pancakes" in text.lower())
    return shared


def try_the_lock():
    name = answer_of("/usr/bin/id", "-un")
    for what, command in (("set", ("sudo", "/usr/bin/dscl", ".", "-passwd", f"/Users/{name}", secret)), ("works", ("/usr/bin/dscl", ".", "-authonly", name, secret))):
        code, text, _ = run(*command, limit=30)
        note("LOCK password", what, code, text.replace(secret, "...").replace("\n", " ")[-200:])
    if code != 0 or not {kind for kind, _ in SCENES} & {"leave", "front"}:
        return False
    left = hands("leave")
    time.sleep(3)
    back = come_back()
    note("LOCK", left, "back", back)
    return back


def come_back():
    for _ in range(3):
        if hands("return", secret).endswith("true"):
            return True
        time.sleep(3)
    return False


def talk():
    script = WORK / "talk.sh"
    script.write_text(f"#!/bin/bash\nwhile true; do /usr/bin/afplay '{WORK}/voice.wav'; sleep 1; done\n")
    return subprocess.Popen(["/bin/bash", str(script)], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def mount():
    return quietly("sudo", "/sbin/mount", "-t", "nfs", "-o", "vers=3,tcp,resvport,hard,locallocks,actimeo=1", f"localhost:{SHARED}", DRIVE, limit=30) == 0


def cut():
    return quietly("sudo", "/sbin/pfctl", "-E", "-f", WORK / "rules", limit=20) == 0 and quietly("sudo", "/sbin/pfctl", "-k", "0.0.0.0/0", "-k", "0.0.0.0/0", limit=20) is not None


def connect():
    quietly("sudo", "/sbin/pfctl", "-F", "rules", limit=20)


def start_late():
    process = subprocess.Popen([str(DRIVE / "Late.app/Contents/MacOS/Late")], cwd="/", stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(50):
        if hands("shows", "Late", limit=10) not in ("", "0"):
            time.sleep(1)
            return process, True
        time.sleep(0.2)
    return process, False


def silent_after(pid, limit=60):
    began = time.time()
    while time.time() - began < limit:
        asked = time.time()
        if run(TOOL, "ask", pid, limit=4)[0] is None:
            return round(asked - began, 1)
        time.sleep(0.5)
    return None


def waits_without_recall():
    if not check("without Recall: the drive is there", mount()):
        return False
    process, shown = start_late()
    asked = {}
    try:
        if not check("without Recall: the app shows its window", shown) or not check("without Recall: the drive is cut off", cut()):
            return False
        silent = silent_after(process.pid)
        note("  NO ANSWER FROM", silent, "s after the cut")
        if silent is None:
            return False
        began = time.time()
        for name, words in (("path", ("ask", process.pid)), ("file", ("read", DRIVE / "unread"))):
            asked[name] = subprocess.Popen([str(TOOL), *map(str, words)], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True)
        time.sleep(LEAST_WAIT + 5)
        waited = {name: one.poll() is None for name, one in asked.items()}
        note("  AFTER", round(time.time() - began), "s", json.dumps(waited))
        connect()
        for name, one in asked.items():
            try:
                note("  WITH THE DRIVE BACK", name, one.communicate(timeout=60)[0].strip())
            except subprocess.TimeoutExpired:
                note("  WITH THE DRIVE BACK", name, "still no answer after 60 s")
        return check(f"without Recall: the question waits {LEAST_WAIT} s", waited["path"])
    finally:
        connect()
        for one in (*asked.values(), process):
            stop(one)
        time.sleep(2)
        if mounted():
            quietly("sudo", "/sbin/umount", "-f", DRIVE, limit=30)


def terminal():
    close("Terminal")
    time.sleep(1)
    script = WORK / "steps.command"
    script.write_text("#!/bin/bash\ni=0\nwhile true; do\n  echo \"step $i compiled another file about gardens\"\n  i=$((i + 1))\n  sleep 3\ndone\n")
    script.chmod(0o755)
    quietly("/usr/bin/open", "-F", "-a", "Terminal", script)
    time.sleep(2)


class Recall:
    def __init__(self, name, mode):
        self.data = WORK / name / "data"
        self.data.mkdir(parents=True, mode=0o700)
        self.env = dict(os.environ, RECALL_DATA_DIR=str(self.data), RECALL_MODELS_DIR=str(WORK / "models"), RECALL_KEYCHAIN_SERVICE=f"crashtest.drive.{name}", RECALL_TEST_HOOKS="1", RECALL_VIDEO_SEGMENT_SECONDS="60")
        config = self.data / "config.json"
        config.write_text(json.dumps({"visualRecord": {"maxFramesPerSecond": 1}}))
        config.chmod(0o600)
        self.log = WORK / name / "app.log"
        self.open()
        for title in ("Start recording", "Done"):
            for _ in range(25):
                said = hands("press", self.pid, title)
                if said.endswith(" 0"):
                    break
                time.sleep(2)
            time.sleep(3)
        self.quit()
        if mode == "on":
            self.save_every_window()
        self.open()
        self.command("call-mode", "on")

    @property
    def pid(self):
        return self.process.pid

    def open(self):
        with open(self.log, "a") as out:
            self.process = subprocess.Popen([str(APP / "RecallApp")], env=self.env, stdin=subprocess.DEVNULL, stdout=out, stderr=out)
        time.sleep(10)

    def command(self, *words):
        code, text, _ = run(APP / "recall", *words, env=self.env, limit=40)
        note("  COMMAND", *words, code, text.replace("\n", " ")[:120])
        return code == 0

    def quit(self):
        run(APP / "recall", "quit", env=self.env)
        self.wait(45)

    def wait(self, limit):
        try:
            self.process.wait(limit)
            return True
        except subprocess.TimeoutExpired:
            self.process.kill()
            try:
                self.process.wait(20)
            except subprocess.TimeoutExpired:
                note("  RECALL STAYS after the kill")
            return False

    def save_every_window(self):
        file = self.data / "control.json"
        state = json.loads(file.read_text())
        state["visualTrial"] = {**(state.get("visualTrial") or {}), "saveEveryWindow": True}
        for target, content in ((self.data / "record-choice.json", {"choice": "everyWindow"}), (file, state)):
            part = target.with_suffix(".part")
            part.write_text(json.dumps(content))
            part.chmod(0o600)
            part.replace(target)

    def control(self):
        try:
            return json.loads((self.data / "control.json").read_text())
        except (OSError, ValueError):
            return {}

    def saves_every_window(self):
        return (self.control().get("visualTrial") or {}).get("saveEveryWindow") is True

    def when(self, name):
        try:
            return (self.data / name).stat().st_mtime
        except OSError:
            return 0

    def video(self):
        try:
            state = json.loads((self.data / "app-status.json").read_text())
        except (OSError, ValueError):
            return "no status"
        lines = [line.replace("\n", " ")[:200] for line in state.get("sources") or []]
        return next((line for line in lines if line.startswith("Visual record")), "Visual record: nothing said")

    def kept(self):
        found = re.search(r"recording.* (\d+) frames? kept", self.video())
        return int(found[1]) if found else None

    def wait_until_filming(self, limit=90):
        began = time.time()
        while time.time() - began < limit and self.process.poll() is None:
            if (self.kept() or 0) > 3:
                return True
            time.sleep(1)
        return False

    def reply(self):
        words = hands("reply", self.pid).split()
        return words[1:2] == ["true"]

    def top(self, name):
        note("  TOP", name, hands("top", self.pid))

    def saved(self, since, until, *more):
        code, text, _ = run(READER, "debug", "saved-times", *more, since, until, env=self.env, limit=300)
        rows = [line.split() for line in text.splitlines()]
        if code != 0 or rows[-1:] != [["ALL"]]:
            note("  THE READER FAILED", code, text[-200:])
            return None
        return rows

    def history(self, since):
        code, text, took = run(APP / "recall", "search", "--mode", "keyword", "gardens", env=self.env, limit=30)
        rows = self.saved(since, time.time(), "--open") or []
        opened = next((row[1:] for row in rows if row[0] == "OPENED"), ["0", "0"])
        check(f"{self.name}: what was saved before can be searched and opened", code == 0 and "gardens" in text and opened[0] == opened[1] and opened[0] != "0", f"search {took:.1f} s, videos {opened}")


def holds(recall):
    file = WORK / "threads.txt"
    quietly("sudo", "/bin/rm", "-f", file)
    run("sudo", "/usr/bin/sample", recall.pid, "1", "-mayDie", "-file", file, limit=60)
    text = file.read_text(errors="replace") if file.exists() else ""
    if not text:
        note("  NO THREADS")
        return None
    found, others, label = [], [], ""
    for line in text.splitlines():
        head = re.match(r"\s+\d+ Thread_\S+(.*)", line)
        if head:
            label = head[1].split(":")[-1].strip().split("  ")[0] or "no name"
        elif "proc_pidpath" in line and label not in found:
            found.append(label)
        elif re.search(r"\b(stat|open|access|getattrlist|realpath|__proc_info)\b", line) and label not in others:
            others.append(label)
    if not found and others:
        note("  OTHER QUESTIONS", others)
    return found


class Scene:
    def __init__(self, kind, mode, number):
        self.kind, self.mode, self.name, self.marks = kind, mode, f"{number}-{kind}-{mode}", {}

    def mark(self, name, at=None):
        self.marks[name] = at or time.time()
        note("  AT", name, round(self.marks[name] - self.marks["began"], 1))

    def play(self):
        note("SCENE", self.name)
        self.marks["began"] = time.time()
        self.closed, self.replies, self.ready, self.before = [], None, False, {}
        talk()
        quietly("/usr/bin/open", "-g", WORK / "Clock.app")
        terminal()
        self.recall = recall = Recall(self.name, self.mode)
        recall.name = self.name
        if not check(f"{self.name}: video starts", recall.wait_until_filming(), recall.video()):
            return
        self.stay = None
        if self.kind != "plain" and not check(f"{self.name}: the drive is there", mount()):
            return
        if self.kind == "front":
            quietly("/usr/bin/open", "-g", DRIVE / "Drive.app")
            self.stay, _ = start_late()
        if self.kind == "swap" and not self.choose_every():
            return
        quietly("/usr/bin/open", "-a", "Terminal")
        self.mark("ready")
        time.sleep(30 if self.kind in ("front", "late") else 70)
        if self.kind == "plain":
            self.ready = True
            self.do_rest()
            self.do_end()
            return
        if self.kind == "front":
            if not check(f"{self.name}: the drive is cut off", cut()):
                return
            self.mark("cut")
            if check(f"{self.name}: the path is away", silent_after(self.stay.pid) is not None):
                self.mark("away_path")
                self.ready = True
                self.do_front()
            return
        if not check(f"{self.name}: the scene is ready", any(self.meet() for _ in range(3))):
            return
        self.mark("held")
        self.ready = True
        recall.history(self.marks["began"])
        check(f"{self.name}: Recall replies", recall.reply())
        getattr(self, "do_" + self.kind)()

    def choose_every(self):
        recall = self.recall
        note(" ", hands("menu", recall.pid, "Choose What to Record…"))
        time.sleep(3)
        note(" ", hands("press", recall.pid, EVERY))
        time.sleep(2)
        note(" ", hands("press", recall.pid, "Record Them Too"))
        time.sleep(3)
        return check(f"{self.name}: every window was chosen by a click", recall.saves_every_window() and recall.wait_until_filming())

    def meet(self):
        recall, silent = self.recall, None
        began = time.time()
        os.kill(recall.pid, signal.SIGSTOP)
        try:
            self.stay, shown = start_late()
            if shown and cut():
                self.mark("cut")
                silent = silent_after(self.stay.pid)
        finally:
            os.kill(recall.pid, signal.SIGCONT)
        self.mark("met")
        note("  RECALL STOOD STILL", round(time.time() - began, 1), "s, window", shown, "no answer from", silent)
        if silent is not None and self.wait_until_ready():
            return True
        connect()
        time.sleep(10)
        stop(self.stay)
        self.stay.wait(20)
        time.sleep(5)
        return False

    def wait_until_ready(self):
        for _ in range(3):
            time.sleep(4)
            first, kept = holds(self.recall), self.recall.kept()
            time.sleep(8)
            second, after = holds(self.recall), self.recall.kept()
            both = [label for label in first or [] if label in (second or [])]
            note("  WAITS", both, "windows", hands("shows", "Late"), "kept", kept, after)
            if both:
                return True
        return False

    def watch(self, seconds, every=15):
        until = time.time() + seconds
        while time.time() < until:
            note("  SAYS", round(time.time() - self.marks["began"]), self.recall.video()[:110])
            self.recall.top(round(time.time() - self.marks["began"]))
            time.sleep(every)

    def back(self, name="back"):
        if self.kind not in ("front", "away") and self.recall.process.poll() is None:
            self.waits_at_back = holds(self.recall)
            note("  WAITS BEFORE THE DRIVE IS BACK", self.waits_at_back)
        connect()
        self.mark(name)

    def click(self, title, name, file=None):
        before = self.recall.when(file) if file else 0
        asked = time.time()
        said = hands("menu", self.recall.pid, title)
        note(" ", said)
        if file:
            for _ in range(100):
                if self.recall.when(file) > before:
                    break
                time.sleep(0.1)
            changed = self.recall.when(file)
            if not check(f"{self.name}: {name} was received", changed > before, f"after {changed - asked:.1f} s"):
                return False
            self.mark(name, changed)
        else:
            pressed = re.search(r" at (\d+\.\d+)$", said)
            self.mark(name, float(pressed[1]) if pressed else asked)
            return check(f"{self.name}: {name} was pressed", pressed is not None)
        return True

    def do_still(self):
        self.watch(230)
        self.back()
        time.sleep(45)

    def look_before(self, name):
        recall = self.recall
        was_at_rest = recall.control().get("paused") is True
        if was_at_rest:
            recall.command("resume")
        since, kept = time.time(), recall.kept()
        time.sleep(10)
        rows, after = recall.saved(self.marks["began"], time.time() + 5) or [], recall.kept()
        self.before[name] = {
            "was_at_rest": was_at_rest,
            "at_rest": recall.control().get("paused") is True,
            "pictures": after - kept if None not in (kept, after) else 0,
            "texts": sum(row[0] == "TEXT" and max(map(float, row[1:])) >= since for row in rows),
            "sounds": sum(row[0] == "SOUND" and float(row[2]) >= since for row in rows),
        }
        if self.kind not in ("front", "plain"):
            self.before[name]["waits"] = holds(recall)

    def look_during(self, name):
        if name in self.before:
            self.before[name]["at_rest_during"] = self.recall.control().get("paused") is True

    def do_rest(self):
        self.look_before("rest")
        if not self.click("Pause Recording", "rest", "control.json"):
            return
        check(f"{self.name}: it is at rest", self.recall.control().get("paused") is True)
        time.sleep(12)
        self.recall.top("at rest")
        time.sleep(10)
        if self.stay:
            self.back()
            time.sleep(35)
        if self.click("Resume Recording", "again", "control.json"):
            self.closed.append(("rest", "again"))
            time.sleep(40)

    def do_late(self):
        self.do_end()

    def do_end(self):
        self.look_before("end")
        if not self.click("Quit Recall", "end"):
            self.ready = False
            return
        left = self.recall.wait(120)
        self.mark("gone")
        self.ended = [round(self.marks["gone"] - self.marks["end"], 1), left]
        first = self.recall.saved(self.marks["began"], time.time() + 600)
        time.sleep(10)
        second = self.recall.saved(self.marks["began"], time.time() + 600)
        self.grew = None if first is None or second is None else len(second) - len(first)
        check(f"{self.name}: Recall ended by itself", left, f"after {self.marks['gone'] - self.marks['end']:.1f} s")
        self.recall.history(self.marks["began"])
        if self.stay:
            self.back()
            time.sleep(10)
            self.mark("opened")
            self.recall.open()
            self.closed.append(("end", "opened"))
            check(f"{self.name}: video starts again", self.recall.wait_until_filming())
            time.sleep(20)
        else:
            self.closed.append(("end", "done"))

    def do_swap(self):
        recall = self.recall
        self.look_before("swapped")
        before = recall.when("record-choice.json")
        note(" ", hands("press", recall.pid, LEAVE_OUT))
        time.sleep(1)
        changed = recall.when("record-choice.json")
        if not check(f"{self.name}: the other choice was received", changed > before and not recall.saves_every_window()):
            return
        self.mark("swapped", changed)
        time.sleep(25)
        recall.top("after the choice")
        note("  SAYS", recall.video()[:110])
        self.back()
        self.closed.append(("swapped", "back"))
        time.sleep(45)

    def do_leave(self):
        self.look_before("left")
        self.lock("left")
        time.sleep(25)
        self.look_during("left")
        self.back()
        time.sleep(25)
        if self.unlock("left", "returned"):
            time.sleep(40)

    def lock(self, name):
        words = hands("leave").split()
        if check(f"{self.name}: the screen is locked", words[1:2] not in ([], ["none"]), " ".join(words)):
            self.mark(name, float(words[1]))
            return True
        return False

    def unlock(self, name, following):
        asked = time.time()
        if not can_return or not check(f"{self.name}: the screen is unlocked", come_back()):
            self.closed.append((name, "done"))
            return False
        self.mark(following, asked)
        self.closed.append((name, following))
        return True

    def do_away(self):
        for name, command, limit in (("the way Finder does it", (HANDS, "eject", DRIVE), 40), ("by diskutil", ("/usr/sbin/diskutil", "unmount", DRIVE), 40), ("by diskutil with force", ("/usr/sbin/diskutil", "unmount", "force", DRIVE), 60)):
            code, text, took = run(*command, limit=limit)
            there = mounted()
            note("  AWAY", name, "answer", code, f"{took:.1f} s", "still there" if there else "gone", text.splitlines()[-1][:100] if text else "")
            if not there:
                self.mark("away")
                break
        note("  THE PROGRAM", "runs" if self.stay.poll() is None else "ended", run(TOOL, "ask", self.stay.pid, limit=10)[1])
        self.watch(45)
        self.back()

    def do_front(self):
        recall, program = self.recall, pid_of("Drive")
        check(f"{self.name}: the app of the drive runs", program > 0)
        for way in ("soft", "hard"):
            asked = time.time()
            note(" ", hands("end", program, way))
            for _ in range(100):
                if program and quietly("/bin/kill", "-0", program) != 0:
                    break
                time.sleep(0.1)
            gone = quietly("/bin/kill", "-0", program) != 0
            note("  THE APP", way, "gone" if gone else "still there", f"after {time.time() - asked:.1f} s")
            if gone:
                break
        self.mark("ended")
        self.replies = []
        poller = threading.Thread(target=self.poll, daemon=True)
        poller.start()
        self.look_before("rest")
        before, asked = recall.when("control.json"), time.time()
        press = subprocess.Popen([str(HANDS), "menu", str(recall.pid), "Pause Recording"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        while time.time() - asked < 20 and not (recall.when("control.json") > before and recall.control().get("paused") is True):
            time.sleep(0.1)
        received = recall.control().get("paused") is True
        note("  THE CLICK", "received" if received else "not received", f"after {time.time() - asked:.1f} s")
        self.received = received
        if received:
            self.mark("rest", recall.when("control.json"))
            time.sleep(10)
            self.mark("again")
            self.closed.append(("rest", "again"))
            recall.command("resume")
        else:
            press.kill()
            self.mark("not_received", asked)
        if can_return:
            self.look_before("left")
        if can_return and self.lock("left"):
            time.sleep(12)
            self.look_during("left")
            if not self.unlock("left", "returned"):
                return
            recall.command("call-mode", "on")
        self.look_before("told")
        asked = time.time()
        if recall.command("pause"):
            self.mark("told", max(asked, recall.when("control.json")))
            time.sleep(15)
        self.back()
        time.sleep(10)
        self.mark("resumed")
        self.closed.append(("told", "resumed"))
        recall.command("resume")
        time.sleep(25)

    def poll(self):
        while self.replies is not None and self.recall.process.poll() is None:
            asked = time.time()
            self.replies.append((asked, self.recall.reply()))
            time.sleep(0.5)

    def longest_gap(self):
        longest, since = 0, self.marks.get("ended", 0)
        for at, came in self.replies or []:
            if came:
                longest, since = max(longest, at - since), at
        return max(longest, self.marks["done"] - since)

    def finish(self):
        recall = getattr(self, "recall", None)
        self.mark("done")
        connect()
        time.sleep(4)
        if recall and recall.process.poll() is None:
            note("  AT THE END", recall.video()[:160])
            recall.quit()
        for name in ("Clock", "Terminal"):
            close(name)
        quietly("/usr/bin/pkill", "-KILL", "-f", WORK / "talk.sh")
        close("afplay")
        if getattr(self, "stay", None):
            self.stay.kill()
        close("Drive")
        if mounted():
            quietly("sudo", "/sbin/umount", "-f", DRIVE, limit=30)
        if recall:
            rows = recall.saved(self.marks["began"], time.time() + 5)
            if check(f"{self.name}: what was saved can be read", rows is not None):
                self.count(rows)

    def count(self, rows):
        marks = sorted((at, name) for name, at in self.marks.items())
        pictures = sorted(float(row[2]) for row in rows if row[0] == "PICTURE")
        kinds = {kind: sum(row[1] == kind for row in rows if row[0] == "PICTURE") for kind in ("ordinary", "local")}
        texts = [(float(row[1]), float(row[2])) for row in rows if row[0] == "TEXT"]
        sounds = [(float(row[1]), float(row[2])) for row in rows if row[0] == "SOUND"]
        note("  SAVED", kinds, "texts", len(texts), "sounds", len(sounds))
        for (start, name), (end, following) in zip(marks, marks[1:]):
            inside = lambda at: start < at <= end
            note("  FROM", name, "TO", following, json.dumps({
                "seconds": round(end - start, 1),
                "pictures": sum(map(inside, pictures)),
                "last_picture": max((round(at - start, 2) for at in pictures if inside(at)), default=None),
                "texts": sum(inside(new) for new, _ in texts),
                "texts_updated": sum(inside(updated) and not inside(new) for new, updated in texts),
                "last_text": max((round(max(one) - start, 2) for one in texts if inside(max(one))), default=None),
                "sounds": sum(inside(new) for new, _ in sounds),
                "sound_until": max((round(min(stop, end) - start, 2) for new, stop in sounds if new <= end and stop > start), default=None),
            }))
        videos = [(row[1], float(row[2]), float(row[3])) for row in rows if row[0] == "VIDEO"]
        unread = sum(kind == "unread" for kind, _, _ in videos)
        for kind, start, end in videos:
            note("  VIDEO", kind, round(start - self.marks["began"], 1), round(end - self.marks["began"], 1))
        found = {"scene": self.name, "ready": self.ready, "videos": len(videos), "videos_unread": unread, "waits_at_back": getattr(self, "waits_at_back", None), "unclear": ["video"] * (unread > 0), "saved": {"pictures": len(pictures), "texts": len(texts), "sounds": len(sounds)}, "after": {}}
        for closed, opened in self.closed:
            if closed in self.marks and opened in self.marks:
                start, end = self.marks[closed] + LATE, self.marks[opened]
                late = {
                    "pictures": sum(start < at <= end for at in pictures),
                    "texts": sum(any(start < at <= end for at in one) for one in texts),
                    "sounds": sum(new <= end and stop > start for new, stop in sounds),
                }
                at, first = self.marks[closed], self.before.get(closed)
                if first:
                    first["pictures"] = max(first["pictures"], sum(at - 10 <= one <= at for one in pictures))
                    first["texts"] = max(first["texts"], sum(any(at - 10 <= one <= at for one in both) for both in texts))
                    first["sounds"] = max(first["sounds"], sum(new <= at and stop >= at - 10 for new, stop in sounds))
                came = first and first["pictures"] + first["texts"] + first["sounds"] > 0
                if not came or first["at_rest"] or first.get("at_rest_during") or not first.get("waits", True):
                    found["unclear"].append(closed)
                found["after"][closed] = {"late": late, "before": first}
                check(f"{self.name}: nothing from more than {LATE:.0f} s after {closed}", not any(late.values()), json.dumps(late))
        if "gone" in self.marks:
            end, gone, until = self.marks["end"], self.marks["gone"], self.marks.get("opened", self.marks["done"])
            last = lambda times: round(max((at - end for at in times if end < at <= until), default=0), 1)
            found["quit"] = {
                "ended_after": self.ended[0], "by_itself": self.ended[1],
                "pictures_for": last(pictures), "texts_for": last([at for one in texts for at in one]), "sounds_for": last([stop for new, stop in sounds if new <= until]),
                "after_the_end": sum(gone < at <= until for at in pictures) + sum(any(gone < at <= until for at in one) for one in texts) + sum(new <= until and stop > gone for new, stop in sounds),
                "rows_added_after_the_end": self.grew,
            }
        if self.kind == "plain" or not self.ready:
            return self.keep(found)
        start = max(self.marks.get(name, 0) for name in ("back", "again", "opened", "returned", "away", "resumed"))
        start = self.marks.get("away", start)
        after = [at - start for at in pictures if at > start]
        found["goes_on"] = [len(after), round(min(after, default=-1), 1)]
        check(f"{self.name}: video goes on afterwards", len(after) >= 8, f"{len(after)}, first after {min(after, default=-1):.1f} s")
        if self.replies is not None:
            found["received"], found["gap"] = getattr(self, "received", None), round(self.longest_gap(), 1)
        self.keep(found)

    def keep(self, found):
        results.append(found)
        note("  FOUND", json.dumps(found))


def too_long(*_):
    raise TimeoutError("this scene took too long")


SHARED = prepare()
note(hands("access"))
can_return = try_the_lock()
signal.signal(signal.SIGALRM, too_long)
signal.alarm(LONGEST)
try:
    it_waits = waits_without_recall()
except Exception:
    it_waits = check("without Recall: ran to its end", False, traceback.format_exc()[-600:])
signal.alarm(0)
seal()
for number, (kind, mode) in enumerate(SCENES if it_waits else [], 1):
    if time.time() - STARTED > LAST_START:
        note("NO TIME LEFT for", number, kind, mode)
        continue
    scene = Scene(kind, mode, number)
    for step in (scene.play, scene.finish):
        signal.alarm(LONGEST)
        try:
            step()
        except Exception:
            check(f"{scene.name}: ran to its end", False, traceback.format_exc()[-600:])
            connect()
        signal.alarm(0)
        seal()
is_sealed = seal()
say("DONE" if is_sealed else "NOT SEALED")
sys.exit(0 if is_sealed else 1)
