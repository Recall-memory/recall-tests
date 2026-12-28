#!/usr/bin/python3
"""Does Recall lose something or hang when somebody quits again while it is closing?
A made-up call, only for a throwaway cloud Mac. Usage: second.py ZIP COMMIT SEED

Limits, written before the second run:
- Every round: Recall ends by itself within 45 s, with code 0 and without a new crash or hang report.
- The last saved clip ends at most 2 s before the last loud moment of the made-up call before the
  first quit. The first run measured from the quit itself, so a pause in the speech counted as lost.
  That number is still written down.
- A .diag file is macOS's note about heavy use. It is written down once and is no fault.
- The history opens again within 30 s, is sound, and holds at least as many rows as before.
- The run counts only if every round with a single quit holds, and if at least 10 second quits
  were sent before Recall had ended.
Public are only GOOD or BAD for each round, two totals and the verdict. Everything else is sealed."""
import array, json, os, pathlib, random, re, shutil, subprocess, sys, time, traceback, wave

HERE = pathlib.Path(__file__).resolve().parent
ZIP, COMMIT, SEED = pathlib.Path(sys.argv[1]).resolve(), sys.argv[2], int(sys.argv[3])
WORK = pathlib.Path("/private/tmp/recallcrash")
APP = WORK / "app/build/Recall.app/Contents/MacOS"
REPORTS = [pathlib.Path.home() / "Library/Logs/DiagnosticReports", pathlib.Path("/Library/Logs/DiagnosticReports")]
ONCE, EARLY, LONGEST = -1.0, 2.0, 45
ROUNDS = [("event", delay) for delay in (0.0, 0.1, 0.2, 0.4, 0.4, 0.8)] + [("command", delay) for delay in (0.0, 0.1, 0.4, 0.4, 0.8)] + [("event", ONCE)] * 6 + [("command", ONCE)] * 5
results, lines, loud, notes = [], [], [], set()
OUT = pathlib.Path(os.environ.get("RUNNER_TEMP", "/nowhere")) / "sealed"


def say(*words):
    print(*words, flush=True)


def note(*words):
    lines.append(" ".join(str(word) for word in words))


