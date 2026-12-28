#!/usr/bin/python3
"""Opens made-up local pages in Chrome or Safari beside a prebuilt Recall and writes down when each page came.
Only for a throwaway cloud Mac. Usage: run.py ZIP COMMIT WAY SEED [safari], WAY is link, typed or tab."""
import datetime, hashlib, http.server, json, os, pathlib, random, re, shutil, signal, subprocess, sys, threading, time, traceback, urllib.parse
from concurrent.futures import ThreadPoolExecutor

HERE = pathlib.Path(__file__).resolve().parent
if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RECALL_CLOUD_JOB") != "1" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for a throwaway cloud Mac.")
ZIP, COMMIT, WAY, SEED = pathlib.Path(sys.argv[1]).resolve(), sys.argv[2], sys.argv[3], int(sys.argv[4])
if WAY not in ("link", "typed", "tab"):
    sys.exit("WAY is link, typed or tab")
BEGAN = time.time()
WORK = pathlib.Path("/private/tmp/recallcrash")
OUT = pathlib.Path(os.environ["RUNNER_TEMP"]) / "sealed"
APP = WORK / "app/build/Recall.app/Contents/MacOS"
NAME, ID = ("Safari", "com.apple.Safari") if sys.argv[5:] == ["safari"] else ("Google Chrome", "com.google.Chrome")
BROWSER = f"/Applications/{NAME}.app"
SIZE = 6_000_000
WAITS = (0, 1, 3, 10)
TIMES = 3 if WAY == "link" else 2
LAST_ROUND = 960
FRUIT = "apple cherry fennel parsley radish spinach lettuce pumpkin carrot celery lavender rosemary thyme oregano chive leek turnip quince plum pear peach apricot walnut hazel".split()
notes, rounds, seen = [], [], {}
FIRST, SECOND = "one.localhost", "two.localhost"


def say(*words):
    print(*words, flush=True)


def note(*words):
    notes.append(f"{time.time() - BEGAN:7.1f} " + " ".join(str(word) for word in words))


