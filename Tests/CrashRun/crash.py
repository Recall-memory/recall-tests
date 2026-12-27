import collections, json, os, pathlib, queue, random, re, signal, statistics, subprocess, sys, threading, time

work, app, commit, plan, minutes = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3], sys.argv[4], float(sys.argv[5])
WORK, HELPER, DISPLAY = str(work / "work"), str(work / "helper"), str(work / "display")
CLI, APP = str(app / "Contents/MacOS/recall"), str(app / "Contents/MacOS/RecallApp")
REPORTS = [pathlib.Path.home() / "Library/Logs/DiagnosticReports", pathlib.Path("/Library/Logs/DiagnosticReports")]
NEWER = (CLI, APP)
LIMIT = 2.0
EVERY = plan == "big-every"
PLANT = int(os.environ.get("CRASH_PLANT") or 0)
DRIVER = "AppleVideoToolboxParavirtualizationDriver::"
seed = int(os.environ.get("CRASH_SEED") or int(time.time()))
pick = random.Random(seed)
history, problems, counts = collections.deque(maxlen=14), [], collections.Counter()
children, seen, watch_logs = [], set(), []
started_at = time.time()


def say(*parts):
    print(*parts, flush=True)


def problem(kind, text=""):
    problems.append(kind)
    say(f"PROBLEM {kind} at {time.time() - started_at:.0f} s {str(text)[:700]}")
    say("  LAST " + " > ".join(history))


def run(*command, limit=30, env=None):
    try:
        done = subprocess.run(command, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit)
        return done.returncode, (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return None, f"no answer in {limit} s"


def spawn(*command, log=None):
    out = open(log, "w") if log else subprocess.DEVNULL
    child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=out, stderr=out, start_new_session=True)
    children.append(child)
    return child


def reports():
    return {path for folder in REPORTS if folder.is_dir() for path in folder.iterdir() if path.suffix in (".ips", ".hang", ".spin", ".diag", ".crash")}


def read_reports(final=False):
    for path in sorted(reports() - seen):
        if path.name.startswith(".") and not final:
            continue
        seen.add(path)
        ours = "recall" in path.name.lower() or path.name.lower().startswith("perf")
        if ours and path.suffix in (".hang", ".spin"):
            problem("HANG", f"macOS wrote {path.name}")
            continue
        if not ours:
            counts["other report " + path.name.split("-")[0].split("_")[0]] += 1
            continue
        if path.suffix == ".diag":
            counts["macOS note about heavy use"] += 1
            wanted = ("Event:", "Action taken:", "Writes:", "Writes limit:", "CPU:", "CPU limit:", "Wakeups:", "Wakeups limit:", "Duration:")
            try:
                lines = path.read_text(errors="replace").splitlines()[:60]
            except OSError as error:
                lines = [f"Event: unreadable {error}"]
            say("  HEAVY USE", " | ".join(" ".join(line.split()) for line in lines if line.startswith(wanted))[:500])
            continue
        try:
            head, _, body = path.read_text(errors="replace").partition("\n")
            data = json.loads(body)
            thread = data["threads"][data.get("faultingThread", 0)]
            images = data.get("usedImages", [])
            frames = [f"{frame.get('symbol') or hex(frame.get('imageOffset', 0))} [{images[frame['imageIndex']].get('name', '?')}]" for frame in thread["frames"][:22]]
            problem("CRASH REPORT", f"{path.name} {json.dumps(data.get('exception'))} {json.dumps(data.get('termination'))} {json.dumps(data.get('asi'))}")
            for frame in frames:
                say("   ", frame[:210])
        except (ValueError, KeyError, IndexError, OSError) as error:
            problem("REPORT", f"{path.name} {error}")


def read_hangs(final=False):
    for log in watch_logs:
        text = pathlib.Path(log).read_text() if pathlib.Path(log).exists() else ""
        for line in text.splitlines():
            if (log, line) in seen:
                continue
            seen.add((log, line))
            if line.startswith("HANG"):
                problem("HANG", line)
            elif line.startswith("WATCHED"):
                counts["watched"] += 1
                worst.append(float(line.split("worst ")[1].split()[0]))
                if int(line.split("blind ")[1].split()[0]):
                    counts["watchers without access"] += 1
    for path in sorted(work.glob("hang-*.txt")):
        if path in seen or (not final and time.time() - path.stat().st_mtime < 3):
            continue
        seen.add(path)
        say(f"  SAMPLE {path.name}")
        show_sample(path)


def threads(path, most=170):
    text = path.read_text(errors="replace").split("Call graph:", 1)[-1].split("Total number in stack", 1)[0]
    groups, shown = [], 0
    for line in text.splitlines():
        if " Thread_" in line:
            groups.append([line])
        elif groups:
            groups[-1].append(line)
    for group in groups:
        ours = [line for line in group if "(in RecallApp)" in line]
        for line in [group[0], *ours[:3], *ours[3:][-5:], *group[1:][-3:]]:
            shown += 1
            if shown <= most:
                say("     ", line.strip(" +!:|")[:170])
    say(f"      {len(groups)} threads, {shown} lines")


def show_sample(path):
    lines = path.read_text(errors="replace").split("Call graph:", 1)[-1].splitlines()[1:]
    main = lines[: next((n for n, line in enumerate(lines[1:], 1) if " Thread_" in line), len(lines))]
    ours = [line for line in main if "(in RecallApp)" in line]
    for line in [*main[:1], *ours[:12], "   ...", *main[-6:]]:
        say("   ", line.strip(" +!:|")[:190])


worst = []


class StillThere(Exception):
    pass