def seal():
    try:
        packed, half = WORK.with_name("recallcrash-result.txt"), WORK.with_name("recallcrash-result.sealed")
        packed.write_text("\n".join(lines) + "\nRESULTS " + json.dumps(results) + "\n")
        done = subprocess.run(["/usr/bin/openssl", "smime", "-encrypt", "-binary", "-aes256", "-outform", "DER", "-in", str(packed), "-out", str(half), str(HERE / "lock.pem")], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
        if done.returncode:
            return False
        OUT.mkdir(parents=True, exist_ok=True)
        shutil.move(str(half), str(OUT / "result.sealed"))
        return True
    except Exception:
        return False


def run(*command, env=None, limit=60):
    try:
        done = subprocess.run([str(word) for word in command], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit)
        return done.returncode, (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return None, f"no answer in {limit} s"


def reports():
    return {path for folder in REPORTS if folder.is_dir() for path in folder.iterdir() if "recall" in path.name.lower() and not path.name.startswith(".")}


def listen():
    sound = WORK / "speech.wav"
    done = run("/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", WORK / "Meeting.app/Contents/Resources/1.aiff", sound)
    with wave.open(str(sound)) as file:
        whole = array.array("h", file.readframes(file.getnframes()))
    for start in range(0, len(whole), 800):
        piece = whole[start : start + 800]
        if max(abs(one) for one in piece) > 600:
            loud.append(round((start + len(piece)) / 16000, 2))
    note("SPEECH", done[0], "seconds", round(len(whole) / 16000, 2), "loud until", loud[-1])


def last_loud(turns, until):
    return max((turn + at for turn in turns for at in loud if turn + at <= until), default=None)


class Recall:
    def __init__(self):
        self.data = WORK / "second/data"
        self.data.mkdir(parents=True, mode=0o700)
        self.env = dict(os.environ, RECALL_DATA_DIR=str(self.data), RECALL_MODELS_DIR=str(WORK / "models"), RECALL_KEYCHAIN_SERVICE=f"crashtest.{os.getpid()}.second", RECALL_TEST_HOOKS="1", RECALL_VIDEO_SEGMENT_SECONDS="30")
        self.began, self.starts = time.time(), 0

    def cli(self, *words, limit=60):
        return run(APP / "recall", *words, env=self.env, limit=limit)

    def state(self):
        try:
            return json.loads((self.data / "app-status.json").read_text())
        except (OSError, ValueError):
            return {}

    def start(self):
        self.starts += 1
        self.log = WORK / f"second/app-{self.starts}.log"
        self.process = subprocess.Popen([str(APP / "RecallApp")], env=self.env, stdin=subprocess.DEVNULL, stdout=open(self.log, "w"), stderr=subprocess.STDOUT)
        began = time.time()
        while time.time() - began < 30 and self.process.poll() is None:
            state = self.state()
            if state.get("pid") == self.process.pid and state.get("databaseOpen"):
                return True
            time.sleep(0.2)
        return False

    def steps(self):
        return [(float(at), words) for at, words in re.findall(r"QUITLOG ([\d.]+) (.*)", self.log.read_text(errors="replace"))]

    def rows(self):
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(self.began - 5))
        code, text = self.cli("debug", "rows", "--from", stamp, "--to", "2040-01-01T00:00:00Z")
        found = [int(word) for word in text.replace(",", "").split() if word.isdigit()]
        return found if code == 0 and len(found) == 3 else None

    def last_clip(self, since, until):
        code, text = self.cli("debug", "call-sound", since, until)
        found = re.search(r"CLIPS (\d+) LAST ([\d.]+)", text)
        return (int(found[1]), float(found[2])) if code == 0 and found else None

    def sound(self):
        code, text = self.cli("debug", "crash-check", limit=300)
        return code == 0 and "SOUND ROWS" in text, text[-200:]


def prepare():
    if WORK.exists():
        shutil.rmtree(WORK)
    WORK.mkdir(parents=True)
    note("UNPACKED", run("/usr/bin/ditto", "-x", "-k", ZIP, WORK, limit=300))
    built = (WORK / "commit.txt").read_text().strip()
    note("APP", built, "MACOS", run("/usr/bin/sw_vers", "-productVersion")[1], "SEED", SEED)
    if built != COMMIT:
        raise RuntimeError("this app is from another commit")
    compiled = run("/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-O", HERE / "quitter.swift", "-o", WORK / "quitter", limit=300)
    note("COMPILED", compiled)
    listen()
    if compiled[0] != 0:
        raise RuntimeError("the quitter doesn't compile")


def once(recall, number, way, delay):
    faults, before = [], reports()
    recall.cli("call-mode", "on")
    since = time.time()
    player, turns = WORK / "meeting.log", []
    player.unlink(missing_ok=True)
    run("/usr/bin/open", WORK / "Meeting.app")

    def follow():
        try:
            turn = player.stat().st_mtime
        except OSError:
            return
        if turn not in turns:
            turns.append(turn)

    until = time.time() + 16
    while time.time() < until:
        follow()
        time.sleep(0.1)
    audio = next((line for line in recall.state().get("sources") or [] if line.startswith("Audio:")), "no audio line")
    quitter = subprocess.Popen([str(word) for word in (WORK / "quitter", recall.process.pid, recall.log, way, delay)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    if quitter.stdout.readline().strip() != "READY":
        raise RuntimeError("the quitter isn't ready")
    command = subprocess.Popen([str(APP / "recall"), "quit"], env=recall.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) if way == "command" else None
    began = time.time()
    quitter.stdin.write("go\n")
    quitter.stdin.flush()
    while recall.process.poll() is None and time.time() - began < LONGEST:
        follow()
        time.sleep(0.02)
    ended, code = time.time(), recall.process.poll()
    if code is None:
        faults.append("DID NOT END")
        run("/usr/bin/sample", recall.process.pid, "2", "-file", WORK / "stuck.txt")
        for line in (WORK / "stuck.txt").read_text(errors="replace").splitlines()[:90] if (WORK / "stuck.txt").exists() else []:
            note("   ", line[:170])
        recall.process.kill()
        recall.process.wait()
    elif code != 0:
        faults.append(f"ENDED WITH {code}")
    run("/usr/bin/pkill", "-x", "Meeting")
    try:
        said = quitter.communicate(timeout=30)[0].split()
    except subprocess.TimeoutExpired:
        quitter.kill()
        said = []
    if command:
        command.wait(60)
    steps = recall.steps()
    asked = [at for at, words in steps if words == "quit asked"]
    if not asked or len(said) != 6:
        raise RuntimeError(f"the quit didn't arrive: {said} {steps[-3:]}")
    second = float(said[4])
    clip = recall.last_clip(since, ended + 1)
    early = asked[0] - clip[1] if clip and clip[0] else None
    if early is not None and early < -EARLY:
        note(f"SOUND AFTER THE QUIT, round {number}, {-early:.2f} s, tell the privacy hunter at once")
    heard = last_loud(turns, asked[0])
    lost = heard - clip[1] if heard and early is not None else None
    if "system recording" not in audio:
        faults.append("NOT MEASURED, the call's sound was off")
    elif lost is None or lost > EARLY:
        faults.append("LAST CLIP MISSING")
    whole, text = recall.sound()
    if not whole:
        faults.append(f"HISTORY NOT SOUND {text}")
    kept = recall.rows()
    if not recall.start():
        faults.append("HISTORY DID NOT OPEN")
    again = recall.rows()
    if not kept or not again or again[0] < kept[0]:
        faults.append(f"ROWS {kept} THEN {again}")
    time.sleep(6)
    fresh = reports() - before
    for path in sorted(path for path in fresh if path.suffix == ".diag" and path.name not in notes):
        notes.add(path.name)
        note("HEAVY USE, round", number, path.name)
        for line in path.read_text(errors="replace").splitlines()[:60]:
            note("   ", line[:200])
    new = sorted(path.name for path in fresh if path.suffix != ".diag")
    if new:
        faults.append(f"REPORTS {new}")
    sent = delay >= 0 and 0 < second < ended and said[5] == "true"
    results.append({"way": way, "delay": delay, "faults": faults, "sent": sent, "twice": len(asked) > 1})
    shown = [f"{words} +{at - asked[0]:.2f}" for at, words in steps if at >= asked[0] and words.startswith(("quit asked", "all parts", "remote access", "answered", "leaving"))]
    name = "one quit" if delay < 0 else f"again after {delay} s"
    say("ROUND", number, "BAD" if faults else "GOOD")
    note(f"ROUND {number} {way}, {name} | {'GOOD' if not faults else 'BAD ' + '; '.join(faults)} | second quit {'sent' if sent else 'none' if delay < 0 else 'too late'}{f' at +{second - asked[0]:.2f}' if second else ''}, closing began {len(asked)} times | ended after {ended - began:.2f} s, code {code} | last clip {f'{early:.2f} s before the quit' if early is not None else clip}, {f'{lost:.2f} s before the last loud moment' if lost is not None else 'loud moment unknown'}, turns {[round(turn - since, 2) for turn in turns]} | {audio[:60]} | {', '.join(shown)}")


def main():
    prepare()
    recall = Recall()
    opened = recall.start()
    time.sleep(8)
    for title in ("Start recording", "Done"):
        for _ in range(25):
            said = run(WORK / "work", "press", recall.process.pid, title, env=dict(os.environ, RECALL_CLOUD_JOB="1"))[1]
            if said.endswith(" 0"):
                break
            time.sleep(2)
        note(" ", said)
        time.sleep(3)
    if not opened and not recall.state().get("databaseOpen"):
        raise RuntimeError("the history never opened")
    plan = list(ROUNDS)
    random.Random(SEED).shuffle(plan)
    for number, (way, delay) in enumerate(plan, 1):
        try:
            once(recall, number, way, delay)
        except Exception:
            say("ROUND", number, "BAD")
            note("BROKEN ROUND", number, way, delay, traceback.format_exc()[-1500:])
            results.append({"way": way, "delay": delay, "faults": ["BROKEN"], "sent": False, "twice": False})
            if recall.process.poll() is None:
                recall.process.kill()
                recall.process.wait()
            run("/usr/bin/pkill", "-x", "Meeting")
            recall.start()
    run(APP / "recall", "quit", env=recall.env)
    single = [one for one in results if one["delay"] < 0]
    double = [one for one in results if one["sent"]]
    counts = all(not one["faults"] for one in single) and len(double) >= 10
    bad = [one for one in double if one["faults"]]
    say(f"ONE QUIT good {sum(not one['faults'] for one in single)} of {len(single)}")
    say(f"QUIT AGAIN good {len(double) - len(bad)} of {len(double)}")
    note(f"CLOSING began twice in {sum(one['twice'] for one in double)}, too late {sum(one['delay'] >= 0 and not one['sent'] for one in results)}")
    say("VERDICT", "DOES NOT COUNT" if not counts else "HOLDS" if not bad else "DOES NOT HOLD")
    return 0 if counts and not bad else 1


if __name__ == "__main__":
    if os.environ.get("GITHUB_ACTIONS") != "true" or run("/usr/sbin/sysctl", "-n", "kern.hv_vmm_present")[1] != "1":
        sys.exit("Only for a throwaway cloud Mac.")
    code = 1
    try:
        code = main()
    except BaseException:
        note("STOPPED", traceback.format_exc()[-3000:])
        say("VERDICT DOES NOT COUNT")
    if not seal():
        say("NOT SEALED")
        code = 1
    sys.exit(code)
