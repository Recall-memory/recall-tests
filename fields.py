import http.server, json, os, pathlib, random, shutil, signal, subprocess, sys, threading, time, traceback, urllib.parse

if os.environ.get("CLOUD_JOB") != "1" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for cloud Macs. Nothing was opened.")
here = pathlib.Path(__file__).resolve().parent
work = pathlib.Path(sys.argv[1])
out = pathlib.Path(sys.argv[2])
BEGAN, SIZE, LIMIT = time.time(), 3_000_000, 1500
OPTIONS = ["--no-first-run", "--no-default-browser-check"]
BROWSERS = {
    "Google Chrome": ("com.google.Chrome", "chrome"),
    "Microsoft Edge": ("com.microsoft.edgemac", "edge"),
}
TABS = (1, 60)
PHASE = 100
BATCHES = 40
notes, seen = [], {}


def say(*words):
    print(*words, flush=True)


def note(*words):
    notes.append(f"{time.time() - BEGAN:7.1f} " + " ".join(str(word) for word in words))


def run(*command, limit=60):
    try:
        done = subprocess.run([str(word) for word in command], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit)
        return done.returncode, (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return None, f"no answer in {limit} s"


class Pages(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        asked = urllib.parse.urlparse(self.path)
        name, fields = asked.path.strip("/"), dict(urllib.parse.parse_qsl(asked.query))
        kind, body = "text/plain", b""
        if name in ("drawn", "loaded"):
            seen[(name, fields.get("n"))] = time.time()
        elif name == "late":
            time.sleep(min(15, float(fields.get("wait", 0))))
            kind, body = "image/svg+xml", b"<svg xmlns='http://www.w3.org/2000/svg' width='60' height='60'><rect width='60' height='60'/></svg>"
        elif name == "page":
            n, wait, to = fields.get("n", "x"), float(fields.get("wait", 0)), fields.get("to")
            late = f"<img src='/late?wait={wait}&n={n}' width=60 height=60>" if wait else ""
            link = f"<a href='{to}' style='position:fixed;inset:0;display:block'></a>".replace("&", "&amp;") if to else ""
            script = f"requestAnimationFrame(()=>requestAnimationFrame(()=>fetch('/drawn?n={n}')));addEventListener('load',()=>fetch('/loaded?n={n}'))"
            kind, body = "text/html", f"<!doctype html><meta charset=utf-8><title>Title {n}</title><h1>Heading {n}</h1>{late}<p>Text of {n}</p>{link}<script>{script}</script>".encode()
        self.send_response(200)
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


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
threading.Thread(target=server.serve_forever, daemon=True).start()


def address(n, wait=0, to=""):
    return f"http://{'one' if n.endswith('a') else 'two'}.localhost:{server.server_address[1]}/page?" + urllib.parse.urlencode({"n": n, "wait": wait, **({"to": to} if to else {})})


class Helper:
    def __init__(self, kind):
        self.process = subprocess.Popen([str(work / "look"), kind], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)

    def __call__(self, line):
        self.process.stdin.write(line + "\n")
        self.process.stdin.flush()
        return self.process.stdout.readline().strip()


def wait_for(kind, n, seconds):
    end = time.time() + seconds
    while (kind, n) not in seen and time.time() < end:
        time.sleep(0.01)
    return seen.get((kind, n))


def show(name, folder, *where):
    if folder:
        return run("/usr/bin/open", "-na", name, "--args", *OPTIONS, f"--user-data-dir={work}/{folder}", *where, limit=30)
    return run("/usr/bin/open", "-a", name, *where, limit=30)


def busy(on, running=[]):
    while running:
        running.pop().kill()
    if on:
        for _ in range(os.cpu_count() or 4):
            running.append(subprocess.Popen(["/usr/bin/yes"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL))


def middle_and_worst(values):
    values = sorted(values)
    return {"count": len(values), "middle": values[len(values) // 2] if values else None, "worst": values[-5:]}


def phase(look, hands, bundle, name, tabs, load):
    rows, missing = [], 0
    until = time.time() + PHASE
    look("mark " + bundle)
    while time.time() < until:
        hands("key 45 cmd")
        row = json.loads(look("fresh " + bundle))
        if "error" in row:
            missing += 1
            look("mark " + bundle)
            continue
        rows.append(row)
        hands("key 13 cmd")
        time.sleep(0.25)
        look("mark " + bundle)
    slow = [row for row in rows if row["first_us"] > 100_000]
    twice = [row for row in slow if row["second_us"] > 100_000]
    note("WINDOWS", name, "tabs", tabs, "load", load, json.dumps({
        "new_windows": len(rows), "not_seen": missing, "first_over_100_ms": len(slow), "first_over_200_ms": sum(row["first_us"] > 200_000 for row in rows), "second_over_200_ms": sum(row["second_us"] > 200_000 for row in slow), "two_in_a_row": len(twice),
        "first_us": middle_and_worst([row["first_us"] for row in rows]),
        "second_us": middle_and_worst([row["second_us"] for row in rows]),
        "questions": 20 * sum("unanswered" in row for row in rows),
        "unanswered": sum(row.get("unanswered", 0) for row in rows),
        "slowest_question_us": middle_and_worst([row["question_slowest_us"] for row in rows if "question_slowest_us" in row]),
        "question_over_250_ms": sum(row.get("question_slowest_us", 0) > 250_000 for row in rows),
        "first_without_field": sum(not row["first_found"] for row in rows),
        "second_without_field": sum(not row["second_found"] for row in rows),
    }))


def batches(look, hands, bundle, name, tabs, load):
    first, second, without, rounds = [], [], 0, 0
    until = time.time() + BATCHES
    while time.time() < until:
        look("mark " + bundle)
        for _ in range(10):
            hands("key 45 cmd")
        time.sleep(0.3)
        row = json.loads(look("batch " + bundle))
        first += row["first_us"]
        second += row["second_us"]
        without += row["first_without_field"]
        rounds += 1
        for _ in row["first_us"]:
            hands("key 13 cmd")
        time.sleep(1)
    pairs = list(zip(first, second))
    note("AT ONCE", name, "tabs", tabs, "load", load, json.dumps({
        "rounds": rounds, "new_windows": len(first), "first_over_100_ms": sum(one > 100_000 for one in first),
        "first_over_200_ms": sum(one > 200_000 for one in first),
        "two_in_a_row": sum(one > 100_000 and other > 100_000 for one, other in pairs),
        "first_us": middle_and_worst(first), "second_us": middle_and_worst(second), "first_without_field": without,
    }))


def main():
    note("CORES", os.cpu_count())
    note("ACCESS", run(work / "look", "access")[1], "MACOS", run("/usr/bin/sw_vers", "-productVersion")[1])
    look, hands = Helper("read"), Helper("hands")
    played = 0
    for name, (bundle, folder) in BROWSERS.items():
        app = f"/Applications/{name}.app"
        if not pathlib.Path(app).exists():
            note("MISSING", name)
            continue
        note("MARK", name, run("/usr/bin/xattr", "-p", "com.apple.quarantine", app)[0] == 0, "REMOVED", run("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", app, limit=120)[0])
        first = f"{bundle[-4:]}xxa"
        show(name, folder, address(first))
        note("START", name, bool(wait_for("loaded", first, 90)), run("/usr/bin/defaults", "read", app + "/Contents/Info", "CFBundleShortVersionString")[1])
        time.sleep(3)
        for tabs in TABS:
            if tabs > 1:
                show(name, folder, *[address(f"{bundle[-4:]}t{at:02d}a") for at in range(tabs - 1)])
                wait_for("loaded", f"{bundle[-4:]}t{tabs - 2:02d}a", 60)
                time.sleep(5)
            for load in ("quiet", "busy"):
                busy(load == "busy")
                time.sleep(3)
                try:
                    phase(look, hands, bundle, name, tabs, load)
                    batches(look, hands, bundle, name, tabs, load)
                    played += 1
                except (ValueError, KeyError) as problem:
                    note("PHASE BROKEN", name, tabs, load, repr(problem))
                finally:
                    busy(False)
        run("/usr/bin/killall", "-KILL", name)
        time.sleep(2)
    note("PLAYED", played)


def seal():
    text = "\n".join(notes).encode()[:SIZE]
    (work / "result.txt").write_bytes(text + b"\n" * (SIZE - len(text)))
    done = subprocess.run(["/usr/bin/openssl", "smime", "-encrypt", "-binary", "-aes256", "-outform", "DER", "-in", str(work / "result.txt"), "-out", str(work / "result.sealed"), str(here / "lock.pem")], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
    if done.returncode:
        return False
    out.mkdir(parents=True, exist_ok=True)
    shutil.move(str(work / "result.sealed"), str(out / "result.sealed"))
    return True


def too_long(*_):
    raise TimeoutError("over the time limit")


signal.signal(signal.SIGALRM, too_long)
signal.alarm(LIMIT)
try:
    main()
except BaseException:
    note("STOPPED", traceback.format_exc()[-2000:])
busy(False)
signal.alarm(0)
sealed = False
try:
    sealed = seal()
except Exception:
    pass
say("DONE" if sealed else "NOT SEALED")
sys.exit(0 if sealed else 1)