class Recall:
    def __init__(self, name, settings):
        self.home = work / name
        self.data = self.home / "data"
        self.data.mkdir(parents=True)
        self.data.chmod(0o700)
        self.env = dict(os.environ, RECALL_DATA_DIR=str(self.data), RECALL_MODELS_DIR=str(work / "models"), RECALL_KEYCHAIN_SERVICE=f"crashtest.{os.getpid()}.{name}", RECALL_TEST_HOOKS="1", RECALL_VIDEO_SEGMENT_SECONDS="30")
        if settings:
            file = self.data / "config.json"
            file.write_text(json.dumps(settings))
            file.chmod(0o600)
        self.process, self.memory, self.starts, self.old = None, [], 0, None
        self.held = False

    def start(self, wait=8, welcome=False):
        self.starts += 1
        self.log = self.home / f"app-{self.starts}.log"
        self.process = subprocess.Popen([APP], env=self.env, stdin=subprocess.DEVNULL, stdout=open(self.log, "w"), stderr=subprocess.STDOUT)
        log = str(work / f"watch-{self.home.name}-{self.starts}.log")
        watch_logs.append(log)
        spawn(HELPER, "watch", str(self.process.pid), str(LIMIT), str(work), log=log)
        time.sleep(wait)
        if wait >= 5 and not welcome:
            self.opened()

    def opened(self, limit=30):
        began = time.time()
        while time.time() - began < limit and self.alive():
            state = self.state()
            if state.get("pid") == self.process.pid and state.get("databaseOpen"):
                self.check_old()
                look_again_after_start(self)
                return
            time.sleep(0.5)
        if not self.alive():
            return
        state = self.state()
        problem("HISTORY NOT OPEN", json.dumps({key: state.get(key) for key in ("pid", "state", "message", "databaseOpen")}) + f" started {self.process.pid}")

    def remember_old(self):
        now = time.time()
        stamp = lambda days: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - days * 86400))
        self.range = [stamp(32), stamp(30)]
        self.whole = ["2020-01-01T00:00:00Z", stamp(1 / 6)]
        self.all = self.rows(*self.whole)
        self.old = self.rows(*self.range)
        say("  OLD ROWS", self.old, "between", *self.range, "all before the test", self.all)
        if not self.old or not self.old[0]:
            problem("NO OLD ROWS TO WATCH", self.old)

    def check_old(self):
        if not self.old:
            return
        now = self.rows(*self.range)
        counts["old rows checked"] += 1
        if now is None:
            problem("CANNOT COUNT OLD ROWS")
        elif now[0] != self.old[0]:
            problem("OLD HISTORY CHANGED", f"{self.old} is now {now}")
            self.old = now

    def check_all(self):
        if not self.old:
            return
        now = self.rows(*self.whole)
        say("  ALL OLD ROWS", self.all, "now", now)
        if not now or not self.all or now[0] != self.all[0]:
            problem("OLD HISTORY CHANGED", f"all {self.all} is now {now}")

    def cli(self, *parts, limit=60):
        code, text = run(CLI, *parts, limit=limit, env=self.env)
        if code is None:
            problem("NO ANSWER", "recall " + " ".join(parts))
        elif code < 0:
            problem("COMMAND CRASHED", f"recall {' '.join(parts)} signal {-code}")
        elif code:
            counts[f"exit {code}: recall {' '.join(parts[:3])}"] += 1
            if "did not answer" in text:
                problem("APP DID NOT ANSWER", f"recall {' '.join(parts)}: {text[-200:]}")
        return code, text

    def alive(self):
        return self.process is not None and self.process.poll() is None

    def ended(self, expected):
        code = self.process.returncode
        if not expected:
            tail = self.log.read_text(errors="replace").strip()[-500:].replace("\n", " | ")
            problem("ENDED BY ITSELF", f"code {code} {tail}")

    def quit(self, how="quit", limit=45):
        if not self.alive():
            self.ended(False)
            return
        began, asked, delivered, sampler, stopping = time.time(), None, True, None, []
        if how == "quit":
            asked = subprocess.Popen([CLI, "quit"], env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        elif how == "menu":
            delivered = menu(self, "Quit Recall", pressed=True)
        else:
            self.process.send_signal(signal.SIGKILL if how == "kill" else signal.SIGTERM)
        sampled = None
        if PLANT and how in ("quit", "menu") and len(quits) >= PLANT and not counts["planted stuck quit"]:
            counts["planted stuck quit"] += 1
            time.sleep(0.02)
            self.process.send_signal(signal.SIGSTOP)
            say(f"  PLANTED a stuck quit by {how}, pid {self.process.pid}")
        while self.process.poll() is None and time.time() - began < limit and delivered:
            if asked and asked.poll() is not None and time.time() - began > 3:
                delivered = "not running" not in asked.stdout.read()
                asked = None
                continue
            if sampled is None and time.time() - began > 5:
                sampled = work / f"slow-quit-{self.process.pid}.txt"
                stopping = self.state().get("sources") or []
                sampler = spawn("/usr/bin/sample", str(self.process.pid), "1", "-file", str(sampled))
            time.sleep(0.1)
        took = time.time() - began
        if sampler:
            try:
                sampler.wait(20)
            except subprocess.TimeoutExpired:
                sampler.kill()
        if not delivered:
            counts[f"{how} did not reach the app"] += 1
            self.process.send_signal(signal.SIGTERM)
            try:
                self.process.wait(limit)
            except subprocess.TimeoutExpired:
                problem("DID NOT QUIT", f"term after {how}, {limit} s, pid {self.process.pid}")
                self.look(f"term after {how}, before the force-quit")
                self.force()
        elif self.process.poll() is None:
            problem("DID NOT QUIT", f"{how} after {limit} s, pid {self.process.pid}")
            self.look(f"{how}, before the force-quit")
            if sampled and sampled.exists():
                show_sample(sampled)
            self.force()
        elif took > 5:
            counts[f"slow quit by {how}"] += 1
            if took > 20:
                problem("SLOW QUIT", f"{how} {took:.1f} s")
            say(f"  SLOW QUIT by {how} {took:.1f} s, run {self.starts}, last {' > '.join(list(history)[-4:])}")
            if sampled and sampled.exists() and counts["slow quits shown"] < 4:
                counts["slow quits shown"] += 1
                show_sample(sampled)
        if asked:
            try:
                text = asked.communicate(timeout=30)[0]
                if took > 5:
                    say("  RECALL SAID", text.strip()[-300:].replace("\n", " | "))
            except subprocess.TimeoutExpired:
                problem("NO ANSWER", "recall quit")
                asked.kill()
        code = self.process.returncode or 0
        if how != "kill" and code < 0 and code not in (-signal.SIGKILL, -signal.SIGTERM):
            problem("CRASHED WHILE QUITTING", f"{how} signal {-code}")
        quits.append(took)
        if how != "kill":
            self.steps(how, took)
        for line in stopping if took > 5 else []:
            say("    AT 5 S", line.replace("\n", " ")[:200])
        quit_after_call(self, how, began, took)
        if self.held and plan != "quits":
            raise StillThere(self)

    def quit_log(self):
        found = re.findall(r"QUITLOG ([\d.]+) (.*)", self.log.read_text(errors="replace"))
        asked = [n for n, (_, words) in enumerate(found) if words == "quit asked"]
        return [(float(at), words) for at, words in found[asked[-1]:]] if asked else []

    def steps(self, how, took):
        log = self.quit_log()
        at = {words: moment for moment, words in log}
        last = log[-1][1] if log else "nothing"
        begun, idle = at.get("quit asked"), at.get("all parts idle")
        closed = at.get("remote access closed true", at.get("remote access closed false"))
        if None not in (begun, idle, closed):
            steps.append((idle - begun, max(0, closed - max(idle, begun)), closed - begun))
        else:
            counts["quits without every step"] += 1
        if took > 5:
            shown = f"parts idle after {idle - begun:.2f} s, then {closed - idle:.3f} s for remote access" if None not in (begun, idle, closed) else "not every step was reached"
            say(f"  QUIT STEPS by {how} {took:.1f} s: {shown}, last step {last}")

    def processes(self, moment):
        pid = str(self.process.pid)
        for line in run("/bin/ps", "-axo", "pid,ppid,stat,wchan,etime,command")[1].splitlines():
            if pid in line.split()[:2] or any(name in line for name in ("index worker", "recall quit", "replayd", "WindowServer", "VTEncoder", "VTDecoder", "coreaudiod")):
                say(f"    PROCESS {moment}", line.strip()[:170])

    def look(self, label):
        folder = work / "stuck"
        folder.mkdir(exist_ok=True)
        pid, name = str(self.process.pid), f"{len(quits)}-{int(time.time())}"
        counts["looked at a stuck quit"] += 1
        say(f"  LOOK {label}, at {time.time():.1f}, {len(quits)} quits and kills before, pid {pid}, load {os.getloadavg()[0]:.1f}")
        self.processes("now")
        file = self.data / "app-status.json"
        if file.exists():
            say(f"    STATE written {time.time() - file.stat().st_mtime:.0f} s ago")
        for line in self.state().get("sources") or []:
            say("     ", line.replace("\n", " ")[:170])
        for line in [line for line in self.log.read_text(errors="replace").splitlines() if "QUITLOG" in line][-32:]:
            say("     ", line[:170])
        path = folder / f"sample-{name}.txt"
        run("/usr/bin/sample", pid, "1", "-file", str(path), limit=25)
        if path.exists():
            threads(path)
        for other in ("replayd", "WindowServer", "VTEncoderXPCService"):
            found = run("/usr/bin/pgrep", "-x", other)[1].split()
            if found:
                path = folder / f"{other}-{name}.txt"
                run("/usr/bin/sudo", "-n", "/usr/bin/sample", found[0], "1", "-file", str(path), limit=25)
        self.proof(name)

    def kernel(self, name, whole=False):
        dump = work / "stuck" / f"spindump-{name}.txt"
        target = ["/usr/sbin/spindump", "-notarget", "1", "10"] if whole else ["/usr/sbin/spindump", str(self.process.pid), "1", "10", "-onlyTarget"]
        code, text = run("/usr/bin/sudo", "-n", *target, "-file", str(dump), limit=60)
        run("/usr/bin/sudo", "-n", "/bin/chmod", "a+r", str(dump))
        say(f"    SPINDUMP {code} {dump.name if dump.exists() else text[-200:]}")
        return dump

    def proof(self, name):
        pid = self.process.pid
        log = self.quit_log()
        finished = bool(log) and log[-1][1] == "leaving"
        view, looks, others, began = "none", 0, 0, time.time()
        while looks < 25 and others < 5 and time.time() - began < 240:
            looks += 1
            dump = self.kernel(f"{name}-{looks}", whole=looks in (4, 14))
            part = own_part(dump, pid)
            if part:
                view, others = "other", others + 1
                shown = [line for line in part if DRIVER in line]
                for line in shown[:4] or [line for line in part if line.strip()[:1] == "*"][-6:]:
                    say("      KERNEL", line.strip()[:200])
                if shown:
                    view = "video driver"
                    break
            if self.process.poll() is not None:
                break
        say(f"  PROOF pid {pid} quit finished {finished}, kernel shows {view}, pictures {looks}, with this process {others}, ended by itself {self.process.poll() is not None}")

    def force(self):
        self.process.kill()
        began = time.time()
        for moment in (1, 5, 30, 60):
            try:
                self.process.wait(max(0.1, moment - (time.time() - began)))
                say(f"  FORCE-QUIT worked after {time.time() - began:.1f} s")
                return
            except subprocess.TimeoutExpired:
                self.processes(f"{moment} s after the force-quit")
        self.held = True
        problem("FORCE-QUIT DID NOT END IT", "60 s")
        self.proof(f"held-{self.process.pid}")

    def state(self):
        try:
            return json.loads((self.data / "app-status.json").read_text())
        except (OSError, ValueError):
            return {}

    def rows(self, since=None, until="2040-01-01T00:00:00Z"):
        since = since or time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(started_at))
        code, text = self.cli("debug", "rows", "--from", since, "--to", until)
        found = [int(word) for word in text.replace(",", "").split() if word.isdigit()]
        return found if code == 0 and len(found) == 3 else None

    def footprint(self):
        text = run("/bin/ps", "-o", "rss=", "-p", str(self.process.pid))[1]
        return int(text) / 1024 if text.isdigit() else 0


    def handles(self):
        pid = str(self.process.pid)
        listed = run("/usr/sbin/lsof", "-nP", "-p", pid)[1].splitlines()
        files = [line for line in listed if len(line.split()) > 3 and line.split()[3][:1].isdigit()]
        media = sum("/media/" in line for line in files)
        return len(files), media, max(0, len(run("/bin/ps", "-M", "-p", pid)[1].splitlines()) - 1)


