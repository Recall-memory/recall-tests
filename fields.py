import http.server, json, os, pathlib, shutil, signal, subprocess, sys, threading, time, traceback, urllib.parse

if os.environ.get("CLOUD_JOB") != "1" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for cloud Macs. Nothing was opened.")
here = pathlib.Path(__file__).resolve().parent
work = pathlib.Path(sys.argv[1])
out = pathlib.Path(sys.argv[2])
BEGAN, SIZE, LIMIT = time.time(), 200_000, 780
OPTIONS = ["--no-first-run", "--no-default-browser-check", "--host-resolver-rules=MAP * 127.0.0.1", "--disable-features=HttpsUpgrades,HttpsFirstBalancedMode,HttpsFirstBalancedModeAutoEnable"]
BROWSERS = {
    "Google Chrome": ("com.google.Chrome", "chrome"),
    "Microsoft Edge": ("com.microsoft.edgemac", "edge"),
}
HOST, WAYS, TIMES = "www.harbor.example", ("push", "auto", "part", "text"), (1, 5, 30)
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
        if name in ("drawn", "loaded", "moved"):
            seen.setdefault((name, fields.get("n")), time.time())
        elif name == "page":
            n, way = fields.get("n", "x"), fields.get("way")
            moved = f"fetch('/moved?n={n}')"
            push = f"history.pushState({{}},'','/other?n={n}');{moved}"
            target = {"push": f"href='#' onclick=\"event.preventDefault();{push}\"", "part": f"href='#part' onclick=\"{moved}\"", "text": f"href='#:~:text=Text%20of' onclick=\"{moved}\""}.get(way)
            link = f"<a {target} style='position:fixed;inset:0;display:block'></a>" if target else ""
            alone = f"setTimeout(()=>{{{push}}},4000);" if way == "auto" else ""
            script = f"requestAnimationFrame(()=>requestAnimationFrame(()=>fetch('/drawn?n={n}')));addEventListener('load',()=>{{fetch('/loaded?n={n}');{alone}}})"
            kind, body = "text/html", f"<!doctype html><meta charset=utf-8><title>Title {n}</title><h1>Heading {n}</h1><p>Text of {n}</p><p id=part style='margin-top:1500px'>Part of {n}</p>{link}<script>{script}</script>".encode()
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


def serve():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.server_address[1]


PORT = serve()


def address(n, way=""):
    return f"http://{HOST}:{PORT}/page?" + urllib.parse.urlencode({"n": n, **({"way": way} if way else {})})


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


def told(row):
    return {key: row.get(key, "none") for key in ("title", "bar", "document", "area", "focused")} if "error" not in row else row


def moving_page(look, hands, name, folder, bundle, way, n):
    show(name, folder, address(n, way))
    came = bool(wait_for("loaded", n, 15))
    time.sleep(1.2)
    last = told(json.loads(look(f"read {bundle}")))
    note("BEFORE", name, way, "loaded", came, json.dumps(last))
    if way != "auto":
        place = json.loads(look(f"about {bundle}"))
        if "x" not in place:
            note("BROKEN", name, way, "no window")
            return
        hands(f"click {place['x']} {place['y']}")
    moved, at, left = None, time.time(), list(TIMES)
    while time.time() - (moved or at) < (TIMES[-1] + 1 if moved else 8):
        moved = moved or seen.get(("moved", n))
        row, now = told(json.loads(look(f"read {bundle}"))), time.time()
        words = "not moved yet" if moved is None else f"after {now - moved:.2f} s"
        due = moved is not None and left and now - moved >= left[0]
        if row != last or due:
            note("CHANGED" if row != last else "SAME", name, way, words, json.dumps(row))
            last = row
        while left and moved is not None and now - moved >= left[0]:
            left.pop(0)
        time.sleep(0.08 if moved is None or now - moved < 6 else 0.4)
    note("OVER", name, way, "moved", moved is not None)


def main():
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
        for way in WAYS:
            try:
                moving_page(look, hands, name, folder, bundle, way, f"{bundle[-4:]}{way}")
                played += 1
            except (ValueError, KeyError) as problem:
                note("BROKEN", name, way, repr(problem))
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
