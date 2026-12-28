import json, os, pathlib, plistlib, re, shutil, statistics, subprocess, sys, time

if os.environ.get("RECALL_CLOUD_JOB") != "1" or os.environ.get("GITHUB_ACTIONS") != "true" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for cloud Macs. Nothing was opened.")
here, work = pathlib.Path(__file__).resolve().parent, pathlib.Path(sys.argv[1]).resolve()
order, screen = sys.argv[2].split(","), sys.argv[3]
SETTLE, CALM = int(os.environ.get("STILL_SETTLE", 480)), int(os.environ.get("STILL_CALM", 960))
FILES = {
    "1.0.5": "cc9df18bfff75c31ac00ea5bb95e393105ee738d88ad7bb16e4ec5ab124bc04b",
    "1.0.10": "c702063dd3c5c60572f0729340aa679c3b3f18ec4915ac9ed4ff36aa6dc6c217",
}
RULE = {"replayd": (3.0, 1.5), "recall": (1.5, 1.3), "pictures": (0.03, 1.3), "windowserver": (2.0, 1.3)}
NOISE = {"replayd": 0.3, "recall": 0.3, "pictures": 0.01, "windowserver": 0.5}
WITHOUT, PAUSED = 4, 5
HANDS = str(work / "hands")
invalid = []


def say(*parts):
    print(*parts, flush=True)


def run(*command, **options):
    return subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, **options)


def fetch(version):
    file, folder = work / f"{version}.zip", work / version
    address = f"https://github.com/Harsha0912/recall/releases/download/v{version}/Recall-{version}.zip"
    subprocess.run(["/usr/bin/curl", "-fsSL", "-m", "300", "--retry", "3", "-o", str(file), address], check=True)
    if run("/usr/bin/shasum", "-a", "256", str(file)).stdout.split()[0] != FILES[version]:
        sys.exit(f"STOPPED: {version} is another file")
    subprocess.run(["/usr/bin/ditto", "-x", "-k", str(file), str(folder)], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(folder / "Recall.app")], check=True)
    return folder / "Recall.app"


def version_of(app):
    return plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]


def times():
    found = {}
    for line in run("/bin/ps", "-axo", "pid=,time=,comm=").stdout.splitlines():
        pid, spent, name = line.split(None, 2)
        seconds = 0.0
        for part in spent.replace("-", ":").split(":"):
            seconds = seconds * 60 + float(part)
        found[int(pid)] = (name, seconds)
    return found


def kind(name):
    if name.endswith("/replayd"):
        return "replayd"
    if "Recall.app/" in name:
        return "recall"
    if name.endswith("/WindowServer"):
        return "windowserver"
    if name.endswith("/coreaudiod"):
        return "coreaudiod"
    return "others"


def spent(before, after, seconds):
    total = dict.fromkeys(("replayd", "recall", "windowserver", "coreaudiod", "others"), 0.0)
    single = {}
    for pid, (name, used) in after.items():
        more = used - (before[pid][1] if pid in before and before[pid][0] == name else 0.0)
        if more > 0:
            total[kind(name)] += more
            single[name.rsplit("/", 1)[-1]] = single.get(name.rsplit("/", 1)[-1], 0) + more
    top = sorted(((round(100 * v / seconds, 1), k) for k, v in single.items()), reverse=True)[:5]
    return {k: 100 * v / seconds for k, v in total.items()}, top


def photo(name):
    file = work / f"{name}.png"
    run("/usr/sbin/screencapture", "-x", str(file))
    if not file.exists():
        return []
    run("/usr/bin/sips", "-s", "format", "bmp", str(file), "--out", str(file.with_suffix(".bmp")))
    data = file.with_suffix(".bmp").read_bytes()
    start, width, height = (int.from_bytes(data[a:a + 4], "little", signed=True) for a in (10, 18, 22))
    row = (len(data) - start) // abs(height)
    rows = [data[start + i * row:start + (i + 1) * row] for i in range(abs(height))]
    rows = rows if height < 0 else rows[::-1]
    return rows[int(abs(height) * 0.06):]


def changed(one, other):
    return sum(a != b for a, b in zip(one, other)) if one and len(one) == len(other) else -1