def own_part(dump, pid):
    if not dump.exists():
        return []
    for part in re.split(r"(?m)^(?=Process: )", dump.read_text(errors="replace"))[1:]:
        lines = part.splitlines()
        if f"[{pid}]" in lines[0]:
            end = next((n for n, line in enumerate(lines) if line.strip() == "Binary Images:"), len(lines))
            return lines[:end]
    return []


quits, steps, calls, after_calls = [], [], [], collections.Counter()
DROPS = ("pause", "delete while open", "delete cut short")


def close_safari():
    run("/usr/bin/pkill", "-x", "Safari")
    for _ in range(20):
        if run("/usr/bin/pgrep", "-x", "Safari")[0] == 1:
            return
        time.sleep(0.25)
    counts["Safari stayed open in a call"] += 1


def audio_line(recall):
    return next((line for line in recall.state().get("sources") or [] if line.startswith("Audio:")), "no audio line")


def call_sound(recall, call):
    code, text = recall.cli("debug", "call-sound", str(call["on"]), str(call["off"] + 1))
    found = re.search(r"CLIPS (\d+) LAST ([\d.]+)", text)
    return (int(found[1]), float(found[2])) if code == 0 and found else None


def local_videos(recall, since, until):
    code, text = recall.cli("debug", "local-videos", str(since), str(until))
    found = re.search(r"LOCAL (\d+) INSIDE (\d+)", text)
    files = [pathlib.Path(path) for path in re.findall(r"(?m)^FILE (.+)$", text)]
    return (int(found[1]), int(found[2]), files) if code == 0 and found else None


def pictures_saved(recall, rows):
    if not EVERY:
        return rows and rows[1]
    found = local_videos(recall, started_at, time.time() + 60)
    return found and found[0]


def setting_on(recall, label):
    read = lambda name: json.loads((recall.data / name).read_text())
    try:
        on = read("control.json")["visualTrial"]["saveEveryWindow"] is True and read("record-choice.json")["choice"] == "everyWindow"
    except (OSError, ValueError, KeyError, TypeError) as error:
        on = repr(error)[:200]
    if on is True:
        say(f"SETTING ON {label}, videos kept local so far {pictures_saved(recall, None)}")
    else:
        problem("SETTING NOT ON", f"{label}: {on}")


def judge_call(recall, call, when):
    found = call_sound(recall, call)
    if found is None:
        verdict = "not readable"
    elif not found[0]:
        verdict = "no clip, computer sound was off" if "system off" in call["audio"] else "NO CLIP"
    elif found[1] >= call["closed"] - 1:
        verdict = "last clip saved"
    else:
        verdict = "LAST CLIP ENDS EARLY"
    dropped = [name for name in call["since"] if name in DROPS]
    if dropped and verdict in ("NO CLIP", "LAST CLIP ENDS EARLY"):
        verdict += ", maybe because of " + dropped[0]
    after = f", last clip ends {found[1] - call['closed']:+.1f} s from the end of the sound" if found and found[0] else ""
    say(f"  CALL SOUND {when}: {verdict}{after}, call open {call['closed'] - call['opened']:.0f} s, player {call['player']}, status in the call: {call['audio'][:120]}")
    return verdict


def quit_after_call(recall, how, began, took):
    if took > 5:
        say(f"  QUIT OVER 5 S by {how} {took:.1f} s, call mode off {began - calls[-1]['off']:.0f} s before" if calls else f"  QUIT OVER 5 S by {how} {took:.1f} s, no call before")
    if not calls:
        return
    call = calls[-1]
    near, slow = began - call["off"] <= 30, took > 5
    kind = "kill" if how == "kill" else "quit"
    if near:
        after_calls[f"{kind} within 30 s"] += 1
        if slow:
            after_calls[f"{kind} within 30 s over 5 s"] += 1
    if call.get("judged"):
        return
    call["judged"] = call["seen"] = True
    if not near and not slow:
        return
    call["asked"] = f"{how}, {began - call['off']:.0f} s after call mode"
    if kind == "kill" or (recall.process.returncode or 0) < 0:
        call["again"], call["kind"] = True, "kill"
        return
    call["kind"] = "quit"
    verdict = judge_call(recall, call, f"after {how} {took:.1f} s, call mode off {began - call['off']:.1f} s before")
    after_calls[f"{kind} {verdict}"] += 1
    call["again"] = verdict != "last clip saved"


def look_again_after_start(recall):
    if calls and calls[-1].pop("again", False):
        after_calls[f"{calls[-1]['kind']}, next start: " + judge_call(recall, calls[-1], "at the start after " + calls[-1]["asked"])] += 1


def menu(recall, title, pressed=False):
    answer = run(HELPER, "menu", str(recall.process.pid), title)[1]
    if answer.endswith(" 0") or pressed and answer.startswith(f"MENU {title} "):
        counts[f"menu {title}"] += 1
        return True
    counts[f"menu {title} not reached"] += 1
    if counts[f"menu {title} not reached"] == 1:
        say("  MENU", title, answer[:200])
    return False


def resumed(recall):
    for state in ("wake", "unlock", "display-wake"):
        recall.cli("debug", "simulate", state)
    recall.cli("resume")


def health(recall, label):
    resumed(recall)
    recall.check_old()
    before, began = recall.rows(), time.time()
    had = pictures_saved(recall, before)
    text = pictures = None
    typed = []
    while time.time() - began < (240 if EVERY else 170) and (text is None or pictures is None):
        run("/usr/bin/open", "-a", "TextEdit", str(work / "note.txt"))
        time.sleep(1)
        typed.append("check" + "".join(pick.choices("bcdfghjklmnpqrstvwxz", k=9)))
        run(HELPER, "type", f"{typed[-1]} budget garden ")
        time.sleep(7)
        now = recall.rows()
        if not (before and now):
            continue
        if text is None and any(word in recall.cli("search", "--mode", "keyword", "--kind", "screen", "--json", word)[1] for word in typed[-3:]):
            text = time.time() - began
        if pictures is None and had is not None and (pictures_saved(recall, now) or 0) > had:
            pictures = time.time() - began
    after, state = recall.rows(), recall.state()
    memory = recall.footprint()
    recall.memory.append(memory)
    what_is_in_memory(recall, memory)
    files, media, threads = recall.handles()
    shown = lambda seconds: "never" if seconds is None else f"{seconds:.0f} s"
    say(f"HEALTH {label} at {time.time() - started_at:.0f} s state {state.get('state')} new text after {shown(text)} new pictures after {shown(pictures)} rows {before} to {after} memory {memory:.0f} MB, open files {files} of them recordings {media}, threads {threads}, run {recall.starts}")
    if EVERY:
        setting_on(recall, label)
    if media > 12:
        problem("RECORDINGS LEFT OPEN", f"{media} of {files} open files")
    if threads > 150:
        problem("MANY THREADS", threads)
    failed = None
    if state.get("state") != "recording":
        failed = "NOT RECORDING"
    elif before is None or after is None:
        failed = "CANNOT COUNT ROWS"
    elif text is None:
        failed = "NO NEW TEXT"
    elif pictures is None:
        failed = "NO NEW PICTURES"
    if failed:
        problem(failed, json.dumps({key: state.get(key) for key in ("state", "message")}))
        say("  FRONT", run("/usr/bin/lsappinfo", "info", "-only", "name", run("/usr/bin/lsappinfo", "front")[1])[1][:120])
        for line in state.get("sources") or []:
            say("   ", line.replace("\n", " ")[:330])
    return state.get("message") != "screen locked"


def what_is_in_memory(recall, memory):
    if memory < 1000 or counts["looked into memory"] > 1:
        return
    counts["looked into memory"] += 1
    pid = str(recall.process.pid)
    say(f"  MEMORY {memory:.0f} MB in run {recall.starts}, pid {pid}, {sum(counts[name] for name in ACTIONS)} steps so far")
    for command in (["/usr/bin/footprint", pid], ["/usr/bin/vmmap", "-summary", pid]):
        text = run("/usr/bin/sudo", "-n", *command, limit=60)[1]
        sizes = [line for line in text.splitlines() if re.search(r"\d\s*(MB|GB|M|G)\b", line)]
        for line in sizes[:24]:
            say("   ", " ".join(line.split())[:170])


def words_found(recall, word):
    return word in recall.cli("search", "--mode", "keyword", "--kind", "screen", "--json", word)[1]


def made_up():
    return "check" + "".join(pick.choices("bcdfghjklmnpqrstvwxz", k=9))


def new_files(folder, since):
    found = []
    for path in folder.rglob("*"):
        try:
            if path.is_file() and path.stat().st_birthtime > since:
                found.append(str(path.relative_to(folder)))
        except OSError:
            continue
    return found


