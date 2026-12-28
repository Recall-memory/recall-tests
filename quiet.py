"""Does a Chrome with a resolver rule keep to this Mac? One made-up name, one page, once with the rule and once without it."""
import http.server, json, os, pathlib, re, shutil, signal, subprocess, sys, threading, time, traceback, urllib.parse

if os.environ.get("CLOUD_JOB") != "1" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for cloud Macs. Nothing was opened.")
here = pathlib.Path(__file__).resolve().parent
work, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
BEGAN, SIZE, LIMIT = time.time(), 400_000, 420
CHROME = "/Applications/Google Chrome.app"
NAME = "pages.example"
OPTIONS = ["--remote-debugging-port=0", "--use-mock-keychain", "--no-first-run", "--no-default-browser-check", "--disable-sync", "--disable-background-networking", "--disable-component-update", "--disable-default-apps", "--disable-features=MediaRouter,DialMediaRouteProvider", "--mute-audio", "--window-position=0,30", "--window-size=1020,700"]
RULE = "--host-resolver-rules=MAP * 127.0.0.1"
notes, asked = [], []


def note(*words):
    notes.append(f"{time.time() - BEGAN:6.1f} " + " ".join(str(word) for word in words))


def run(*command, limit=60):
    try:
        done = subprocess.run([str(word) for word in command], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit)
        return done.returncode, (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return None, f"no answer in {limit} s"


class Pages(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        asked.append((time.time(), self.headers.get("Host"), urllib.parse.urlparse(self.path).path))
        body = b"<!doctype html><meta charset=utf-8><title>A made-up page</title><h1>A made-up page</h1>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def processes(profile):
    lines = run("/bin/ps", "-axo", "pid=,args=")[1].splitlines()
    return [int(line.split()[0]) for line in lines if str(profile) in line and "/Google Chrome.app/Contents/" in line]


def is_here(address):
    return address.startswith(("127.", "[::1]", "::1", "localhost", "*"))


def from_log(path):
    """Real lookups by name, and every address outside this Mac that bytes were sent to."""
    text = path.read_text(errors="replace")
    try:
        log = json.loads(text)
    except ValueError:
        log = json.loads(text.rstrip().rstrip(",") + "]}")
    kinds = {number: name for name, number in log["constants"]["logEventTypes"].items()}
    lookups, places, sent = set(), {}, {}
    for event in log["events"]:
        kind, more, source = kinds.get(event["type"], ""), event.get("params") or {}, event.get("source", {}).get("id")
        if kind in ("HOST_RESOLVER_SYSTEM_TASK", "HOST_RESOLVER_DNS_TASK", "HOST_RESOLVER_MANAGER_JOB") and (more.get("host") or more.get("hostname")):
            lookups.add(str(more.get("host") or more.get("hostname")))
        for key in ("address", "remote_address"):
            if isinstance(more.get(key), str) and "LOCAL" not in kind:
                places[source] = more[key]
        if kind in ("SOCKET_BYTES_SENT", "UDP_BYTES_SENT"):
            sent[source] = sent.get(source, 0) + int(more.get("byte_count", 0))
            if isinstance(more.get("address"), str):
                places[source] = more["address"]
    return sorted(lookups), {places.get(source, "unknown"): count for source, count in sent.items() if not is_here(places.get(source, "unknown"))}, len(log["events"])


def by_program(lines):
    """Packets that left or reached this Mac, by the program macOS names for them, itself or on its behalf."""
    ours, others, groups = [], {}, {}
    for line in lines:
        names = re.findall(r"\be?proc (.+?):(\d+)", line)
        if any(name.startswith("Google Chrome") for name, _ in names):
            ours.append(line[:260])
            own = names[0][0].startswith("Google Chrome")
            far = re.search(r" (\S+) > (\S+?):", line)
            ends = [one for one in far.groups() if not one.startswith(("192.168.", "10.", "172.16."))] if far else []
            key = f"{'by Chrome itself' if own else 'by ' + names[0][0] + ' on its behalf'} with {ends[0] if ends else 'the local network'}"
            groups[key] = groups.get(key, 0) + 1
        for name in {name for name, _ in names}:
            others[name] = others.get(name, 0) + 1
    return ours, others, groups


def look(profile, outside):
    numbers = processes(profile)
    if numbers:
        for line in run("/usr/sbin/lsof", "-nP", "-a", "-i", "-p", ",".join(map(str, numbers)))[1].splitlines():
            far = re.search(r"(TCP|UDP) \S*->(\S+)", line)
            if far and not is_here(far[2]):
                outside.add(f"{far[1]} {far[2]} by {line.split()[1]}")
    return numbers


def one_start(name, port, rule, empty=False):
    profile = work / name
    log, wire = work / f"{name}.json", work / f"{name}.txt"
    watch = subprocess.Popen(["/usr/bin/sudo", "-n", "/usr/sbin/tcpdump", "-l", "-n", "-i", "pktap,all", "-k", "INPD", "not host 127.0.0.1 and not host ::1"], stdin=subprocess.DEVNULL, stdout=open(wire, "w"), stderr=subprocess.STDOUT)
    time.sleep(2)
    began = time.time()
    run("/usr/bin/open", "-na", "Google Chrome", "--args", f"--user-data-dir={profile}", *OPTIONS, *([RULE] if rule else []), f"--log-net-log={log}", "--net-log-capture-mode=IncludeSensitive", "about:blank" if empty else f"http://{NAME}:{port}/first")
    outside, seen, used = set(), 0, set()
    while time.time() - began < 45:
        numbers = look(profile, outside)
        used.update(numbers)
        seen += bool(numbers)
        time.sleep(0.25)
    for number in processes(profile):
        try:
            os.kill(number, signal.SIGTERM)
        except OSError:
            pass
    for _ in range(40):
        if not look(profile, outside):
            break
        time.sleep(0.25)
    still = processes(profile)
    time.sleep(2)
    run("/usr/bin/sudo", "-n", "/bin/kill", "-INT", str(watch.pid))
    run("/usr/bin/sudo", "-n", "/usr/bin/killall", "-INT", "tcpdump")
    watch.wait(20)
    lookups, sent, events = from_log(log)
    lines = wire.read_text(errors="replace").splitlines()
    named = [line[:260] for line in lines if NAME in line]
    packets, programs, groups = by_program(lines)
    page = [one for one in asked if one[0] >= began and one[1] == f"{NAME}:{port}"]
    note("START", name, "rule", rule, "| page reached this Mac's server:", len(page), "times | looks at its connections:", seen, "| log events:", events, "| lines on the wire:", len(lines))
    note("   names it really looked up:", lookups or "none")
    note("   sent bytes outside this Mac, by its own log:", sent or "none")
    note("   connections outside this Mac, by lsof:", sorted(outside) or "none")
    note("   process numbers of this Chrome:", sorted(used), "| still running at the end:", still or "none")
    note("   packets to or from outside, by Chrome or on its behalf:", len(packets), json.dumps(groups) if len(groups) < 60 else f"{len(groups)} places")
    for line in packets[:200] if rule else packets[:20]:
        note("      ", line)
    note("   packets of every program:", json.dumps(programs))
    note("   first lines on the wire:", lines[:6])
    note("   questions for the made-up name on the wire:", len(named), named[:3])
    others = sorted({one for line in lines for one in re.findall(r" (?:A|AAAA|HTTPS|Type65)\? (\S+)", line)})
    note("   every name asked for on the wire, by any program:", others[:40] or "none")
    return {"page": len(page), "lookups": lookups, "sent": sent, "outside": sorted(outside), "named": len(named), "seen": seen, "events": events, "packets": len(packets), "still": still}


def main():
    note("MACOS", run("/usr/bin/sw_vers", "-productVersion")[1], "CHROME", run("/usr/bin/defaults", "read", CHROME + "/Contents/Info", "CFBundleShortVersionString")[1])
    run("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", CHROME, limit=120)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    empty, ruled, free = one_start("empty", port, True, True), one_start("ruled", port, True), one_start("free", port, False)
    note("PACKETS WITH THE RULE, empty page:", empty["packets"], "| made-up page:", ruled["packets"])
    works = NAME in " ".join(free["lookups"]) and free["named"] > 0 and not free["page"] and free["packets"] > 0 and bool(free["outside"])
    measured = ruled["page"] > 0 and ruled["seen"] > 30 and ruled["events"] > 100 and not ruled["still"]
    quiet = not any(ruled[one] for one in ("lookups", "sent", "outside", "named", "packets"))
    note("COUNTER-CHECK, without the rule the question, the packets and the connections are all seen:", "yes" if works else "NO, so this shows nothing")
    note("RESULT:", "SOMETHING WENT OUT" if not quiet else "NOTHING WENT OUT" if works and measured else "NO RESULT")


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
print("DONE" if sealed else "NOT SEALED", flush=True)
sys.exit(0 if sealed else 1)
