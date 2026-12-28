import collections, http.server, json, os, pathlib, queue, subprocess, sys, threading, time

if os.environ.get("CLOUD_JOB") != "1" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for cloud Macs. Nothing was opened.")
work = pathlib.Path(sys.argv[1])
go, loaded, drawn = threading.Event(), {}, {}
ROUNDS = 12
BEGAN = time.time()
DELAYS = (0, 0.03, 0.1, 0.3)
BROWSERS = {
    "Google Chrome": ("com.google.Chrome", ["--no-first-run", "--no-default-browser-check", f"--user-data-dir={work}/chrome"]),
    "Microsoft Edge": ("com.microsoft.edgemac", ["--no-first-run", "--no-default-browser-check", f"--user-data-dir={work}/edge"]),
    "Brave Browser": ("com.brave.Browser", ["--no-first-run", "--no-default-browser-check", f"--user-data-dir={work}/brave"]),
    "Safari": ("com.apple.Safari", []),
}


class Pages(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = self.path.strip("/")
        if name.startswith("wait"):
            go.wait(60)
            body, kind = b"go", "text/plain"
        elif name.startswith("loaded"):
            loaded[name[6:]] = time.time()
            body, kind = b"", "text/plain"
        elif name.startswith("drawn"):
            drawn[name[5:]] = time.time()
            body, kind = b"", "text/plain"
        elif name.startswith("late"):
            time.sleep(1)
            body, kind = b"<svg xmlns='http://www.w3.org/2000/svg' width='90' height='90'><rect width='90' height='90'/></svg>", "image/svg+xml"
        else:
            script = f"fetch('/wait{name}').then(()=>location.href='/two{name[3:]}')" if name.startswith("one") else ""
            picture = f"<img src='/late{name}'>" if name.startswith("two") and "slow" in name else ""
            draw = f"requestAnimationFrame(()=>requestAnimationFrame(()=>fetch('/drawn{name}')));"
            body = f"<!doctype html><meta charset=utf-8><title>Same page</title><h1>{name[:3]}</h1>{picture}<script>{draw}addEventListener('load',()=>{{fetch('/loaded{name}');{script}}})</script>".encode()
            kind = "text/html"
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{server.server_address[1]}"


class Helper:
    def __init__(self):
        self.start()

    def start(self):
        self.process = subprocess.Popen([str(work / "reader")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        self.answers = queue.Queue()
        threading.Thread(target=self.listen, args=(self.process, self.answers), daemon=True).start()

    def listen(self, process, answers):
        for line in process.stdout:
            answers.put(line.strip())

    def ask(self, line):
        self.process.stdin.write(line + "\n")
        self.process.stdin.flush()
        try:
            return self.answers.get(timeout=8)
        except queue.Empty:
            print("  NO ANSWER in 8 s to:", line.split(" ")[0], flush=True)
            self.process.kill()
            self.process.wait()
            self.start()
            return "8000 none stuck"


helper = Helper()
ask = helper.ask


def until(test, seconds):
    end = time.time() + seconds
    while time.time() < end:
        if test():
            return True
        time.sleep(0.05)
    return False


def trusted(name):
    app = f"/Applications/{name}.app"
    mark = subprocess.run(["/usr/bin/xattr", "-p", "com.apple.quarantine", app], capture_output=True).returncode == 0
    gone = subprocess.run(["/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", app], capture_output=True).returncode
    whole = subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], capture_output=True).returncode
    print("BROWSER", name, "download mark", mark, "removed", gone, "signature", whole, flush=True)


def opened(*parts):
    try:
        done = subprocess.run(["/usr/bin/open", *parts], timeout=30, capture_output=True, text=True)
        if done.returncode:
            print("  OPEN FAILED", done.returncode, done.stderr.strip().replace("\n", " ")[:200], flush=True)
        return done.returncode == 0
    except subprocess.TimeoutExpired:
        return False


def show(name, address):
    options = BROWSERS[name][1]
    return opened("-na", name, "--args", *options, address) if options else opened("-a", name, address)


def said(answer, key):
    return "new" if f"/two{key}" in answer else "old" if f"/one{key}" in answer else "none"


def one(name, bundle, cover, page, delay, number):
    key = f"{bundle.rsplit('.', 1)[-1]}{cover}{page}{number}"
    go.clear()
    ask("hide")
    if not show(name, f"{base}/one{key}"):
        return {"state": "open stuck"}
    if not until(lambda: "one" + key in loaded, 15) or not until(lambda: said(ask("read " + bundle), key) == "old", 5):
        return {"state": "not started"}
    go.set()
    end = time.time() + 5
    while "two" + key not in drawn and time.time() < end:
        time.sleep(0.001)
    seen = drawn.get("two" + key)
    if seen is None:
        return {"state": "never drawn"}
    time.sleep(max(0, seen + delay - time.time()))
    before = said(ask("read " + bundle), key)
    covered = time.time()
    if cover != "none":
        ask(f"cover {cover} {bundle}")
        covered = time.time()
    reads = []
    while time.time() - covered < 5:
        answer = ask("read " + bundle)
        reads.append((time.time(), int(answer.split(" ", 1)[0]), said(answer, key)))
        time.sleep(0.03)
    old = [at - seen for at, _, what in reads if what == "old"]
    return {
        "state": "ok", "before": before, "covered_ms": round((covered - seen) * 1000), "old_ms": round(max(old, default=0) * 1000),
        "end": reads[-1][2], "none": sum(what == "none" for _, _, what in reads), "read_ms": max(took for _, took, _ in reads),
        "loaded_ms": round((loaded.get("two" + key, seen) - seen) * 1000),
    }


access = ask("access")
print(access, flush=True)
if access != "accessibility true":
    sys.exit("STOPPED: no access, so nothing can be read")
for name, (bundle, options) in BROWSERS.items():
    if not pathlib.Path(f"/Applications/{name}.app").exists():
        print("MISSING", name, flush=True)
        continue
    if options:
        trusted(name)
    began = time.time()
    loaded.pop("start", None)
    show(name, base + "/start")
    came = until(lambda: "start" in loaded, 90)
    print("START", name, came, "after", round(time.time() - began, 1), "s", flush=True)
    if not came:
        stuck = subprocess.run(["/usr/bin/sample", name, "2", "-mayDie"], capture_output=True, text=True).stdout
        print("  WHERE IT STANDS", "\n".join(stuck[stuck.find("Call graph"):].splitlines()[:40]) or "not running", flush=True)
        subprocess.run(["/usr/bin/killall", "-KILL", name])
        continue
    time.sleep(3)
    slowest = None
    misses = 0
    for cover in ("full", "part", "none") if name == "Safari" else ("none", "part", "full"):
        rows = []
        for number in range(ROUNDS):
            began = time.time()
            if began - BEGAN > 1260:
                print("NO TIME LEFT", name, cover, number, flush=True)
                break
            if misses == 2:
                print("GIVEN UP", name, "after two failed starts in a row", flush=True)
                break
            rows.append(one(name, bundle, cover, ("quick", "slow")[number // 4 % 2], DELAYS[number % 4], number))
            misses = 0 if rows[-1]["state"] == "ok" else misses + 1
            print("  DID", name, cover, number, rows[-1]["state"], "in", round(time.time() - began, 1), "s, read", rows[-1].get("read_ms"), "ms", flush=True)
        good = [row for row in rows if row["state"] == "ok"]
        test = [row for row in good if row["before"] == "old"]
        longest = max((row["old_ms"] for row in good), default=-1)
        if cover == "none":
            slowest = longest
        print("RESULT", json.dumps({
            "browser": name, "cover": cover, "rounds": len(good), "others": dict(collections.Counter(row["state"] for row in rows if row["state"] != "ok")),
            "address_old_when_covered": len(test), "longest_old_after_drawn_ms": longest, "slowest_without_cover_ms": slowest,
            "later_than_without_cover": None if slowest is None else sum(row["old_ms"] > slowest for row in good), "over_500_ms": sum(row["old_ms"] > 500 for row in good),
            "old_at_the_end": sum(row["end"] == "old" for row in good), "reads_without_answer": sum(row["none"] for row in good),
            "longest_read_ms": max((row["read_ms"] for row in good), default=-1),
        }), flush=True)
        for row in good:
            print("  ROUND", row["before"], "covered", row["covered_ms"], "old until", row["old_ms"], "loaded", row["loaded_ms"], "end", row["end"], "no answer", row["none"], flush=True)
    ask("hide")
    subprocess.run(["/usr/bin/killall", "-KILL", name])
    time.sleep(2)
helper.process.terminate()
print("PAGES DONE", flush=True)
