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
    "Safari": ("com.apple.Safari", None),
}
WAITS = (0, 1, 3, 8)
WAYS = ("link", "typed", "tab", "letters")
TABS = 60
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


def whose(text, a, b):
    text = str(text)
    return "new" if f"n={b}" in text or f"Title {b}" in text or f"Heading {b}" in text else "old" if f"n={a}" in text or f"Title {a}" in text or f"Heading {a}" in text else f"other {text[:60]!r}"


def one_round(look, hands, bundle, middle, name, number, way, wait, state):
    a, b = f"{bundle[-4:]}{number:02d}a", f"{bundle[-4:]}{number:02d}b"
    target = address(b, wait)
    hands("key 37 cmd")
    hands("type " + address(a, to=target if way in ("link", "letters") else ""))
    hands("key 36")
    if not wait_for("loaded", a, 20):
        return note(f"ROUND {name} {state} {number} {way} wait {wait} NOT PLAYED, the first page")
    time.sleep(1.5)
    steps, reads, over = [], [], threading.Event()

    def act():
        if way == "letters":
            hands("key 37 cmd")
            steps.append((time.time(), "field chosen"))
            hands("type zq")
            steps.append((time.time(), "two letters typed"))
            time.sleep(0.8)
        if way == "tab":
            hands("key 17 cmd")
            steps.append((time.time(), "new tab"))
            time.sleep(0.8)
        if way in ("link", "letters"):
            steps.append((time.time(), "click"))
            hands(f"click {middle[0]} {middle[1]}")
        else:
            hands("key 37 cmd")
            steps.append((time.time(), "field chosen"))
            hands("type " + target)
            steps.append((time.time(), "typed"))
            time.sleep(0.4)
            steps.append((time.time(), "return"))
            hands("key 36")
        drawn = wait_for("drawn", b, 15)
        time.sleep(max(0, (drawn or time.time()) + wait + 1.5 - time.time()))
        over.set()

    actor = threading.Thread(target=act, daemon=True)
    actor.start()
    while not over.is_set():
        at = time.time()
        try:
            reads.append((at, json.loads(look("read " + bundle))))
        except ValueError:
            break
        time.sleep(0.02)
    actor.join(30)
    drawn, loaded = seen.get(("drawn", b)), seen.get(("loaded", b))
    if way == "tab":
        hands("key 13 cmd")
        time.sleep(0.8)
    if not drawn:
        return note(f"ROUND {name} {state} {number} {way} wait {wait} NOT PLAYED, the second page")
    kinds = ("title", "document", "area", "bar", "heading")
    start = steps[-1][0]
    news = {kind: next((round(at - drawn, 2) for at, read in reads if at >= start and whose(read.get(kind), a, b) == "new"), None) for kind in kinds}
    found = next((at_read for at_read, (at, read) in enumerate(reads) if at >= start and whose(read.get("title"), a, b) == "new"), None)
    note(f"ROUND {name} {state} {number} {way} wait {wait} | loaded {loaded - drawn if loaded else -1:.2f} after drawn | first new, seconds after drawn", json.dumps(news))
    if found is not None:
        read = reads[found][1]
        gap = reads[found][0] - reads[found - 1][0] if found else -1
        note("   AT THE FIRST NEW TITLE", json.dumps({kind: whose(read.get(kind), a, b) for kind in kinds}), "focused", read.get("focused"), "loaded", read.get("loaded"), "progress", read.get("progress"), f"last look before it {gap:.2f} s earlier, this look took {read.get('ms')} ms")
    marks, last = [(at, "STEP " + step) for at, step in steps], None
    for at, read in reads:
        now = {key: value for key, value in read.items() if key not in ("ms", "question")}
        if now != last:
            marks.append((at, json.dumps(now, ensure_ascii=False)[:420]))
        last = now
    for at, words in sorted(marks):
        note(f"   {at - drawn:+.2f}", words)
    return True


def about(look, bundle, tabs, name):
    said = look("about " + bundle)
    note("FIELD", name, "tabs", tabs, said)
    return json.loads(said)


def main():
    note("ORDER every look asks title, window address, field, page address, heading, one after the other")
    note("ACCESS", run(work / "look", "access")[1], "MACOS", run("/usr/bin/sw_vers", "-productVersion")[1])
    look, hands = Helper("read"), Helper("hands")
    played = 0
    for name, (bundle, folder) in BROWSERS.items():
        app = f"/Applications/{name}.app"
        if not pathlib.Path(app).exists():
            note("MISSING", name)
            continue
        if folder:
            note("MARK", name, run("/usr/bin/xattr", "-p", "com.apple.quarantine", app)[0] == 0, "REMOVED", run("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", app, limit=120)[0])
        first = f"{bundle[-4:]}xxa"
        show(name, folder, address(first))
        note("START", name, bool(wait_for("loaded", first, 90)), run("/usr/bin/defaults", "read", app + "/Contents/Info", "CFBundleShortVersionString")[1])
        time.sleep(3)
        try:
            place = about(look, bundle, 1, name + " plain")
            middle = (place["x"], place["y"])
        except (ValueError, KeyError):
            note("NO WINDOW", name)
            continue
        ways = WAYS if folder else ("link", "typed")
        halves = [[(way, wait, half) for way in ways for wait in WAITS] for half in range(2 if folder else 1)]
        for half in halves:
            random.Random(5).shuffle(half)
        enhanced = False
        for number, (way, wait, half) in enumerate(one for part in halves for one in part):
            if time.time() - BEGAN > LIMIT - 200:
                note("NO TIME", name, number)
                break
            if half and not enhanced and bundle == "com.google.Chrome":
                enhanced = True
                note("ENHANCED", name, look("enhance " + bundle))
                time.sleep(3)
            played += one_round(look, hands, bundle, middle, name, number, way, wait, "enhanced" if enhanced else "plain") is True
        if folder:
            show(name, folder, *[address(f"{bundle[-4:]}t{at:02d}a") for at in range(TABS - 1)])
            wait_for("loaded", f"{bundle[-4:]}t{TABS - 2:02d}a", 60)
            time.sleep(5)
            about(look, bundle, TABS, name + (" enhanced" if enhanced else " plain"))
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
signal.alarm(0)
sealed = False
try:
    sealed = seal()
except Exception:
    pass
say("DONE" if sealed else "NOT SEALED")
sys.exit(0 if sealed else 1)