class Recall:
    def __init__(self, version, turn, pictures=True):
        self.version, self.app, self.data = version, apps[version], work / f"data-{turn}"
        self.data.mkdir(mode=0o700)
        file = self.data / "config.json"
        file.write_text(json.dumps({"server": {"enabled": True, "port": 48213}, **({} if pictures else {"visualRecord": {"enabled": False}})}))
        file.chmod(0o600)
        run("/usr/bin/defaults", "delete", "io.github.harsha0912.recall")
        self.env = env = dict(os.environ, RECALL_DATA_DIR=str(self.data), RECALL_MODELS_DIR=str(work / "models"), RECALL_KEYCHAIN_SERVICE=f"stilltest.{os.getpid()}.{turn}")
        self.process = subprocess.Popen([str(self.app / "Contents/MacOS/RecallApp")], env=env, stdin=subprocess.DEVNULL, stdout=open(work / f"app-{turn}.log", "w"), stderr=subprocess.STDOUT)
        time.sleep(8)
        for title in ("Start recording", "Done"):
            for attempt in range(20):
                answer = run(HANDS, "press", str(self.process.pid), title).stdout.strip()
                if "not there" not in answer:
                    break
                time.sleep(2)
            say(" ", attempt, answer[:200])
            if not answer.endswith(" 0"):
                invalid.append(f"turn {turn} couldn't press {title}")
            time.sleep(3)

    def state(self):
        try:
            return json.loads((self.data / "app-status.json").read_text())
        except (OSError, ValueError):
            return {}

    def counts(self):
        text = " ".join(self.state().get("sources") or [])
        pick = lambda words: int(found[1]) if (found := re.search(words, text)) else -1
        return {"received": pick(r"frames: (\d+) received"), "kept": pick(r"(\d+) frames kept"), "moments": pick(r"(\d+) moments")}

    def pause(self):
        try:
            done = run(str(self.app / "Contents/MacOS/recall"), "pause", env=self.env, timeout=40)
            say("  PAUSE", done.returncode, (done.stdout + done.stderr).strip()[:200])
        except subprocess.TimeoutExpired:
            say("  PAUSE took too long")
        time.sleep(60)

    def quit(self):
        self.process.terminate()
        try:
            return self.process.wait(30)
        except subprocess.TimeoutExpired:
            self.process.kill()
            return f"killed {self.process.wait()}"


def watch(name, minutes, recall=None, wanted="recording"):
    rows = []
    for minute in range(minutes):
        before, count, began = times(), recall.counts() if recall else {}, time.time()
        time.sleep(60)
        seconds, after = time.time() - began, times()
        now = recall.counts() if recall else {}
        used, top = spent(before, after, seconds)
        used["pictures"] = (now["received"] - count["received"]) / seconds if recall else 0.0
        used["kept"] = (now["kept"] - count["kept"]) / seconds if recall else 0.0
        rows.append(used)
        say(f"  {name} minute {minute + 1}", {k: round(v, 2) for k, v in used.items()}, "most", top)
        if recall and (recall.process.poll() is not None or recall.state().get("state") != wanted):
            invalid.append(f"{name} wasn't {wanted} in minute {minute + 1}")
            break
    return rows


def middle(rows):
    return {k: round(statistics.median(row[k] for row in rows), 3) for k in rows[0]}


def average(rows):
    return {k: round(statistics.mean(row[k] for row in rows), 3) for k in rows[0]}


def in_front():
    asked = subprocess.run([HANDS, "serve"], input="front\n", capture_output=True, text=True, timeout=20).stdout.split()
    shown = run("/usr/bin/pgrep", "-x", "Garden").stdout.split()
    return bool(asked) and asked[0] in shown


def leftovers():
    return [pid for pid, (name, _) in times().items() if kind(name) == "recall"]


def layers(when):
    found = run(str(work / "layers")).stdout.split("\n")
    top = [line for line in found if line.startswith("layer 2147483630 ")]
    say(f"LAYERS {when}: 2147483630 {'YES ' + '; '.join(top) if top else 'no'} | others", "; ".join(line for line in found if line and line not in top)[:600])


def only_text(number, version, without):
    before = len(invalid)
    recall = Recall(version, f"{number}-text", pictures=False)
    run("/usr/bin/open", str(page))
    watch(f"settling only text {version}", 2, recall)
    rows = average(watch(f"only text {version}", 5, recall))
    layers(f"only text {version}")
    trouble = invalid[before:]
    del invalid[before:]
    say(f"ONLY TEXT turn {number} {version}", "NOT VALID " + "; ".join(trouble) if trouble else "VALID", f"windowserver without {without['windowserver']} only text {rows['windowserver']} replayd {rows['replayd']} recall {rows['recall']} others {rows['others']}")
    for source in recall.state().get("sources") or []:
        say("  SOURCE", source[:200])
    stop(number, recall)


def stop(number, recall):
    say("  QUIT", recall.quit())
    time.sleep(20)
    for pid in leftovers():
        say("  STILL THERE", pid)
        invalid.append(f"turn {number} left a helper behind")
        run("/bin/kill", "-KILL", str(pid))


