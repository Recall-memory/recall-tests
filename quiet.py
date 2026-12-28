"""Does a steered Chrome with a resolver rule keep to this Mac, and is its own network log finished after it ends? Made-up pages only."""
import base64, http.server, json, os, pathlib, plistlib, random, re, shutil, signal, socket, struct, subprocess, sys, threading, time, traceback, urllib.parse, urllib.request

if os.environ.get("CLOUD_JOB") != "1" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for cloud Macs. Nothing was opened.")
here = pathlib.Path(__file__).resolve().parent
work, out = pathlib.Path(sys.argv[1]).resolve(), pathlib.Path(sys.argv[2])
BEGAN, SIZE, LIMIT = time.time(), 400_000, 420
CHROME = "/Applications/Google Chrome.app"
HOME = pathlib.Path.home()
WATCHED = (HOME / "Library/LaunchAgents", HOME / "Library/Google")
OWN = "nothing went out from the test's Chrome"
own_session, notes, to_end, asked = True, [], [], []


def note(*words):
    notes.append(f"{time.time() - BEGAN:6.1f} " + " ".join(str(word) for word in words))


def say(*words):
    note(*words)


def quiet_signals():
    pass


def stop(why):
    raise SystemExit("STOPPED: " + why)


def run(*command, limit=60, env=None):
    try:
        done = subprocess.run([str(word) for word in command], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit, env=env, start_new_session=own_session)
        return done.returncode, (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return None, f"no answer in {limit} s"


def programs(what="args="):
    """The running programs, or None if macOS doesn't give the list. Never an empty list."""
    for _ in range(3):
        code, said = run("/bin/ps", "-axww", "-o", "pid=," + what, limit=10)
        if code == 0 and said:
            return said.splitlines()
        time.sleep(0.3)
    return None


class Line:
    """The smallest websocket that Chrome's port needs."""

    def __init__(self, address):
        parts = urllib.parse.urlparse(address)
        if parts.hostname != "127.0.0.1":
            stop("Chrome's port isn't on this Mac")
        self.socket = socket.create_connection((parts.hostname, parts.port), timeout=20)
        key = base64.b64encode(os.urandom(16)).decode()
        self.socket.sendall(f"GET {parts.path} HTTP/1.1\r\nHost: {parts.hostname}:{parts.port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n".encode())
        self.rest = b""
        while b"\r\n\r\n" not in self.rest:
            more = self.socket.recv(4096)
            if not more:
                raise ConnectionError("Chrome closed the line")
            self.rest += more
        head, self.rest = self.rest.split(b"\r\n\r\n", 1)
        if b" 101 " not in head.split(b"\r\n")[0]:
            raise ConnectionError("Chrome refused the line")
        self.number = 0

    def exactly(self, count):
        while len(self.rest) < count:
            more = self.socket.recv(65536)
            if not more:
                raise ConnectionError("Chrome closed the line")
            self.rest += more
        part, self.rest = self.rest[:count], self.rest[count:]
        return part

    def send(self, kind, data):
        mask = os.urandom(4)
        size = len(data)
        head = bytes([0x80 | kind]) + (bytes([0x80 | size]) if size < 126 else bytes([0x80 | 126]) + struct.pack(">H", size) if size < 65536 else bytes([0x80 | 127]) + struct.pack(">Q", size))
        self.socket.sendall(head + mask + bytes(byte ^ mask[at % 4] for at, byte in enumerate(data)))

    def receive(self):
        whole = b""
        while True:
            first, second = self.exactly(2)
            size = second & 127
            if size == 126:
                size = struct.unpack(">H", self.exactly(2))[0]
            elif size == 127:
                size = struct.unpack(">Q", self.exactly(8))[0]
            data, kind = self.exactly(size), first & 15
            if kind == 9:
                self.send(10, data)
            elif kind == 8:
                raise ConnectionError("Chrome closed the line")
            elif kind in (0, 1, 2):
                whole += data
                if first & 128:
                    return whole.decode()

    def __call__(self, method, **values):
        self.number += 1
        self.send(1, json.dumps({"id": self.number, "method": method, "params": values}).encode())
        while True:
            answer = json.loads(self.receive())
            if answer.get("id") == self.number:
                if "error" in answer:
                    raise RuntimeError(f"{method}: {answer['error'].get('message')}")
                return answer.get("result", {})


def is_here(address):
    return address.startswith(("127.", "[::1]", "::1", "localhost", "*"))


LOOKUPS = ("HOST_RESOLVER_SYSTEM_TASK", "HOST_RESOLVER_DNS_TASK", "HOST_RESOLVER_MANAGER_JOB")


SENT, TRIED = ("SOCKET_BYTES_SENT", "UDP_BYTES_SENT"), ("TCP_CONNECT_ATTEMPT", "UDP_CONNECT")


def from_log(text, port):
    """Real lookups by name, places outside that a connection was tried to, bytes sent outside, bytes sent to our own pages.
    Every sending counts with the place its connection had at that moment."""
    log = json.loads(text)
    kinds = {number: name for name, number in log["constants"]["logEventTypes"].items()}
    missing = {*LOOKUPS, *SENT, *TRIED} - set(kinds.values())
    if missing:
        raise ValueError(f"this Chrome doesn't know {sorted(missing)}")
    lookups, tried, sent, own, places = set(), set(), {}, 0, {}
    for event in log["events"]:
        kind, more, source = kinds.get(event["type"], ""), event.get("params") or {}, event.get("source", {}).get("id")
        if kind in LOOKUPS and (more.get("host") or more.get("hostname")):
            lookups.add(str(more.get("host") or more.get("hostname")))
        for key in ("address", "remote_address"):
            if isinstance(more.get(key), str) and "LOCAL" not in kind:
                places[source] = more[key]
                if kind in TRIED and not is_here(more[key]):
                    tried.add(f"{kind} {more[key]}")
        if kind in SENT:
            place, count = places.get(source, "unknown"), int(more.get("byte_count", 0))
            if not is_here(place):
                sent[place] = sent.get(place, 0) + count
            elif place.endswith(f":{port}"):
                own += count
    return sorted(lookups), sorted(tried), sent, own, len(log["events"])


def went_out(path, port):
    """What a finished network log shows of names looked up, connections tried and bytes sent outside this Mac. An empty text means nothing."""
    try:
        lookups, tried, sent, own, events = from_log(path.read_text(errors="replace"), port)
    except Exception as error:
        return f"the network log isn't finished or can't be read: {error!r}"[:300]
    if lookups or tried or sent:
        return f"names looked up: {lookups or 'none'}, connections tried to outside: {tried or 'none'}, bytes sent outside: {sent or 'none'}"
    if events < 100 or not own:
        return f"the network log proves nothing, {events} events, {own} bytes to our own pages"
    return ""


class NoChrome(SystemExit):
    """The test's Chrome didn't come up. Ends the script like stop(), unless somebody catches it for round 14."""


def connections(text):
    """What lsof says of other ends: here on this Mac, and outside."""
    ends = re.findall(r"(TCP|UDP) \S*->(\S+)", text)
    return [far for _, far in ends if is_here(far)], [f"{kind} {far}" for kind, far in ends if not is_here(far)]


class Watch(threading.Thread):
    """Asks lsof four times a second which connections this Chrome's own processes have, until end() stops it.
    One to outside this Mac: that Chrome is ended at once, by its process numbers."""
    def __init__(self, chrome):
        super().__init__(daemon=True)
        self.chrome, self.over, self.ending, self.finished = chrome, threading.Event(), None, False
        self.looks, self.pages, self.longest, self.missed, self.outside, self.numbers, self.errors = 0, 0, 0.0, 0, set(), set(), set()
        self.own_last, self.own_gap = None, 0.0

    def run(self):
        last = time.time()
        while not self.over.is_set():
            began = time.time()
            self.longest, last = max(self.longest, began - last), began
            try:
                self.look(began)
            except Exception as error:
                self.missed += 1
                self.errors.add(repr(error)[:80])
            self.over.wait(max(0.0, 0.25 - (time.time() - began)))
        self.longest = max(self.longest, time.time() - last)
        self.finished = True

    def look(self, began):
        numbers = self.chrome.processes(helpers=True)
        if numbers is None:
            raise OSError("no list of programs")
        if not numbers:
            return
        self.numbers |= set(numbers)
        code, said = run("/usr/sbin/lsof", "-nP", "-a", "-i", "-p", ",".join(map(str, numbers)), limit=5)
        if code is None:
            raise OSError("lsof didn't answer")
        here, outside = connections(said)
        if outside:
            self.outside |= set(outside)
            self.kill(numbers)
        self.looks += 1
        if any(far.endswith(f":{urllib.parse.urlparse(self.chrome.first).port}") for far in here):
            self.pages += 1
        if here and self.ending is None:
            self.own_gap = max(self.own_gap, began - (self.own_last or began))
            self.own_last = began

    def kill(self, numbers):
        now = self.chrome.processes(helpers=True)
        for number in numbers if now is None else now:
            try:
                os.kill(number, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def close(self):
        """Only when nothing of this Chrome runs any more."""
        self.over.set()
        self.join(20)

    def problem(self):
        """An empty text means: watched all the time, saw it at our own pages, and no connection to outside."""
        if self.outside:
            return f"lsof saw connections to outside, this Chrome was ended at once: {sorted(self.outside)}"
        if not self.finished:
            return "the watch over its connections broke off"
        if not self.pages or self.own_last is None:
            return f"lsof never saw this Chrome at our own pages, {self.looks} looks"
        gap = max(self.own_gap, (self.ending or time.time()) - self.own_last)
        if self.missed or self.longest > 3 or gap > 3:
            return f"not watched all the time: {self.missed} looks without an answer {sorted(self.errors) or ''}, longest gap {self.longest:.1f} s, longest time without a connection of its own {gap:.1f} s"
        return ""


def names():
    """Only the names of what Google's updater could add."""
    own = HOME / "Library/Application Support/Google"
    found = [path for folder in WATCHED if folder.is_dir() for path in [*folder.glob("*"), *folder.glob("*/*")]] + ([*own.glob("*")] if own.is_dir() else [])
    return {str(path.relative_to(HOME)) for path in found}


class Chrome:
    def __init__(self, folder, first, name="chrome-profile-1"):
        self.profile = folder / name
        self.profile.mkdir(mode=0o700)
        self.first, self.asked, self.ended, self.clean = first, False, False, False
        self.options = [f"--user-data-dir={self.profile}", "--remote-debugging-port=0", "--use-mock-keychain", "--no-first-run", "--no-default-browser-check", "--disable-sync", "--disable-background-networking", "--disable-component-update",
                        "--host-resolver-rules=MAP * 127.0.0.1", "--disable-features=MediaRouter,DialMediaRouteProvider", "--disable-default-apps", "--mute-audio", "--window-position=0,30", "--window-size=1020,700",
                        f"--log-net-log={self.profile}/network.json", "--net-log-capture-mode=IncludeSensitive"]
        self.outside, self.watch = "the network log wasn't read", None
        self.before = names()
        self.port = None
        to_end.append(self)

    def start(self):
        """Only called inside a try whose finally calls end()."""
        if self.processes() != []:
            raise NoChrome("STOPPED: a Chrome with this profile runs already, or macOS doesn't give the list of programs")
        self.asked, self.watch = True, Watch(self)
        self.watch.start()
        said = run("/usr/bin/open", "-na", "Google Chrome", "--args", *self.options, self.first)
        if said[0]:
            raise NoChrome("STOPPED: Chrome didn't open: " + said[1][:200])
        for _ in range(240):
            port = self.profile / "DevToolsActivePort"
            if port.exists() and port.read_text().split():
                self.port = int(port.read_text().split()[0])
                break
            time.sleep(0.25)
        else:
            raise NoChrome("STOPPED: Chrome's port didn't open in a minute")

    def processes(self, helpers=False):
        lines = programs()
        if lines is None:
            return None
        mine = [line for line in lines if str(self.profile) in line and "/Google Chrome.app/Contents/" in line]
        return [int(line.split()[0]) for line in mine if helpers or f"--user-data-dir={self.profile}" in line and "/Google Chrome.app/Contents/MacOS/Google Chrome " in line]

    def pages(self):
        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/json/list", timeout=10) as answer:
            return [one for one in json.loads(answer.read()) if one.get("type") == "page"]

    def line(self, mark):
        for _ in range(60):
            for one in self.pages():
                if f"n={mark}" in one["url"]:
                    return Line(one["webSocketDebuggerUrl"]), one["id"]
            time.sleep(0.25)
        raise RuntimeError(f"no page {mark}")

    def only(self, tab):
        """After a failed round: closes every other page and gives a new line to the first tab."""
        found = None
        for one in self.pages():
            if one["id"] == tab:
                found = one
            else:
                close_page(Line(one["webSocketDebuggerUrl"]))
        if not found:
            raise RuntimeError("the first tab is gone")
        return Line(found["webSocketDebuggerUrl"])

    def end(self):
        """Ends only processes that carry this run's own profile folder. Can be called again until it's through."""
        quiet_signals()
        if self.ended:
            return
        ended, quiet, hard = set(), 0, False
        began = time.time()
        if self.watch:
            self.watch.ending = self.watch.ending or began
        while self.asked and time.time() - began < 40 and quiet < (4 if ended else 40):
            running, late = self.processes(helpers=True), time.time() - began > 15
            quiet = quiet + 1 if running == [] else 0
            for number in (running if late else self.processes()) or []:
                try:
                    os.kill(number, signal.SIGKILL if late else signal.SIGTERM)
                    ended.add(number)
                    hard = hard or late
                except ProcessLookupError:
                    pass
            time.sleep(0.25)
        left = self.processes(helpers=True)
        if self.watch:
            self.watch.close()
        is_open = False
        if self.port:
            try:
                socket.create_connection(("127.0.0.1", self.port), timeout=2).close()
                is_open = True
            except OSError:
                pass
        if left == [] and self.asked:
            self.outside = " + ".join(part for part in (self.watch.problem(), "it had to be ended the hard way" if hard else "", went_out(self.profile / "network.json", urllib.parse.urlparse(self.first).port)) if part)
        for _ in range(5 if left == [] else 0):
            shutil.rmtree(self.profile, ignore_errors=True)
            if not self.profile.exists():
                break
            time.sleep(1)
        new = sorted(names() - self.before)
        said = [f"Chrome {sorted(ended)} ended", f"still running: {'unknown, no list of programs' if left is None else left or 'nothing'}", f"port {'STILL OPEN' if is_open else 'closed'}", f"profile {'STILL THERE: ' + str(self.profile) if self.profile.exists() else 'removed'}", f"new in Google's folders and Library/LaunchAgents: {new or 'nothing'}", f"network, by this Chrome's own log and {self.watch.looks if self.watch else 0} looks at its processes {sorted(self.watch.numbers) if self.watch else []}: {self.outside or OWN}"]
        note(*said)
        say("END: " + ", ".join(said))
        self.clean = left == [] and not is_open and not self.profile.exists() and not new and not self.outside
        self.ended = True


class Pages(http.server.BaseHTTPRequestHandler):
    """The first page has a link to another name. That one takes 6 seconds to load."""
    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        asked.append((path, self.headers.get("Host")))
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(f"<!doctype html><meta charset=utf-8><title>A made-up page</title><h1>A made-up page</h1><a href='http://two.example:{self.server.server_address[1]}/second'>next</a>".encode())
        self.wfile.flush()
        if path == "/second":
            time.sleep(6)
            self.wfile.write(b"<p>The end of it</p>")

    def log_message(self, *_):
        pass


def ended_softly(chrome):
    """Asks this Chrome through its port to close itself, and waits up to 10 seconds."""
    with urllib.request.urlopen(f"http://127.0.0.1:{chrome.port}/json/version", timeout=10) as answer:
        line = Line(json.loads(answer.read())["webSocketDebuggerUrl"])
    try:
        line("Browser.close")
    except (ConnectionError, OSError):
        pass
    began = time.time()
    while chrome.processes(helpers=True) and time.time() - began < 10:
        time.sleep(0.25)
    return time.time() - began


def one_start(name, port, softly):
    chrome = Chrome(work, f"http://one.example:{port}/first?n=1", name)
    text, real = {}, went_out

    def look(path, port):
        text["log"] = path.read_text(errors="replace")
        return real(path, port)
    globals()["went_out"] = look
    try:
        chrome.start()
        time.sleep(4)
        line, _ = chrome.line("1")
        line("Runtime.evaluate", expression="document.querySelector('a').click()", userGesture=True)
        time.sleep(12)
        if softly:
            chrome.watch.ending = time.time()
            note(name, "closed itself after", f"{ended_softly(chrome):.1f} s")
    finally:
        began = time.time()
        chrome.end()
        globals()["went_out"] = real
    log = text.get("log", "")
    note(name, "gone after", f"{time.time() - began:.1f} s", "| looks", chrome.watch.looks, "at our pages", chrome.watch.pages, "longest gap", round(chrome.watch.longest, 2), "longest without own", round(chrome.watch.own_gap, 2), "| watch says:", chrome.watch.problem() or "all right")
    try:
        whole = json.loads(log)
        note(name, "THE LOG IS FINISHED, its last keys:", sorted(whole))
    except ValueError as error:
        note(name, "THE LOG ISN'T FINISHED:", error, "| its end:", repr(log[-120:]))
        whole = json.loads(log.rstrip().rstrip(",") + "]}")
    kinds = {number: kind for kind, number in whole["constants"]["logEventTypes"].items()}
    note(name, "kinds with LOOKUP-like names:", sorted(kind for kind in kinds.values() if kind.startswith("HOST_RESOLVER")))
    found = {}
    for event in whole["events"]:
        kind, more = kinds.get(event["type"], ""), event.get("params") or {}
        if any(word in kind for word in ("CONNECT", "BYTES_SENT")) and ("UDP" in kind or "TCP" in kind or "SOCKET" in kind):
            key = f"{kind} {more.get('address') or more.get('remote_address') or ''}"
            found[key] = found.get(key, 0) + 1
    note(name, "connections and sendings, by kind and place:", json.dumps(found, sort_keys=True))
    return chrome


def main():
    note("MACOS", run("/usr/bin/sw_vers", "-productVersion")[1], "CHROME", run("/usr/bin/defaults", "read", CHROME + "/Contents/Info", "CFBundleShortVersionString")[1])
    run("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", CHROME, limit=120)
    work.mkdir(parents=True, exist_ok=True)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    for name, softly in (("by-signal", False), ("by-itself", True), ("by-signal-2", False)):
        try:
            chrome = one_start(name, server.server_address[1], softly)
            note("RESULT", name, "CLEAN" if chrome.clean else "NOT CLEAN: " + (chrome.outside or "see END"))
        except (Exception, SystemExit):
            note(name, "BROKE OFF", traceback.format_exc()[-1500:])
    note("PAGES ASKED FOR", asked)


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
