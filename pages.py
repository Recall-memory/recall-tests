import collections, http.server, json, os, pathlib, subprocess, sys, threading, time

if os.environ.get("CLOUD_JOB") != "1" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for cloud Macs. Nothing was opened.")
work = pathlib.Path(sys.argv[1])
go, loaded = threading.Event(), {}
ROUNDS = 12
BROWSERS = {
    "Safari": ("com.apple.Safari", []),
    "Google Chrome": ("com.google.Chrome", ["--no-first-run", "--no-default-browser-check", f"--user-data-dir={work}/chrome"]),
    "Microsoft Edge": ("com.microsoft.edgemac", ["--no-first-run", "--no-default-browser-check", f"--user-data-dir={work}/edge"]),
    "Brave Browser": ("com.brave.Browser", ["--no-first-run", "--no-default-browser-check", f"--user-data-dir={work}/brave"]),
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
        else:
            script = f"fetch('/wait{name}').then(()=>location.href='/two{name[3:]}')" if name.startswith("one") else ""
            body = f"<!doctype html><meta charset=utf-8><title>Same page</title><h1>{name[:3]}</h1><script>addEventListener('load',()=>{{fetch('/loaded{name}');{script}}})</script>".encode()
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
helper = subprocess.Popen([str(work / "reader")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)


def ask(line):
    helper.stdin.write(line + "\n")
    helper.stdin.flush()
    return helper.stdout.readline().strip()


def until(test, seconds):
    end = time.time() + seconds
    while time.time() < end:
        if test():
            return True
        time.sleep(0.05)
    return False


def one(name, bundle, cover, number):
    key = f"{bundle.rsplit('.', 1)[-1]}{cover}{number}"
    go.clear()
    ask("hide")
    subprocess.run(["/usr/bin/open", "-a", name, f"{base}/one{key}"])
    if not until(lambda: "one" + key in loaded, 15) or not until(lambda: f"/one{key}" in ask("read " + bundle), 5):
        return None
    go.set()
    started = time.time()
    time.sleep(0.1)
    if cover != "none":
        ask(f"cover {cover} {bundle}")
    reads = []
    while time.time() - started < 5:
        at = time.time()
        took, found, _ = ask("read " + bundle).split(" ", 2)
        reads.append((at, int(took), "new" if f"/two{key}" in found else "old" if f"/one{key}" in found else "none"))
        time.sleep(0.05)
    ready = loaded.get("two" + key)
    if ready is None:
        return {"ready": False, "last": reads[-1][2]}
    late = [at - ready for at, _, what in reads if what == "old" and at > ready]
    return {"ready": True, "old_ms": round(max(late, default=0) * 1000), "old": len(late), "none": sum(w == "none" for _, _, w in reads), "read_ms": sorted(t for _, t, _ in reads)[len(reads) // 2], "last": reads[-1][2], "load_ms": round((ready - started) * 1000)}


print(ask("access"), flush=True)
for name, (bundle, options) in BROWSERS.items():
    if not pathlib.Path(f"/Applications/{name}.app").exists():
        print("MISSING", name, flush=True)
        continue
    subprocess.run(["/usr/bin/open", "-na", name, "--args", *options, base + "/start"] if options else ["/usr/bin/open", "-a", name, base + "/start"])
    time.sleep(8)
    for cover in ("none", "part", "full"):
        rows = [one(name, bundle, cover, number) for number in range(ROUNDS)]
        good = [row for row in rows if row and row["ready"]]
        print("RESULT", json.dumps({
            "browser": name, "cover": cover, "rounds": len(good), "not_started": sum(row is None for row in rows), "not_loaded": sum(bool(row) and not row["ready"] for row in rows),
            "old_after_load_ms": sorted(row["old_ms"] for row in good), "rounds_with_old": sum(row["old"] > 0 for row in good), "last": dict(collections.Counter(row["last"] for row in rows if row)),
            "reads_without_answer": sum(row["none"] for row in good), "read_ms": max((row["read_ms"] for row in good), default=-1),
        }), flush=True)
    ask("hide")
    subprocess.run(["/usr/bin/killall", "-KILL", name])
    time.sleep(2)
helper.terminate()
print("PAGES DONE", flush=True)