def turn(number, version):
    fine = len(invalid)
    say(f"TURN {number} VERSION {version} BUNDLE {version_of(apps[version])}")
    without = average(watch(f"turn {number} without Recall", WITHOUT))
    layers(f"without Recall, turn {number}")
    recall = Recall(version, number)
    state = recall.state()
    say("  STATE", {k: state.get(k) for k in ("version", "state", "message", "accessibilityTrusted", "screenRecording", "microphone")})
    run("/usr/bin/open", str(page))
    first = watch(f"settling {version}", SETTLE // 60, recall)
    before = photo(f"before-{number}")
    if not in_front():
        invalid.append(f"turn {number} the page wasn't in front")
    time.sleep(10)
    rows = watch(f"calm {version}", CALM // 60, recall)
    moved = changed(before, photo(f"after-{number}"))
    result = average(rows)
    if not in_front():
        invalid.append(f"turn {number} the page wasn't in front at the end")
    layers(f"recording {version}")
    say(f"PICTURES turn {number} {version} a minute", [round(row["pictures"] * 60, 1) for row in rows])
    say(f"RESULT turn {number} {version} minutes {len(rows)} average {json.dumps(result)} middle {json.dumps(middle(rows))} lowest replayd {min(r['replayd'] for r in rows):.1f} highest {max(r['replayd'] for r in rows):.1f} screen rows changed {moved}")
    for source in recall.state().get("sources") or []:
        say("  SOURCE", source[:300])
    if version_of(apps[version]) != version or recall.state().get("version") not in (version, None):
        invalid.append(f"turn {number} isn't {version} any more")
    if recall.counts()["received"] <= 0:
        invalid.append(f"turn {number} never got a picture")
    if screen == "moving" and result["pictures"] < 0.1:
        invalid.append(f"turn {number} the movement brought only {result['pictures']} pictures a second")
    if screen == "moving" and result["kept"] < 0.05:
        say(f"WARNING turn {number} {version} kept only {result['kept']} pictures a second, so reading and saving pictures is hardly tested")
    if len(rows) < CALM // 60:
        invalid.append(f"turn {number} is too short")
    if result["others"] > 60:
        invalid.append(f"turn {number} was disturbed, others {result['others']}")
    if moved > (0 if screen == "still" else 60) or moved < 0:
        invalid.append(f"turn {number} the screen changed in {moved} rows")
    good = len(invalid)
    recall.pause()
    layers(f"paused {version}")
    paused = average(watch(f"paused {version}", PAUSED, recall, "paused"))
    server = [round(phase["windowserver"], 2) for phase in (without, paused, result)]
    up = [value - server[0] for value in server]
    answer = "NOT HIGHER WITH RECALL" if max(up) < 2 else "HIGHER WHEN PAUSED TOO" if up[1] >= 2 else "HIGHER ONLY WHILE RECORDING" if up[1] < 1 else "UNCLEAR"
    marks = ["NOT VALID" if good > fine else "", "PAUSE FAILED" if len(invalid) > good else ""]
    del invalid[good:]
    marks += [f"{name} DISTURBED, others {phase['others']:.0f}" for name, phase in (("without", without), ("paused", paused)) if phase["others"] > 60]
    say(*[mark for mark in marks if mark], f"WINDOWSERVER turn {number} {version} without {server[0]} paused {server[1]} recording {server[2]} -> {answer}")
    say(f"PAUSED turn {number} {version} {json.dumps(paused)}")
    stop(number, recall)
    if number <= 2:
        only_text(number, version, without)
    return result


def judge(results):
    for name, (least, times_more) in RULE.items():
        old = [r[name] for v, r in results if v == "1.0.5"]
        new = [r[name] for v, r in results if v == "1.0.10"]
        a, b = statistics.mean(old), statistics.mean(new)
        drift = max(max(old) - min(old), max(new) - min(new))
        more = b - a
        steady = abs(more) > 2 * drift
        big = abs(more) >= least and max(a, b) >= times_more * max(min(a, b), 0.01)
        higher = "1.0.10" if more > 0 else "1.0.5"
        if not steady and (drift >= least or abs(more) >= least):
            answer = "UNCLEAR, the same version drifts too much"
        elif not steady or abs(more) < NOISE[name]:
            answer = "NO DIFFERENCE"
        else:
            answer = f"{higher} HIGHER" if big else f"{higher} HIGHER, BUT UNDER THE LIMIT"
        say(f"{'NOT VALID, ' if invalid else ''}JUDGE {name}: 1.0.5 {old} 1.0.10 {new} drift {drift:.2f} -> {answer}")


work.mkdir(parents=True, exist_ok=True)
(work / "models").mkdir(exist_ok=True)
say("STILL RUN", "MACOS", run("/usr/bin/sw_vers", "-productVersion").stdout.strip(), "CPUS", os.cpu_count(), "ORDER", order, "SCREEN", screen, "RULE", RULE, "SETTLE", SETTLE, "CALM", CALM)
subprocess.run(["/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "5", str(here / "hands.swift"), "-o", HANDS], check=True)
subprocess.run(["/usr/bin/xcrun", "swiftc", "-O", str(here / "layers.swift"), "-o", str(work / "layers")], check=True)
page = work / "Garden.app"
(page / "Contents/MacOS").mkdir(parents=True)
subprocess.run(["/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "5", str(here / "still.swift"), "-o", str(page / "Contents/MacOS/Garden")], check=True)
(page / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": f"test.example.{screen}", "CFBundleName": "Garden", "CFBundleExecutable": "Garden", "CFBundlePackageType": "APPL"}))
subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(page)], check=True, capture_output=True)
apps = {version: fetch(version) for version in sorted(set(order))}
say(run(HANDS, "access").stdout.strip())
run("/usr/bin/open", str(page))
time.sleep(20)
results = [(version, turn(number, version)) for number, version in enumerate(order, 1)]
say("STILL END", "NOT VALID " + "; ".join(invalid) if invalid else "VALID")
judge(results)
sys.exit(4 if invalid else 0)