def run(*command, limit=60, env=None):
    try:
        done = subprocess.run([str(word) for word in command], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit)
        return done.returncode, (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return None, f"no answer in {limit} s"


class Pages(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        asked = urllib.parse.urlparse(self.path)
        name, fields = asked.path.strip("/"), dict(urllib.parse.parse_qsl(asked.query))
        kind, body, status = "text/plain", b"", 200
        if name in ("drawn", "loaded"):
            seen[(name, fields.get("n"))] = time.time()
        elif name == "late":
            time.sleep(min(15, float(fields.get("wait", 0))))
            kind, body = "image/svg+xml", b"<svg xmlns='http://www.w3.org/2000/svg' width='60' height='60'><rect width='60' height='60'/></svg>"
        elif name in ("a", "b"):
            seen[("asked", fields.get("n"))] = time.time()
            kind, body = "text/html; charset=utf-8", page(name, fields)
        else:
            status = 404
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass

    def log_message(self, *_):
        pass


def page(name, fields):
    n, wait = fields.get("n", "x"), float(fields.get("wait", 0))
    color, word, title = ("#00a040", "garden", "Garden") if name == "a" else ("#ff00c8", "orchard", "Orchard")
    text = "".join(f"<p>{word}{n} line {i} about {FRUIT[(i * 5 + sum(map(ord, n))) % len(FRUIT)]} and travel plans.</p>" for i in range(9))
    late = f"<img src='/late?wait={wait}&n={n}' width=60 height=60>" if wait else ""
    link = f"<a href='{fields['to']}' style='position:fixed;inset:0;display:block'></a>" if "to" in fields else ""
    script = f"requestAnimationFrame(()=>requestAnimationFrame(()=>fetch('/drawn?n={n}')));addEventListener('load',()=>fetch('/loaded?n={n}'));let k=0;setInterval(()=>{{document.getElementById('s').style.background=k++%2?'#000':'#fff'}},500)"
    link = link.replace("&", "&amp;")
    return f"<!doctype html><meta charset=utf-8><title>{title} {n}</title><style>body{{background:{color};color:#000;font:26px system-ui;margin:2em}}</style><h1>{word}{n}</h1>{late}{text}{link}<div id=s style='position:fixed;right:40px;top:40px;width:60px;height:60px;background:#000'></div><script>{script}</script>".encode()


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
PORT = server.server_address[1]


def address(name, **fields):
    return f"http://{FIRST if name == 'a' else SECOND}:{PORT}/{name}?{urllib.parse.urlencode(fields)}"


class Helper:
    def __init__(self, *command):
        self.process = subprocess.Popen([str(word) for word in command], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        self.lock = threading.Lock()

    def __call__(self, line):
        with self.lock:
            self.process.stdin.write(line + "\n")
            self.process.stdin.flush()
            return self.process.stdout.readline().strip()


def compile_tools():
    for tool in ("hands", "look"):
        done = run("/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "5", HERE / f"{tool}.swift", "-o", WORK / tool, limit=300)
        note("COMPILED", tool, done[0], done[1][-300:] if done[0] else "")
        if done[0]:
            raise RuntimeError(f"{tool} doesn't compile")


class Recall:
    def __init__(self):
        self.data = WORK / "pages/data"
        self.data.mkdir(parents=True, mode=0o700)
        config = self.data / "config.json"
        config.write_text(json.dumps({"excludedHosts": [SECOND]}))
        config.chmod(0o600)
        self.env = dict(os.environ, RECALL_DATA_DIR=str(self.data), RECALL_MODELS_DIR=str(WORK / "models"), RECALL_KEYCHAIN_SERVICE=f"crashtest.{os.getpid()}.pages", RECALL_TEST_HOOKS="1", RECALL_VIDEO_SEGMENT_SECONDS="30")
        self.process = subprocess.Popen([str(APP / "RecallApp")], env=self.env, stdin=subprocess.DEVNULL, stdout=open(WORK / "app.log", "w"), stderr=subprocess.STDOUT)
        time.sleep(8)
        for title in ("Start recording", "Done"):
            for _ in range(25):
                said = run(WORK / "hands", "press", self.process.pid, title, env=dict(os.environ, RECALL_CLOUD_JOB="1"))[1]
                if "not there" not in said or title == "Done" and self.state().get("state") == "recording":
                    break
                time.sleep(2)
            note("PRESS", title, said)
            time.sleep(3)

    def state(self):
        try:
            return json.loads((self.data / "app-status.json").read_text())
        except (OSError, ValueError):
            return {}

    def cli(self, *words, limit=60):
        return run(APP / "recall", *words, env=self.env, limit=limit)


def open_browser():
    options = []
    if NAME != "Safari":
        note("MARK", run("/usr/bin/xattr", "-p", "com.apple.quarantine", BROWSER)[0] == 0, "REMOVED", run("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", BROWSER)[0])
        options = ["--args", "--no-first-run", "--no-default-browser-check", "--window-position=0,30", "--window-size=1020,700", f"--user-data-dir={WORK}/chrome"]
    note("OPEN", run("/usr/bin/open", *(["-na", NAME, *options] if options else ["-a", NAME]), address("a", n="start"))[0])
    end = time.time() + 90
    while ("drawn", "start") not in seen and time.time() < end:
        time.sleep(0.1)
    if ("drawn", "start") not in seen:
        raise RuntimeError(f"{NAME} didn't open the first page")
    note("BROWSER", NAME, run("/usr/bin/defaults", "read", BROWSER + "/Contents/Info", "CFBundleShortVersionString")[1])
    time.sleep(3)


def go(hands, where):
    hands("key 37 cmd")
    time.sleep(0.2)
    hands("type " + where)
    hands("key 36")


def wait_for(kind, n, seconds):
    end = time.time() + seconds
    while (kind, n) not in seen and time.time() < end:
        time.sleep(0.01)
    return seen.get((kind, n))


def play(number, wait, shoot, hands):
    a, b = f"{number:02d}a", f"{number:02d}b"
    target = address("b", n=b, wait=wait)
    one = {"number": number, "wait": wait}
    hands("focus " + ID)
    go(hands, address("a", n=a, **({"to": target} if WAY == "link" else {})))
    one["a"] = wait_for("drawn", a, 15)
    time.sleep(8)
    if WAY == "tab":
        hands("key 17 cmd")
        time.sleep(1)
    one["began"] = time.time()
    if WAY == "link":
        hands("click 500 420")
    else:
        go(hands, target)
    one["drawn"] = wait_for("drawn", b, 15)
    if one["drawn"] and shoot:
        time.sleep(max(0, one["drawn"] + max(wait * 0.6, 0.5) - time.time()))
        shot = WORK / f"shots/{b}.png"
        run("/usr/sbin/screencapture", "-x", "-D", "1", shot, limit=15)
        one["shot"] = str(shot)
    if one["drawn"]:
        time.sleep(max(0, one["drawn"] + wait + 7 - time.time()))
    one["loaded"], one["left"] = seen.get(("loaded", b)), time.time()
    if WAY == "tab":
        hands("key 13 cmd")
        time.sleep(1)
    rounds.append(one)


def pictures(recall):
    folder = WORK / "frames"
    folder.mkdir()
    moments = sorted({int(second) for one in rounds if one["a"] for second in range(int(one["a"]) - 1, int(one["left"]) + 8)})

    def take(second):
        file = folder / f"{second}.png"
        said = recall.cli("frame", "--at", datetime.datetime.fromtimestamp(second).strftime("%Y-%m-%d %H:%M:%S"), "--out", file, limit=60)
        found = re.search(r"from (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d(?:\.\d+)?)", said[1])
        return (found[1], file) if said[0] == 0 and found and file.exists() else (said[1][:160], None)

    with ThreadPoolExecutor(3) as pool:
        taken = list(pool.map(take, moments))
    kept, wrong = {}, [said for said, file in taken if file is None]
    answers = {second: (text, None) if file is None else (None, text) for second, (text, file) in zip(moments, taken)}
    for text, file in taken:
        if file is None:
            continue
        digest = hashlib.sha256(file.read_bytes()).hexdigest()
        kept.setdefault((text, digest), file)
    note("ASKED", len(moments), "PICTURES", len(kept), "NO ANSWER", len(wrong), wrong[:3])
    files = {str(file): text for (text, _), file in kept.items()}
    rows = []
    names = list(files)
    for at in range(0, len(names), 60):
        for line in run(WORK / "look", "shares", *names[at:at + 60], limit=120, env=dict(os.environ))[1].splitlines():
            row = json.loads(line)
            stamp = files.get(row["file"])
            if stamp:
                rows.append({"at": moment(stamp), "stamp": stamp, **row})
    return sorted(rows, key=lambda row: row["at"]), answers


def each_second(one, rows, answers):
    shown = {row["stamp"] for row in rows if row.get("second", 0) > 2}
    read = {row["stamp"] for row in rows if "error" not in row}
    counts, reasons = {"second page": 0, "another picture from then": 0, "only an earlier picture": 0, "UNCLEAR": 0}, {}
    for second in range(int(one["drawn"]) + 1, int(one["left"]) + 1):
        reason, stamp = answers.get(second, ("never asked", None))
        if stamp is not None and stamp not in read:
            reason = "picture not readable"
        if reason is not None:
            counts["UNCLEAR"] += 1
            reason = re.sub(r"\d", "0", reason)[:160]
            reasons[reason] = reasons.get(reason, 0) + 1
        elif stamp in shown:
            counts["second page"] += 1
        elif moment(stamp) >= one["drawn"]:
            counts["another picture from then"] += 1
        else:
            counts["only an earlier picture"] += 1
    return counts, reasons


def moment(stamp):
    return datetime.datetime.fromisoformat(stamp).timestamp()


def words(recall, one):
    found = {}
    for word in (f"garden{one['number']:02d}a", f"orchard{one['number']:02d}b"):
        said = recall.cli("search", word, "--mode", "keyword", "--json", "--limit", "10")
        try:
            rows = json.loads(said[1])
            rows = rows if isinstance(rows, list) else rows.get("results", [])
            found[word] = [{key: str(row.get(key))[:200] for key in ("kind", "source", "url", "windowTitle", "title", "timestamp", "startedAt", "text", "excerpt") if key in row} for row in rows if word in json.dumps(row)]
        except ValueError:
            found[word] = said[1][:200]
    return found


def report(recall):
    (rows, answers), good = pictures(recall), 0
    totals = {}
    for one in rounds:
        number, wait, drawn = one["number"], one["wait"], one["drawn"]
        if not drawn or not one["a"]:
            note("ROUND", number, "wait", wait, "NOT PLAYED", "first page", one["a"], "second page", drawn)
            continue
        inside = [row for row in rows if one["a"] - 1 <= row["at"] <= one["left"] + 7]
        first = [row for row in inside if row.get("first", 0) > 20 and row["at"] < drawn]
        second = [row for row in inside if row.get("second", 0) > 2]
        shot = json.loads(run(WORK / "look", "shares", one["shot"])[1].splitlines()[0]) if one.get("shot") else {}
        counts = bool(first) and (not one.get("shot") or shot.get("second", 0) > 20)
        good += counts
        total = totals.setdefault(wait, [0, 0, 0, 0])
        total[0] += 1
        total[1] += bool(second)
        total[2] += len(second)
        seconds, reasons = each_second(one, rows, answers)
        total[3] += seconds["UNCLEAR"]
        note(f"ROUND {number} wait {wait} counts {counts} | drawn +{drawn - one['began']:.2f} after the click, loaded {one['loaded'] - drawn if one['loaded'] else -1:.2f} after drawn"
             f" | first page in {len(first)} pictures | second page in {len(second)}, seconds after drawn {[round(row['at'] - drawn) for row in second]}, share {[round(row['second']) for row in second][:12]}"
             f" | on the screen {shot.get('second')}")
        note("   seconds with the second page on the screen:", json.dumps(seconds), "why unclear:", json.dumps(reasons, ensure_ascii=False))
        note("   words", json.dumps(words(recall, one), ensure_ascii=False)[:1500])
    note("TOTALS wait: rounds, rounds with the second page, pictures of it, unclear seconds:", json.dumps(totals))
    return rows, good


def seal(rows):
    folder = WORK / "hidden"
    folder.mkdir(exist_ok=True)
    chosen = [row for row in rows if row.get("second", 0) > 2][:10] + [row for row in rows if row.get("first", 0) > 20][:4]
    for at, row in enumerate(chosen):
        run("/usr/bin/sips", "-s", "format", "jpeg", "-s", "formatOptions", "45", "--resampleWidth", "700", row["file"], "--out", folder / f"{at:02d}-{int(row['at'])}.jpg")
    (folder / "result.txt").write_text("\n".join(notes)[-1_500_000:])
    packed, half = WORK / "result.tar", WORK / "result.sealed"
    run("/usr/bin/tar", "-C", folder, "-cf", packed, ".")
    if packed.stat().st_size > SIZE:
        run("/usr/bin/tar", "-C", folder, "-cf", packed, "./result.txt")
    with open(packed, "ab") as file:
        file.write(b"\0" * max(0, SIZE - packed.stat().st_size))
    done = subprocess.run(["/usr/bin/openssl", "smime", "-encrypt", "-binary", "-aes256", "-outform", "DER", "-in", str(packed), "-out", str(half), str(HERE / "lock.pem")], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
    if done.returncode:
        return False
    OUT.mkdir(parents=True, exist_ok=True)
    shutil.move(str(half), str(OUT / "result.sealed"))
    return True


def main():
    if WORK.exists():
        shutil.rmtree(WORK)
    (WORK / "shots").mkdir(parents=True)
    note("UNPACKED", run("/usr/bin/ditto", "-x", "-k", ZIP, WORK, limit=300)[0])
    built = (WORK / "commit.txt").read_text().strip()
    note("APP", built, "MACOS", run("/usr/bin/sw_vers", "-productVersion")[1], "WAY", WAY, "SEED", SEED)
    if built != COMMIT:
        raise RuntimeError("this app is from another commit")
    compile_tools()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    hands = Helper(WORK / "hands", "serve")
    recall = Recall()
    open_browser()
    state = recall.state()
    note("STATUS", json.dumps({key: state.get(key) for key in ("state", "message", "accessibilityTrusted", "screenRecording")}))
    if state.get("state") != "recording":
        raise RuntimeError("Recall isn't recording")
    plan = [(wait, at < TIMES - 1) for at in range(TIMES) for wait in WAITS]
    random.Random(SEED).shuffle(plan)
    for number, (wait, shoot) in enumerate(plan, 1):
        if time.time() - BEGAN > LAST_ROUND:
            note("NO TIME for round", number)
            break
        play(number, wait, shoot, hands)
    say("PLAYED", len(rounds), "of", len(plan))
    time.sleep(45)
    log = run("/usr/bin/log", "show", "--info", "--style", "compact", "--last", f"{int(time.time() - BEGAN)}s", "--predicate", 'subsystem == "io.github.harsha0912.recall"', limit=180)[1]
    note("QUIT", recall.cli("quit")[1][:120])
    try:
        recall.process.wait(40)
    except subprocess.TimeoutExpired:
        note("DIDN'T QUIT")
        recall.process.kill()
        recall.process.wait()
    rows, good = report(recall)
    note("LOG\n" + "\n".join(line[:400] for line in log.splitlines() if "visual" in line)[-400_000:])
    say("MEASURED", "yes" if good >= 0.75 * len(plan) else "NOT ENOUGH")
    return rows


def too_long(*_):
    raise TimeoutError("over the time limit")


signal.signal(signal.SIGALRM, too_long)
signal.alarm(1980)
rows = []
try:
    rows = main()
except BaseException:
    note("STOPPED", traceback.format_exc()[-3000:])
    say("NOT MEASURED")
signal.alarm(0)
sealed = False
try:
    sealed = seal(rows)
except Exception as error:
    say("SEAL", type(error).__name__)
say("SEALED" if sealed else "NOT SEALED")
subprocess.run(["/usr/bin/killall", "-KILL", NAME], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
sys.exit(0 if sealed else 1)