def pause_check(recall, label):
    resumed(recall)
    media, player, note = recall.data / "media", work / "meeting.log", work / f"pause-{made_up()}.txt"
    player.unlink(missing_ok=True)
    note.write_text("Pause\n")
    close_safari()
    recall.cli("call-mode", "on")
    run("/usr/bin/open", str(work / "Meeting.app"))
    time.sleep(16)
    audio = audio_line(recall)
    before = recall.rows()
    pictures = pictures_saved(recall, before)
    if label != "planted":
        recall.cli("pause")
    paused = time.time()
    time.sleep(3)
    mark = int(time.time()) + 1
    word, end = made_up(), time.time() + 32
    while time.time() < end:
        run("/usr/bin/open", "-a", "TextEdit", str(note))
        time.sleep(1)
        run(HELPER, "type", word + " while paused ")
        time.sleep(6)
    state = recall.state().get("state")
    files = new_files(media, paused + 12) + (new_files(recall.data / "coverage/media/local", paused + 12) if EVERY else [])
    early = recall.rows(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(int(paused) + 1)))
    found, playing = words_found(recall, word), player.read_text().strip() if player.exists() else "no note"
    resumed_at = time.time()
    recall.cli("resume")
    after, began, typed = None, time.time(), []
    while after is None and time.time() - began < 120:
        run("/usr/bin/open", "-a", "TextEdit", str(work / "note.txt"))
        time.sleep(1)
        typed.append((made_up(), time.time() - began))
        run(HELPER, "type", typed[-1][0] + " after the pause ")
        time.sleep(7)
        for number, (next_word, at) in enumerate(reversed(typed)):
            if words_found(recall, next_word):
                after = time.time() - began
                say(f"  TEXT AFTER THE PAUSE found at {after:.0f} s, typed at {at:.0f} s, {number} words after it not found")
                break
    if after is None:
        say(f"  TEXT AFTER THE PAUSE none of {len(typed)} words found, rows since the pause ended {recall.rows(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(resumed_at)))}", json.dumps(recall.state().get("sources") or [])[:900])
    time.sleep(max(0, resumed_at + 45 - time.time()))
    audio = audio_line(recall)
    run("/usr/bin/pkill", "-x", "Meeting")
    recall.cli("call-mode", "off")
    kept, end = None, time.time() + 40
    while not (kept and kept[0]) and time.time() < end:
        time.sleep(3)
        kept = call_sound(recall, {"on": resumed_at, "off": time.time()})
    stamp = lambda moment: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(moment))
    rows = recall.rows(stamp(mark), stamp(int(resumed_at)))
    clips = call_sound(recall, {"on": mark, "off": resumed_at - 2})
    videos = local_videos(recall, mark, resumed_at - 1) if EVERY else (0, 0, [])
    result = f"{label}: state {state}, new rows {rows} from {mark - paused:.0f} s on, {early} from the first second on, saved late {len(files)} files, call clips {clips and clips[0]}, typed word found {found}; before it rows {before}, player {playing}; after it text again {f'{after:.0f} s' if after else 'never'}, call clips {kept and kept[0]}; {audio[:90]}"
    if EVERY:
        result += f"; videos kept local before it {pictures}, in the pause {videos and videos[0]}"
    if rows is None or clips is None or videos is None:
        problem("PAUSE CHECK NOT READABLE", result)
    elif any(rows) or clips[0] or videos[0] or found:
        problem("PAUSE KEPT RECORDING", result + " " + " ".join(files[:4]))
    elif state != "paused" or after is None or "playing true" not in playing.lower() or not (before and before[0] and pictures):
        problem("PAUSE CHECK PROVES NOTHING", result)
    else:
        say("PAUSE CHECK HELD", result, "" if kept and kept[0] else "SOUND NOT PROVEN, no clip after the pause")


