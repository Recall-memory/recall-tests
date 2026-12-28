import http.server, json, os, pathlib, shutil, signal, ssl, subprocess, sys, threading, time, traceback, urllib.parse

if os.environ.get("CLOUD_JOB") != "1" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for cloud Macs. Nothing was opened.")
here = pathlib.Path(__file__).resolve().parent
work = pathlib.Path(sys.argv[1])
out = pathlib.Path(sys.argv[2])
BEGAN, SIZE, LIMIT = time.time(), 200_000, 780
OPTIONS = ["--no-first-run", "--no-default-browser-check", "--host-resolver-rules=MAP * 127.0.0.1", "--ignore-certificate-errors", "--disable-features=HttpsUpgrades,HttpsFirstBalancedMode,HttpsFirstBalancedModeAutoEnable"]
BROWSERS = {
    "Google Chrome": ("com.google.Chrome", "chrome"),
    "Microsoft Edge": ("com.microsoft.edgemac", "edge"),
}
HOSTS = ("one.localhost", "www.one.localhost", "harbor.example", "www.harbor.example", "my.harbor.example", "www.example.com")
HOLD = 2.5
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
            time.sleep(min(15, float(fields.get("hold", 0))))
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


def serve(secure):
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    if secure:
        made = subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=made-up", "-keyout", str(work / "made.key"), "-out", str(work / "made.pem")], stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
        note("CERTIFICATE", made.returncode)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(work / "made.pem", work / "made.key")
        server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.server_address[1]


PORTS = {"http": serve(False), "https": serve(True)}


def address(n, scheme="http", host="one.localhost", hold=0, to=""):
    return f"{scheme}://{host}:{PORTS[scheme]}/page?" + urllib.parse.urlencode({"n": n, **({"hold": hold} if hold else {}), **({"to": to} if to else {})})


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


def finished_page(look, name, folder, bundle, scheme, host, n):
    show(name, folder, address(n, scheme, host))
    came = bool(wait_for("loaded", n, 15))
    time.sleep(0.7)
    note("FINISHED", name, scheme, host, "loaded", came, json.dumps(told(json.loads(look(f"read {bundle}")))))


def loading_page(look, hands, name, folder, bundle, scheme, host, n):
    goal = address(n + "b", scheme, host, hold=HOLD)
    show(name, folder, address(n + "a", to=goal))
    came = bool(wait_for("loaded", n + "a", 15))
    time.sleep(0.7)
    place = json.loads(look(f"about {bundle}"))
    if "x" not in place:
        note("LOADING", name, scheme, host, "no window")
        return
    hands(f"click {place['x']} {place['y']}")
    began, last = time.time(), None
    while time.time() - began < HOLD + 2:
        row = told(json.loads(look(f"read {bundle}")))
        if row != last:
            note("LOADING", name, scheme, host, "first page", came, f"after {time.time() - began:.2f} s", json.dumps(row))
            last = row
        time.sleep(0.08)
    note("LOADING", name, scheme, host, "second page loaded", bool(wait_for("loaded", n + "b", 5)))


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
        for scheme in ("http", "https"):
            for at, host in enumerate(HOSTS):
                n = f"{bundle[-4:]}{scheme}{at}"
                try:
                    finished_page(look, name, folder, bundle, scheme, host, n + "f")
                    loading_page(look, hands, name, folder, bundle, scheme, host, n)
                    played += 1
                except (ValueError, KeyError) as problem:
                    note("BROKEN", name, scheme, host, repr(problem))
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