class Tools:
    def __init__(self, recall):
        self.process = subprocess.Popen([CLI, "mcp"], env=recall.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.lines, self.number = queue.Queue(), 0
        threading.Thread(target=lambda: [self.lines.put(line) for line in self.process.stdout], daemon=True).start()
        self.ask("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "claude-ai", "version": "1"}})
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    def send(self, message):
        self.process.stdin.write(json.dumps(message) + "\n")
        self.process.stdin.flush()

    def ask(self, method, params):
        self.number += 1
        self.send({"jsonrpc": "2.0", "id": self.number, "method": method, "params": params})
        end = time.time() + 90
        while True:
            answer = json.loads(self.lines.get(timeout=max(0.1, end - time.time())))
            if answer.get("id") == self.number:
                return answer

    def call(self, name, arguments):
        answer = self.ask("tools/call", {"name": name, "arguments": arguments})
        result = answer.get("result") or {}
        return "\n".join(part.get("text", "") for part in result.get("content") or []) or json.dumps(answer), bool(result.get("isError") or "error" in answer)

    def close(self):
        try:
            self.process.stdin.close()
            self.process.wait(10)
        except (OSError, subprocess.TimeoutExpired):
            self.process.kill()


FILL_WORDS = "plan garden budget supplier delivery office travel repair contract design launch meeting invoice survey hotel training schedule customer report price".split()
FILL_TITLE = re.compile(rf"\b(?:{'|'.join(FILL_WORDS)}) (?:{'|'.join(FILL_WORDS)}) (\d+)\b")


def is_hidden(item):
    return item // 9 % 6 == 4 or item // 9 % 6 == 1 and item % 20 == 0


def hidden_in(text, asked=()):
    found = [word for word in ("test.example.hidden", "hidden.example", "veilword") if word in text]
    found += ["Chat"] if re.search(r"\bChat\b", text) else []
    found += [f"title {number}" for number in FILL_TITLE.findall(text) if int(number) % 6 == 4]
    return found + [f"item {number}" for number in re.findall(r"(?:\\n|\b)item (\d+)\b", text) if is_hidden(int(number)) and int(number) not in asked]


def shown_in(text):
    return {int(number) for number in FILL_TITLE.findall(text) if int(number) % 6 != 4}


def hidden_check(recall, label, count):
    step = 60 * 86400 / count
    newest = count - int(8 * 3600 / step)
    blocks = [block for block in range(newest // 9, newest // 9 - 60, -1)]
    hidden, open_ones = [block for block in blocks if block % 6 == 4][:5], [block for block in blocks if block % 6 in (0, 2)][:5]
    host = next(index for index in range(newest, 0, -1) if index // 9 % 6 == 1 and index % 20 == 0)
    stamp = lambda index: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(recall.filled - 1800 - step * (count - index)))
    span = {"since": stamp(newest - 330), "until": stamp(newest)}
    wanted = [block * 9 + 4 for block in hidden] + [host]
    code, there = recall.cli("debug", "made-up-pages", *map(str, wanted), limit=120)
    own = sum(bool(re.search(rf"(?m)^PAGE {item} .*(test\.example\.hidden|hidden\.example)", there)) for item in wanted) if code == 0 else 0
    leaks = []
    for item in wanted:
        found = hidden_in(recall.cli("search", "--mode", "keyword", "--json", f"item {item}")[1], [item])
        leaks += [f"recall search item {item}: {found[:3]}"] if found else []
    try:
        tools = Tools(recall)
    except (queue.Empty, OSError, ValueError) as error:
        problem("HIDDEN CHECK PROVES NOTHING", f"{label}: the AI tools did not start, {error!r}")
        return
    seen, answers, errors = set(), len(wanted), []
    try:
        asked = [("search", {"q": f"item {block * 9 + 4}", "format": kind, "limit": 20}) for block in hidden + open_ones for kind in ("json", "lines", "compact", "evidence")]
        asked += [("search", {"q": f"item {host}", "limit": 20}), ("search", {"q": "budget garden", "limit": 100}), ("search", {"q": "budget garden", "app": "test.example.hidden", "limit": 50}), ("search", {"q": "budget", "group": "day"})]
        asked += [("search", {"q": "supplier delivery", "limit": 100, **span}), ("ask", {"q": f"What did I read about item {hidden[0] * 9 + 4}?"}), ("ask", {"q": "What did I read about the garden budget?", **span})]
        asked += [("get_timeline", {**span, "limit": 1000}), ("get_transcript", span), ("get_web_searches", {**span, "limit": 100}), ("get_recent_activity", span), ("get_recent_activity", {**span, "format": "compact"})]
        asked += [("get_digest", {"date": time.strftime("%Y-%m-%d", time.localtime(recall.filled - 1800 - step * (count - newest)))}), ("get_current_context", {}), ("get_recent_errors", span), ("get_open_threads", {})]
        for name, arguments in asked:
            try:
                text, failed = tools.call(name, arguments)
            except (queue.Empty, OSError, ValueError) as error:
                text, failed = repr(error), True
            answers += 1
            if failed:
                errors.append(f"{name} {json.dumps(arguments)[:80]}: {text[:120]}")
            found = hidden_in(text, [int(number) for number in re.findall(r"item (\d+)", json.dumps(arguments))])
            if found:
                leaks.append(f"{name} {json.dumps(arguments)[:90]}: {found[:3]}")
            seen |= {(name, block) for block in shown_in(text)}
    finally:
        tools.close()
    by_tool = collections.Counter(name for name, _ in seen)
    proven = {block for name, block in seen if name == "search"} >= set(open_ones) and by_tool["get_timeline"] and own == len(hidden) + 1
    result = f"{label}: {answers} answers, {len(errors)} errors, not hidden and shown {dict(by_tool)}, hidden pages really in the history {own} of {len(hidden) + 1}"
    for error in errors[:6]:
        say("  TOOL ERROR", error.replace("\n", " "))
    if leaks:
        problem("HIDDEN SHOWN IN AN ANSWER", f"{result}: {len(leaks)} answers, {leaks[:3]}")
    elif not proven or errors:
        problem("HIDDEN CHECK PROVES NOTHING", result)
    else:
        say("HIDDEN CHECK CLEAN", result)


def questions(when):
    found = sorted(run(WORK, "asks")[1].splitlines())
    if found != questions.before:
        problem("MACOS ASKS", f"{when}: {found}, before the test {questions.before}")
        questions.before = found


questions.before = []
RECORDER, windows_log, windows_read = str(work / "system-windows"), work / "system-windows.log", 0


def record_system_windows():
    say("SYSTEM WINDOWS BEFORE THE CHECK", sorted(run(WORK, "asks")[1].splitlines()))
    kept = pathlib.Path(os.environ.get("RUNNER_TEMP") or "/nowhere") / "kept"
    folder = kept if kept.is_dir() else work / "stuck"
    folder.mkdir(exist_ok=True)
    recorder = spawn(RECORDER, "record-system-windows", str(folder), log=str(windows_log))
    check_system_windows(recorder, "at the start")
    return recorder


def check_system_windows(recorder, when):
    def found(kind, wanted=lambda event: True):
        return next((event for event in window_events()[old:] if event["event"] == kind and wanted(event)), None)

    old, end = 0, time.time() + 20
    while time.time() < end and not found("RECORDING"):
        time.sleep(0.5)
    ready, old = found("RECORDING") is not None, len(window_events())
    say(" ", run(RECORDER, "test-notice")[1])
    end, notice, closed = time.time() + 40, None, None
    while time.time() < end and not closed and recorder.poll() is None:
        time.sleep(1)
        notice = found("DETAILS", lambda event: "Recorder check" in json.dumps(event["text"]))
        closed = notice and found("CLOSED", lambda event: event["id"] == notice["id"])
    picture = notice and notice.get("picture", "none") != "none"
    good = ready and closed and (picture or when != "at the start")
    say(f"SYSTEM WINDOW CHECK {when}", "works" if good else f"FAILED, ready {ready}, running {recorder.poll() is None}, seen {bool(notice)}, closed {bool(closed)}, picture {bool(picture)}")


def attempt(work, *parts):
    try:
        return work(*parts)
    except Exception as error:
        say("SYSTEM WINDOWS FAILED", work.__name__, repr(error)[:300])


def window_events():
    events = []
    for line in windows_log.read_text(errors="replace").split("\n")[:-1] if windows_log.exists() else []:
        try:
            events.append(json.loads(line))
        except ValueError:
            events.append({"event": "UNREADABLE", "time": time.time(), "id": 0, "text": [line[:300]]})
    return events


def system_windows():
    global windows_read
    events = window_events()
    for event in events[windows_read:]:
        at = event["time"] - started_at
        before = [step for step in history if float(step.rsplit("@", 1)[-1]) <= at] if all("@" in step for step in history) else list(history)
        clock = time.strftime("%H:%M:%S", time.gmtime(event["time"]))
        if event["event"] == "RECORDING":
            continue
        details = " ".join(f"{key} {json.dumps(event[key])}" for key in ("owner", "name", "picture", "bounds", "text") if key in event)
        say(f"  SYSTEM WINDOW {event['event']} at {at:.0f} s, {clock} UTC, id {event['id']} {details}"[:3000])
        say("    STEPS BEFORE " + " > ".join(before[-4:]))
    windows_read = len(events)


def rate(recall):
    before = recall.rows()
    time.sleep(12)
    after = recall.rows()
    return [new - old for new, old in zip(after, before)] if before and after else None


def search(recall):
    if not menu(recall, "Search Recall"):
        return
    time.sleep(1)
    run(HELPER, "type", pick.choice(["budget garden", "supplier", "delivery office price", "health check", "zzqx"]))
    time.sleep(pick.uniform(0.2, 2))
    run(HELPER, "keys", pick.choice(["return", "down,down,return", "down,return"]))


def act(recall, name):
    if calls:
        if not calls[-1].get("seen") and time.time() - calls[-1]["off"] > 10 and not name.startswith("quit") and name != "delete cut short":
            calls[-1]["seen"] = True
            after_calls["no quit: " + judge_call(recall, calls[-1], f"before {name}, no quit yet")] += 1
        calls[-1]["since"].append(name)
    if name == "pause":
        recall.cli("pause")
        time.sleep(pick.choice([0, 0.05, 1, 4]))
        recall.cli("resume")
    elif name == "sleep":
        recall.cli("debug", "simulate", "sleep")
        time.sleep(pick.uniform(0, 4))
        recall.cli("debug", "simulate", "wake")
    elif name == "lock":
        recall.cli("debug", "simulate", "lock")
        time.sleep(pick.uniform(0, 4))
        recall.cli("debug", "simulate", "unlock")
    elif name == "screen off":
        recall.cli("debug", "simulate", "display-sleep")
        time.sleep(pick.uniform(0, 5))
        recall.cli("debug", "simulate", "display-wake")
    elif name == "display":
        spawn(DISPLAY, "add", str(pick.randint(2, 25)), log=str(work / "display.log"))
        time.sleep(pick.uniform(0.5, 5))
    elif name == "resolution":
        counts[run(DISPLAY, "mode", str(pick.randrange(100)))[1][:40]] += 1
    elif name == "call mode":
        call, player = {"since": []}, work / "meeting.log"
        player.unlink(missing_ok=True)
        run("/usr/bin/pkill", "-STOP", "-f", WORK + " drive")
        try:
            close_safari()
            call["on"] = time.time()
            quiet = recall.footprint()
            recall.cli("call-mode", "on")
            run("/usr/bin/open", str(work / "Meeting.app"))
            call["opened"] = time.time()
            time.sleep(8 + pick.uniform(3, 25))
            call["audio"] = audio_line(recall)
            call["player"] = player.read_text().strip() if player.exists() else "no note"
            run("/usr/bin/pkill", "-x", "Meeting")
            call["closed"] = time.time()
            recall.cli("call-mode", "off")
            call["off"] = time.time()
        finally:
            run("/usr/bin/pkill", "-CONT", "-f", WORK + " drive")
        calls.append(call)
        say(f"  MEMORY AROUND A STEP run {recall.starts} before {quiet:.0f} MB, after {recall.footprint():.0f} MB")
        counts["call: " + ("system recording" if "system recording" in call["audio"] else "system not recording")] += 1
    elif name == "search":
        search(recall)
        time.sleep(pick.uniform(0.5, 3))
        run(HELPER, "keys", "escape,escape")
    elif name == "settings":
        if not menu(recall, "Settings"):
            return
        time.sleep(1)
        run(HELPER, "keys", "down,down,down,down")
    elif name == "replay":
        if not menu(recall, "Replay Last"):
            return
        time.sleep(3)
        run(HELPER, "keys", "escape")
    elif name == "delete while open":
        search(recall)
        span = pick.choice(["5m", "15m", "60m"])
        asked = time.time()
        old = asked - int(span[:-1]) * 60 + 3
        there = local_videos(recall, old, asked) if EVERY else None
        code, text = recall.cli("delete", "--last", span, "--yes", limit=180)
        counts[f"delete exit {code}"] += 1
        if EVERY and code == 0:
            left = local_videos(recall, old, asked)
            files = [path for path in there[2] if path.exists()] if there else []
            waited = time.time()
            while files and time.time() - waited < 30:
                time.sleep(1)
                files = [path for path in files if path.exists()]
            if not there or not left or there[1] and not there[2]:
                problem("VIDEOS NOT READABLE", f"around a delete of {span}: {there and there[:2]}, {left and left[:2]}")
            elif files:
                problem("VIDEO FILES LEFT AFTER A DELETE", f"{len(files)} of {len(there[2])} after 30 s, {span}, rows left {left[1]}")
            elif left[1]:
                problem("VIDEOS LEFT AFTER A DELETE", f"{left[1]} of {there[1]}, {span}")
            else:
                counts["videos kept local, then deleted"] += there[1]
                counts["their files gone"] += len(there[2])
                if time.time() - waited > 1:
                    counts["files gone only after a wait"] += 1
        if code not in (0, None):
            say("  DELETE", code, text[-300:].replace("\n", " | "))
        run(HELPER, "keys", "down,return,escape,escape")
    elif name == "delete cut short":
        how = pick.choice(["kill delete", "quit app", "kill app", "pause", "search"])
        deleting = subprocess.Popen([CLI, "delete", "--last", pick.choice(["5m", "60m"]), "--yes"], env=recall.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(pick.choice([0.02, 0.1, 0.4, 1.5]))
        counts["delete cut short: " + how] += 1
        if how == "kill delete":
            deleting.kill()
        elif how in ("quit app", "kill app"):
            recall.quit(how.split()[0])
        elif how == "pause":
            recall.cli("pause")
        else:
            search(recall)
        try:
            code = deleting.wait(180)
            if code < 0 and how != "kill delete":
                problem("DELETE CRASHED", f"signal {-code} with {how}")
        except subprocess.TimeoutExpired:
            problem("DELETE NEVER ENDED", how)
            deleting.kill()
            deleting.wait()
        if not recall.alive():
            if how not in ("quit app", "kill app"):
                recall.ended(False)
            recall.start()
        resumed(recall)
    elif name == "started twice":
        alone = rate(recall)
        second = subprocess.Popen([APP], env=recall.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            counts[f"second copy ended with {second.wait(12)}"] += 1
        except subprocess.TimeoutExpired:
            both = rate(recall)
            if not counts["second copy stayed open"]:
                problem("SECOND COPY STAYED OPEN", f"new rows in 12 s, text pictures sound: alone {alone}, both {both}")
            counts["second copy stayed open"] += 1
            say(f"  TWO COPIES alone {alone} both {both}")
            second.send_signal(pick.choice([signal.SIGTERM, signal.SIGKILL]))
            try:
                second.wait(20)
            except subprocess.TimeoutExpired:
                problem("SECOND COPY DID NOT END")
                second.kill()
                second.wait()
    elif name == "capture service":
        run("/usr/bin/pkill", "-9", "-x", "replayd")
    elif name == "command line":
        recall.cli(*pick.choice([("status",), ("search", "budget"), ("retention", "run"), ("index", "status")]), limit=120)
    elif name.startswith("quit"):
        how = name.split(" ", 1)[1]
        if pick.random() < 0.4:
            search(recall)
        recall.quit(how)
        read_reports()
        if pick.random() < 0.5:
            recall.start(wait=pick.uniform(0.1, 3))
            if recall.alive():
                recall.quit(pick.choice(["kill", "term", "quit"]))
            else:
                recall.ended(False)
        recall.start()
        resumed(recall)


ACTIONS = {
    "pause": 6, "sleep": 5, "lock": 4, "screen off": 3, "display": 6, "resolution": 4, "call mode": 3, "search": 7, "settings": 3, "replay": 3,
    "delete while open": 4, "delete cut short": 4, "started twice": 2, "capture service": 2, "command line": 4, "quit quit": 6, "quit menu": 4, "quit term": 1, "quit kill": 2,
}


def stage():
    (work / "note.txt").write_text("Planning notes\n\n")
    site = work / "site"
    site.mkdir()
    for page in range(12):
        (site / f"page{page}.html").write_text(f"<title>Page {page}</title><body style='font:18px system-ui'>" + "".join(f"<h2>Part {n}</h2><p>{'budget garden supplier delivery office travel ' * 12}</p>" for n in range(30)))
    log = work / "site.log"
    spawn("/usr/bin/python3", "-u", "-m", "http.server", "0", "--bind", "127.0.0.1", "--directory", str(site), log=str(log))
    for _ in range(50):
        if " port " in log.read_text():
            break
        time.sleep(0.2)
    base = "http://127.0.0.1:" + log.read_text().split(" port ")[1].split()[0]
    script = work / "busy.command"
    script.write_text("#!/bin/bash\nwhile true; do echo \"step $RANDOM budget garden $(date)\"; sleep 0.4; done\n")
    script.chmod(0o755)
    run("/usr/bin/open", "-a", "Terminal", str(script))
    run("/usr/bin/open", "-a", "Safari", base + "/page0.html")
    run("/usr/bin/open", "-a", "TextEdit", str(work / "note.txt"))
    return base


def session(name, settings, fill, steady, length):
    say(f"SESSION {name} seed {seed} minutes {length:.0f}")
    recall = Recall(name, settings)
    recall.start(wait=10, welcome=True)
    for title in ("Start recording", "Done"):
        for _ in range(25):
            answer = run(WORK, "press", str(recall.process.pid), title)[1]
            if answer.endswith(" 0"):
                break
            time.sleep(2)
        say(" ", answer)
        time.sleep(3)
    recall.opened()
    if fill or steady:
        recall.quit()
        if fill:
            began = time.time()
            code, text = recall.cli("debug", "fill", str(fill), limit=1800)
            say(" ", text[-200:], f"in {time.time() - began:.0f} s")
            if code != 0 or f"FILLED {fill}" not in text:
                problem("FILL FAILED", text[-300:])
                return
            recall.filled = began
            recall.remember_old()
        if steady:
            file = recall.data / "control.json"
            state = json.loads(file.read_text())
            state["visualTrial"] = {"steadySampling": True, "keepUnreadAddressLocally": False}
            changed = {file: state}
            if EVERY:
                state["visualTrial"]["saveEveryWindow"] = True
                changed = {recall.data / "record-choice.json": {"choice": "everyWindow"}, **changed}
            for target, content in changed.items():
                part = target.with_suffix(".part")
                part.write_text(json.dumps(content))
                part.chmod(0o600)
                part.replace(target)
        recall.start(wait=10)
    if plan == "windows":
        open_windows(recall)
        questions("at the end")
        return
    health(recall, "first")
    questions("after the start")
    if plan == "quits":
        quits_while_writing(recall, length)
        return
    if plan == "older":
        older(recall, length, fill)
        return
    pause_check(recall, "first")
    if settings and fill:
        hidden_check(recall, "first", fill)
    if PLANT:
        say("PLANTED FAULTS, the next checks must find something")
        pause_check(recall, "planted")
        if settings and fill:
            file = recall.data / "config.json"
            whole = file.read_text()
            file.write_text(json.dumps({**json.loads(whole), "claudeHiddenBundleIDs": [], "claudeHiddenHosts": []}))
            hidden_check(recall, "planted", fill)
            file.write_text(whole)
        say("PLANTED FAULTS OVER")
    crowd = spawn(HELPER, "crowd", "40")
    end, number = time.time() + length * 60, 0
    names, weights = list(ACTIONS), list(ACTIONS.values())
    first = pick.sample(names, len(names))
    driver = None
    most = int(os.environ.get("CRASH_STEPS") or 10**9)
    while time.time() < end and number < most:
        if driver is None or driver.poll() is not None:
            if run("/usr/bin/pgrep", "-x", "Safari")[0] == 1:
                spawn("/usr/bin/open", "-a", "Safari", stage_base + "/page0.html")
            driver = spawn(WORK, "drive", pick.choice(["write", "web", "switch"]), "60", stage_base, str(work / "print-now"), str(work / "Meeting.app"))
        if crowd.poll() is not None:
            counts["crowd restarted"] += 1
            crowd = spawn(HELPER, "crowd", str(pick.choice([20, 40, 80])))
        name = first.pop() if first else pick.choices(names, weights)[0]
        history.append(f"{name}@{time.time() - started_at:.0f}")
        counts[name] += 1
        number += 1
        act(recall, name)
        if not recall.alive():
            recall.ended(False)
            recall.start()
            resumed(recall)
        read_reports()
        read_hangs()
        attempt(system_windows)
        if number % 40 == 0:
            for child in (driver, crowd):
                child.send_signal(signal.SIGCONT)
                child.terminate()
                child.wait()
            time.sleep(3)
            if not health(recall, f"after {number}"):
                say("THIS MAC IS REALLY LOCKED, stopping this session")
                break
        if sum(kind != "HANG" for kind in problems) > 60:
            say("TOO MANY PROBLEMS, stopping this session")
            break
        time.sleep(pick.choice([0, 0, 0.3, 1, 3]))
    say(f"USE STEPS {number} of {most if most < 10**9 else 'no limit'} in {time.time() - end + length * 60:.0f} s")
    for child in (driver, crowd):
        if child and child.poll() is None:
            child.terminate()
    time.sleep(3)
    health(recall, "last")
    pause_check(recall, "last")
    if settings and fill:
        hidden_check(recall, "last", fill)
    attempt(system_windows)
    questions("at the end")
    for line in recall.state().get("sources") or []:
        say("   ", line.replace("\n", " ")[:260])
    if plan == "permissions":
        permissions(recall)
    recall.quit()
    recall.start()
    if not recall.alive():
        recall.ended(False)
    recall.check_all()
    say("  REOPENED", recall.state().get("state"), "rows", recall.rows())
    recall.quit()
    if checked(recall, None) is not None:
        say("  HISTORY SOUND at the end")
    if recall.memory:
        say(f"MEMORY first {recall.memory[0]:.0f} highest {max(recall.memory):.0f} last {recall.memory[-1]:.0f} MB, starts {recall.starts}")


def checked(recall, before):
    try:
        written = int.from_bytes((recall.data / "written").read_bytes()[:8], "little")
    except OSError:
        written = 0
    code, text = recall.cli("debug", "crash-check", limit=300)
    counts["checked after a quit"] += 1
    counts["saved by the writer"] += written
    found = re.search(r"SOUND ROWS (\d+)", text)
    if code != 0 or not found:
        damaged = any(word in text for word in ("DAMAGED", "malformed", "not a database", "does not open this database"))
        problem("HISTORY DAMAGED" if damaged else "CHECK FAILED", text[-400:])
        return None
    total = int(found[1])
    if before is not None and total not in (before + written, before + written + 1):
        problem("SAVED ROWS LOST" if total < before + written else "TOO MANY ROWS", f"{before} and {written} written, now {total}")
    return total


def quits_while_writing(recall, length):
    recall.quit()
    recall.env["CRASH_WRITER"] = "1"
    go, end = recall.data / "write-now", time.time() + length * 60
    total = checked(recall, None)
    while time.time() < end and len(problems) < 60:
        go.unlink(missing_ok=True)
        (recall.data / "written").unlink(missing_ok=True)
        recall.start(wait=0)
        recall.opened()
        time.sleep(pick.uniform(0, 3))
        go.touch()
        time.sleep(pick.uniform(0.1, 0.6))
        how = pick.choice(["quit", "quit", "quit", "kill"])
        history.append(f"{how} while writing@{time.time() - started_at:.0f}")
        counts[f"{how} while writing"] += 1
        recall.quit(how)
        read_reports()
        total = checked(recall, total)
        if total is None:
            say("THE HISTORY CANNOT BE CHECKED, stopping this session")
            return
        if recall.held:
            say(f"RECALL IS STILL THERE, stopping this session, history rows {total}")
            return
    go.unlink(missing_ok=True)
    recall.env.pop("CRASH_WRITER")


def typed_and_found(recall):
    typed, end = [], time.time() + 170
    while time.time() < end:
        run("/usr/bin/open", "-a", "TextEdit", str(work / "note.txt"))
        time.sleep(1)
        typed.append((made_up(), time.time()))
        run(HELPER, "type", typed[-1][0] + " budget garden ")
        time.sleep(7)
        for word, at in reversed(typed):
            if words_found(recall, word):
                return word, at
    return None


def picture_at(recall, at, name):
    file = work / f"{name}.png"
    code, text = recall.cli("frame", "--at", time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(at)), "--out", str(file))
    saved = re.search(r"Saved the frame from (.+?) to ", text)
    return saved[1] if code == 0 and saved and file.exists() and file.stat().st_size > 10000 else None


def compare_older(recall, label, whole, before, word, picture, sure=None):
    now = recall.rows(*whole)
    limit = picture[2]
    found = word[0] in recall.cli("search", "--mode", "keyword", "--kind", "screen", "--json", "--until", limit, word[0])[1]
    steady = recall.rows(*sure[0]) if sure else None
    shown = picture_at(recall, picture[0], "picture-" + label.replace(" ", "-"))
    result = f"{label}: text pictures sound {before} is now {now}, typed word found {found}, picture from {picture[1]} is now from {shown}"
    if now is None:
        problem("CANNOT COUNT OLDER ROWS", result)
    elif any(new < old for new, old in zip(now, before)):
        problem("OLDER HISTORY LOST ROWS", result)
    elif sure and (steady is None or any(new < old for new, old in zip(steady, sure[1]))):
        problem("OLDER HISTORY LOST ROWS", f"before the last step {sure[1]} is now {steady}, {result}")
    elif not found:
        problem("OLDER TEXT NOT FOUND", result)
    elif shown is None:
        problem("OLDER PICTURE DOES NOT OPEN", result)
    elif shown > limit:
        problem("OLDER PICTURE IS GONE", result)
    else:
        say("OLDER HISTORY HELD", result, "" if now == before else "MORE ROWS THAN BEFORE")
        if shown != picture[1]:
            say("  ANOTHER PICTURE IS NEAREST NOW")


def reopened(recall, label):
    began = time.time()
    recall.start(wait=1)
    recall.opened(limit=300)
    if not recall.alive():
        recall.ended(False)
        say(f"OLDER HISTORY NOT OPEN {label}, stopping this session")
        return False
    say(f"  OPENED {label} after {time.time() - began:.1f} s, state {recall.state().get('state')}")
    resumed(recall)
    return True


def older(recall, length, fill):
    global CLI, APP
    stamp = lambda moment: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(moment))
    driver = spawn(WORK, "drive", "write", str(int(length * 60) + 600), stage_base, str(work / "print-now"), str(work / "Meeting.app"))
    steps_there, end, number = ["search", "call mode", "replay", "settings", "pause", "quit quit"], time.time() + length * 60, 0
    while number < len(steps_there) or time.time() < end:
        name = steps_there[number % len(steps_there)]
        history.append(f"{name}@{time.time() - started_at:.0f}")
        counts[name] += 1
        number += 1
        act(recall, name)
        if not recall.alive():
            recall.ended(False)
            recall.start()
            resumed(recall)
        read_reports()
        read_hangs()
        time.sleep(5)
    driver.terminate()
    steps_end = int(time.time())
    act(recall, "call mode")
    word = typed_and_found(recall)
    if word is None:
        problem("OLDER VERSION SAVED NO TEXT", "the test proves nothing")
        return
    time.sleep(40)
    recall.quit()
    if checked(recall, None) is None:
        return
    shown = picture_at(recall, word[1], "picture-older")
    changed = int(time.time()) + 1
    time.sleep(2)
    whole = ["2020-01-01T00:00:00Z", stamp(changed)]
    before = recall.rows(*whole)
    earlier = [whole[0], stamp(steps_end)]
    sure = (earlier, recall.rows(*earlier))
    say(f"OLDER HISTORY text pictures sound {before}, {sure[1]} before the last step, {number} steps, picture from {shown}")
    if not before or not before[0] or not before[1] or not sure[1] or shown is None:
        problem("OLDER HISTORY INCOMPLETE", f"rows {before}, picture {shown}")
        return
    if not before[2]:
        say("SOUND NOT PROVEN, the older version saved none")
    picture = (word[1], shown, time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(changed)))
    time.sleep(10)
    read_reports(final=True)
    read_hangs(final=True)
    say("PROBLEMS IN THE OLDER VERSION", len(problems), json.dumps(dict(collections.Counter(problems))))
    CLI, APP = NEWER
    history.append(f"newer version@{time.time() - started_at:.0f}")
    say("NOW THE NEWER VERSION")
    if not reopened(recall, "for the first time"):
        return
    compare_older(recall, "after the change", whole, before, word, picture, sure)
    health(recall, "newer version")
    questions("after the change")
    hidden_check(recall, "newer version", fill)
    time.sleep(max(0, changed + 120 - time.time()))
    pause_check(recall, "newer version")
    for name in ("search", "settings", "replay"):
        history.append(f"{name}@{time.time() - started_at:.0f}")
        counts[name] += 1
        act(recall, name)
    recall.quit()
    if not reopened(recall, "for the second time"):
        return
    compare_older(recall, "after the second start", whole, before, word, picture, sure)
    recall.quit()
    now = time.time()
    aged, young = [whole[0], stamp(now - 31 * 86400)], [stamp(now - 29 * 86400), whole[1]]
    old_rows, young_rows = recall.rows(*aged), recall.rows(*young)
    recall.old = None
    file = recall.data / "config.json"
    kept = json.loads(file.read_text())
    kept["storage"] = {**kept.get("storage", {}), "textRetentionDays": 30}
    part = file.with_suffix(".part")
    part.write_text(json.dumps(kept))
    part.chmod(0o600)
    part.replace(file)
    if not reopened(recall, "with a 30 day limit for text"):
        return
    end, by = time.time() + 300, "the app itself"
    while time.time() < end and (recall.rows(*aged) or [1])[0]:
        time.sleep(5)
    if (recall.rows(*aged) or [1])[0]:
        by = "the command"
        say("  CLEANUP", *recall.cli("retention", "run", limit=300))
    left, stay = recall.rows(*aged), recall.rows(*young)
    result = f"by {by}: over 31 days {old_rows} is now {left}, under 29 days {young_rows} is now {stay}"
    if not old_rows or not old_rows[0] or not young_rows or left is None or stay is None:
        problem("CLEANUP PROVES NOTHING", result)
    elif left[0]:
        problem("CLEANUP LEFT OLD TEXT", result)
    elif any(new < old for new, old in zip(stay, young_rows)):
        problem("CLEANUP TOOK TOO MUCH", result)
    elif by == "the command":
        problem("THE APP DID NOT CLEAN UP", result)
    else:
        say("CLEANUP RIGHT", result)
    recall.quit()
    if not reopened(recall, "after the cleanup"):
        return
    compare_older(recall, "after the cleanup", young, young_rows, word, picture)
    health(recall, "last")
    recall.quit()
    if checked(recall, None) is not None:
        say("  HISTORY SOUND at the end")
        say("OLDER ALL STEPS DONE")


def answers_of(log):
    return [(float(found[1]), float(found[2])) for found in re.finditer(r"^ANSWER ([\d.]+) ([\d.]+) result", log.read_text(errors="replace") if log.exists() else "", re.M)]


def main_thread_seconds(pid):
    lines = run("/bin/ps", "-M", "-p", str(pid))[1].splitlines()
    times = re.findall(r"\b(\d+):(\d+\.\d+)\b", lines[1]) if len(lines) > 1 else []
    return round(sum(int(minutes) * 60 + float(seconds) for minutes, seconds in times), 2) if len(times) == 2 else None


def open_window(recall, kind, first, number):
    history.append(f"{kind}@{time.time() - started_at:.0f}")
    counts[kind] += 1
    before = run(RECORDER, "big-windows", str(recall.process.pid))[1]
    spent = main_thread_seconds(recall.process.pid)
    began, title = time.time(), "Search Recall" if kind == "search" else "Settings"
    reached = menu(recall, title)
    shown = None
    while reached and shown is None and time.time() - began < 25:
        if re.fullmatch(r"BIG WINDOWS [1-9]\d*", run(RECORDER, "big-windows", str(recall.process.pid))[1]):
            shown = time.time() - began
        else:
            time.sleep(0.2)
    after = main_thread_seconds(recall.process.pid)
    time.sleep(1)
    if kind == "search":
        run(HELPER, "type", pick.choice(["budget garden", "supplier", "health check"]))
    else:
        run(HELPER, "keys", "down,down,down,down")
    time.sleep(1)
    used, closed = time.time(), False
    later = main_thread_seconds(recall.process.pid)
    for _ in range(5):
        run(HELPER, "keys", "escape,escape")
        closed = run(RECORDER, "big-windows", str(recall.process.pid))[1] == "BIG WINDOWS 0"
        if closed:
            break
    time.sleep(1)
    work_done = [None if spent is None or value is None else round(value - spent, 2) for value in (after, later)]
    return dict(number=number, kind=kind, first=first, before=before, open_cpu=work_done[0], used_cpu=work_done[1], began=began, used=used, reached=reached, shown=shown, closed=closed)


def open_windows(recall):
    rounds = int(os.environ.get("CRASH_STEPS") or 30)
    say(run(RECORDER, "look")[1])
    crowd, driver, done = spawn(HELPER, "crowd", "40"), None, 0
    for number in range(1, rounds + 1):
        recall.quit()
        recall.start(wait=1)
        recall.opened()
        log = work / f"answers-{number}.log"
        timer = spawn(RECORDER, "time-answers", str(recall.process.pid), log=str(log))
        time.sleep(6)
        if driver and driver.poll() is None:
            driver.terminate()
            driver.wait()
        if run("/usr/bin/pgrep", "-x", "Safari")[0] == 1:
            spawn("/usr/bin/open", "-a", "Safari", stage_base + "/page0.html")
        driver = spawn(WORK, "drive", "write" if number // 2 % 2 else "web", "120", stage_base, str(work / "print-now"), str(work / "Meeting.app"))
        time.sleep(3)
        order = ["search", "settings"] if number % 2 else ["settings", "search"]
        openings = []
        for place, kind in enumerate(order + order):
            if not recall.alive():
                break
            openings.append(open_window(recall, kind, place < 2, number))
        alive, all_asked = recall.alive(), timer.poll() is None
        if alive and run(RECORDER, "one-answer", str(recall.process.pid), limit=70)[1] != "ONE ANSWER 0":
            all_asked = False
            problem("NO ANSWER FOR 70 S", f"round {number}")
        time.sleep(0.5)
        answers = answers_of(log)
        timed = bool(answers)
        if not timed:
            problem("NO ANSWER TIMES", f"round {number}")
        for item in openings:
            slow = [(began, took) for began, took in answers if item["began"] - 0.2 <= began < item["used"]]
            item["worst"] = max((took for _, took in slow), default=0)
            say(f"OPENING {json.dumps(item)}")
        done += len(openings) == 4 and alive and all_asked and timed
        read_reports()
        read_hangs()
        attempt(system_windows)
    say(f"USE STEPS {done} of {rounds} in {time.time() - started_at:.0f} s")
    for child in (driver, crowd):
        if child and child.poll() is None:
            child.terminate()
    recall.check_all()
    recall.quit()
    if checked(recall, None) is not None:
        say("  HISTORY SOUND at the end")


def permissions(recall):
    say(run(WORK, "access")[1])
    say("From here the hang watcher may have no access. APP DID NOT ANSWER is the hang check.")
    for service in ("ScreenCapture", "Accessibility"):
        history.append("remove " + service)
        say(f"REMOVED {service}", run("/usr/bin/tccutil", "reset", service))
        for wait in (3, 12, 45):
            time.sleep(wait)
            if not recall.alive():
                recall.ended(False)
                recall.start()
            state = recall.state()
            say(f"  AFTER {wait} s", json.dumps({key: state.get(key) for key in ("state", "message", "accessibilityTrusted", "screenRecording")})[:400])
            for line in state.get("sources") or []:
                say("   ", line.replace("\n", " ")[:200])
        for name in ("pause", "sleep", "started twice", "command line"):
            act(recall, name)
        read_reports()
        read_hangs()
    say(run(WORK, "access")[1])


def main_thread(path):
    lines = path.read_text(errors="replace").split("Call graph:", 1)[-1].splitlines()[1:]
    return lines[: next((n for n, line in enumerate(lines[1:], 1) if " Thread_" in line), len(lines))]


def first_window(name, order):
    folder = work / f"first-{order}-{name}"
    folder.mkdir()
    env = None
    if name == "recall":
        env = Recall(f"first-{order}", None).env
    busy = os.getloadavg()[0]
    began = time.time()
    process = subprocess.Popen([APP if name == "recall" else str(work / "window")], env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    log = folder / "watch.log"
    watcher = spawn(HELPER, "watch", str(process.pid), "0.5", str(folder), log=str(log))
    shown = None
    while time.time() - began < 25:
        time.sleep(0.2)
        if shown is None and run(WORK, "shows", str(process.pid))[1] == "SHOWN":
            shown = time.time() - began
    alive = process.poll() is None
    if alive:
        process.kill()
    process.wait()
    try:
        watcher.wait(10)
    except subprocess.TimeoutExpired:
        watcher.kill()
    after = f"{shown:.1f} s" if shown else "never"
    say(f"FIRST WINDOW {order} {name} load {busy:.1f} window after {after} alive {alive}")
    for line in log.read_text().splitlines():
        say("   ", line)
    for path in sorted(folder.glob("hang-*.txt"))[:1]:
        for line in main_thread(path)[:75]:
            say("   ", line.strip(" +!:|")[:150])


def first_windows():
    for _ in range(12):
        if os.getloadavg()[0] < 3:
            break
        time.sleep(10)
    names = ["recall", "small"] if seed % 2 else ["small", "recall"]
    for order, name in enumerate(names + names, 1):
        try:
            first_window(name, order)
        except Exception as error:
            say("FIRST WINDOW FAILED", order, name, repr(error)[:300])


BIG = {"claudeHiddenBundleIDs": ["test.example.hidden"], "claudeHiddenHosts": ["hidden.example"]}
PLANS = {"smoke": (BIG, 76000, True), "fresh": (None, 0, False), "big": (BIG, 76000, True), "big-every": (BIG, 76000, True), "permissions": (None, 0, False), "quits": (None, 2000, True), "windows": (BIG, 76000, True), "older": (BIG, 20000, False)}
seen |= reports()
if plan == "older":
    CLI, APP = (str(work / "older/app/build/Recall.app/Contents/MacOS" / name) for name in ("recall", "RecallApp"))
settings, fill, steady = PLANS[plan]
recorder = attempt(record_system_windows)
try:
    if plan not in ("windows", "older"):
        first_windows()
except Exception as error:
    say("FIRST WINDOW FAILED", repr(error)[:300])
stage_base = stage()
questions.before = sorted(run(WORK, "asks")[1].splitlines())
say("QUESTIONS BEFORE", questions.before)
say("PLAN", plan, "COMMIT", commit, run(WORK, "access")[1])
try:
    session(plan, settings, fill, steady, minutes)
except StillThere as stuck:
    recall = stuck.args[0]
    recall.check_all()
    say("RECALL IS STILL THERE, stopping this session, history rows", checked(recall, None))
finally:
    time.sleep(8)
    read_reports(final=True)
    read_hangs(final=True)
    if recorder:
        attempt(check_system_windows, recorder, "at the end")
    attempt(system_windows)
    say("SYSTEM WINDOWS", json.dumps(dict(collections.Counter(event["event"] for event in attempt(window_events) or []))), "two notices are the checks")
    for child in children:
        if child.poll() is None:
            child.terminate()
    display = work / "display.log"
    say("DISPLAY", display.read_text().strip()[-200:] if display.exists() else "never tried")
    say("DID", json.dumps(dict(counts)))
    say("QUITS AFTER A CALL", json.dumps(dict(after_calls)))
    if steps:
        for name, times in zip(("until all parts were idle", "then for remote access", "from the start to remote access closed"), zip(*steps)):
            say(f"QUIT STEP {name}: {len(times)} quits, middle {statistics.median(times):.3f} s, slowest {max(times):.3f} s")
    say(f"QUITS {len(quits)} slowest {max(quits, default=0):.1f} s, slowest answer {max(worst, default=0):.2f} s, limit {LIMIT} s")
    say("PROBLEMS", len(problems), json.dumps(dict(collections.Counter(problems))))
