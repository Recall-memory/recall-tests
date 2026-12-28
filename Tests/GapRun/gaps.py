import collections, datetime, http.server, json, os, pathlib, plistlib, re, signal, subprocess, sys, threading, time, urllib.parse, urllib.request

if os.environ.get("RECALL_CLOUD_JOB") != "1" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for cloud Macs. Nothing was opened.")
work, app, plan = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
HANDS = str(work / "hands")
PORT = 48213
LONGEST = 3.0
BEGAN = time.time()
EDITOR, WEB, SHELL = "com.apple.TextEdit", "com.apple.Safari", "com.apple.Terminal"
WARM = 6


def say(*parts):
    print(*parts, flush=True)


class Hands:
    def __init__(self):
        self.process = subprocess.Popen([HANDS, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        self.answers = collections.Counter()

    def __call__(self, line):
        self.process.stdin.write(line + "\n")
        self.process.stdin.flush()
        answer = self.process.stdout.readline().strip()
        if line.startswith("focus"):
            self.answers[answer] += 1
        return answer


class Pages(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = urllib.parse.urlparse(self.path).path.strip("/") or "start"
        lines = "".join(f"<p>Paragraph {i} of {name} about gardens, budgets and travel plans.</p>" for i in range(60))
        spin = "<script>let n=0;setInterval(()=>{document.title='(' + (++n) + ') messages'},500)</script>" if name.startswith("count") else ""
        every = re.match(r"every(\d+)", name)
        if every:
            spin = f"<script>let n=0;setInterval(()=>{{document.title='(' + (++n) + ') messages'}},{int(every[1]) * 1000})</script>"
        words = "<script>let n=0;setInterval(()=>{document.title=['Inbox','New message from Ana','Inbox, one unread'][++n%3]},1500)</script>" if name.startswith("blink") else ""
        tips = "".join(f"<button title='Tip {i} for {name}' style='margin:12px;padding:14px'>Button {i}</button>" for i in range(12))
        body = f"<!doctype html><meta charset=utf-8><title>Page {name}</title><style>body{{font:16px system-ui;margin:2em}}</style><h1>{name}</h1>{tips}{lines}{spin}{words}".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


class Recall:
    def __init__(self, pace):
        self.data = work / "data"
        self.data.mkdir(mode=0o700)
        config = {"server": {"enabled": True, "port": PORT}}
        if pace:
            config["visualRecord"] = {"maxFramesPerSecond": pace}
        file = self.data / "config.json"
        file.write_text(json.dumps(config))
        file.chmod(0o600)
        self.env = dict(os.environ, RECALL_DATA_DIR=str(self.data), RECALL_MODELS_DIR=str(work / "models"), RECALL_KEYCHAIN_SERVICE=f"gaptest.{os.getpid()}", RECALL_VIDEO_SEGMENT_SECONDS="60")
        self.process = subprocess.Popen([str(app / "Contents/MacOS/RecallApp")], env=self.env, stdin=subprocess.DEVNULL, stdout=open(work / "app.log", "w"), stderr=subprocess.STDOUT)
        time.sleep(8)
        for title in ("Start recording", "Done"):
            for attempt in range(20):
                answer = subprocess.run([HANDS, "press", str(self.process.pid), title], capture_output=True, text=True).stdout.strip()
                if "not there" not in answer or self.state().get("state") == "recording" and title == "Done":
                    break
                time.sleep(2)
            say(" ", attempt, answer)
            time.sleep(3)

    def state(self):
        try:
            return json.loads((self.data / "app-status.json").read_text())
        except (OSError, ValueError):
            return {}

    def kept(self):
        found = re.search(r"(\d+) frames kept", " ".join(self.state().get("sources") or []))
        return int(found[1]) if found else -1

    def command(self, *parts):
        try:
            done = subprocess.run([str(app / "Contents/MacOS/recall"), *parts], env=self.env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=40)
            return (done.stdout + done.stderr).strip()[:300]
        except subprocess.TimeoutExpired:
            return "TIMED OUT"

    def get(self, path, **query):
        token = (self.data / "server-token").read_text().strip()
        request = urllib.request.Request(f"http://127.0.0.1:{PORT}{path}?{urllib.parse.urlencode(query)}", headers={"Authorization": "Bearer " + token})
        try:
            with urllib.request.urlopen(request, timeout=30) as reply:
                return json.loads(reply.read())
        except Exception as error:
            return {"error": f"{type(error).__name__} {error} {getattr(error, 'read', lambda: b'')()[:200]}"}


def monitor():
    size = subprocess.run([HANDS, "access"], capture_output=True, text=True).stdout.split("screens ")[-1].split()[0]
    width, height = size.split("x")
    started = subprocess.Popen([str(work / "display"), width, height, width, "0", "1"], stdin=subprocess.DEVNULL, stdout=open(work / "display.log", "a"), stderr=subprocess.STDOUT)
    time.sleep(4)
    return started


def quietly(*command, **options):
    return subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, **options)


def spawn(*command):
    return subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def close(name):
    quietly("/usr/bin/killall", "-KILL", name)


def browse(path=None):
    where = [BASE + path] if path else []
    if WEB != "com.google.Chrome":
        quietly("/usr/bin/open", "-a", "Safari", *where)
    elif subprocess.run(["/usr/bin/pgrep", "-x", "Google Chrome"], capture_output=True).returncode:
        try:
            quietly("/usr/bin/open", "-na", "Google Chrome", "--args", "--no-first-run", "--no-default-browser-check", f"--user-data-dir={work}/chrome", *where, timeout=60)
        except subprocess.TimeoutExpired:
            say("STOPPED: Chrome didn't open in 60 s")
            sys.exit(6)
        time.sleep(4)
    else:
        quietly("/usr/bin/open", "-a", "Google Chrome", *where)


AGENT = """import itertools, subprocess, time
began = time.time()
for step, sign in enumerate(itertools.cycle("\u280b\u2819\u2839\u2838\u283c\u2834")):
    print(f"\x1b]0;{sign} Fix the tests\x07", end="")
    if step % 10 == 0:
        subprocess.run(["/usr/bin/git", "--version"], stdout=subprocess.DEVNULL)
    if step % 20 == 0:
        print(f"step {step // 20} agentmark{step // 20} compiled another file")
    if step % 50 == 0:
        subprocess.run(["/bin/sleep", "1.5"])
    time.sleep(0.1)
"""


CODING = """import subprocess, sys, time
kind = sys.argv[1]
began = time.time()
shown, line, tool = "", -1, -1
while True:
    now = time.time() - began
    if kind.startswith("claude"):
        title = "\u25d0\u25d1"[int(now / 0.96) % 2] + " Fix login bug"
    elif kind.startswith("codexwait"):
        title = "[ " + "!."[int(now) % 2] + " ] Action Required | Fix login bug | myproject"
    elif kind.startswith("codex"):
        title = "\u280b\u2819\u2839\u2838\u283c\u2834\u2826\u2827\u2807\u280f"[int(now / 0.1) % 10] + " Fix login bug | myproject"
    else:
        title = "Chat - \u23f3 Working " + ["\u00b7\u00b7\u00b7", ".\u00b7\u00b7", "..\u00b7", "..."][int(now / 0.2) % 4]
    if title != shown:
        print(f"\x1b]0;{title}\x07", end="", flush=True)
        shown = title
    if int(now / 2) != line:
        line = int(now / 2)
        print(f"step {line} {kind}mark{line} edited another file", flush=True)
    if kind.endswith("tools") and int(now / 8) != tool:
        tool = int(now / 8)
        subprocess.Popen(["/bin/bash", "-c", "/usr/bin/git --version; /bin/sleep 1; /usr/bin/true"], stdout=subprocess.DEVNULL)
    time.sleep(0.05)
"""


def terminal(kind, copies=1):
    (work / "agent.py").write_text(AGENT)
    (work / "coding.py").write_text(CODING)
    close("Terminal")
    time.sleep(1)
    for copy in range(copies):
        script = work / f"{kind}{copy}.command"
        title = lambda text: f"printf '\\033]0;%s\\007' \"{text}\""
        spin = {
            "spin": "S=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏); " + title("${S[$((i % 10))]} Fix the tests"),
            "star": "S=(· ✢ ✳ ✶ ✻ ✽); " + title("${S[$((i % 6))]} Fix the tests"),
            "slash": "S=('|' '/' '-' '+'); " + title("${S[$((i % 4))]} Fix the tests"),
            "dots": "S=('' . .. ...); " + title("Thinking${S[$((i % 4))]}"),
            "words": "S=('Reading files' 'Running tests' 'Editing search' 'Thinking hard'); " + title("${S[$((i / 20 % 4))]}"),
            "fixed": "[ $i -gt 0 ] || " + title("Fix the tests"),
            "third": "S=('Reading files' 'Running tests' 'Editing search' 'Thinking hard'); [ $((i % 10)) != 0 ] || " + title("${S[$((i / 30 % 4))]}"),
            "sixth": "S=('Reading files' 'Running tests' 'Editing search' 'Thinking hard'); [ $((i % 10)) != 0 ] || " + title("${S[$((i / 60 % 4))]}"),
            "fifteenth": "S=('Reading files' 'Running tests' 'Editing search' 'Thinking hard'); [ $((i % 10)) != 0 ] || " + title("${S[$((i / 150 % 4))]}"),
            "shell": "[ $((i % 20)) != 0 ] || /usr/bin/git --version >/dev/null; [ $((i % 40)) != 20 ] || /usr/bin/python3 -c 'import time; time.sleep(0.8)'",
            "agent": f"exec /usr/bin/python3 -u {work}/agent.py",
            **{one: f"exec /usr/bin/python3 -u {work}/coding.py {one}" for one in ("claude", "claudetools", "codex", "codextools", "codexwait", "cursor")},
            "programs": "[ $((i % 2)) = 1 ] || /usr/bin/git --version >/dev/null; [ $((i % 3)) = 1 ] || /usr/bin/python3 -c 'import time; time.sleep(0.15)'",
        }[kind]
        script.write_text(f"#!/bin/bash\ni=0\nwhile true; do\n  {spin}\n  [ $((i % 20)) != 0 ] || echo \"step $((i / 20)) {kind}mark{copy}x$((i / 20)) compiled another file\"\n  i=$((i + 1))\n  sleep 0.1\ndone\n")
        script.chmod(0o755)
        quietly("/usr/bin/open", "-F" if copy == 0 else "-g", "-a", "Terminal", str(script))
        time.sleep(1.5)


def hide_program_name():
    close("Terminal")
    time.sleep(1)
    asked = subprocess.run(["/usr/bin/defaults", "export", SHELL, "-"], capture_output=True)
    settings = plistlib.loads(asked.stdout)
    profile = settings.get("Default Window Settings", "Basic")
    mine = settings.setdefault("Window Settings", {}).setdefault(profile, {"name": profile, "type": "Window Settings"})
    before = {k: v for k, v in mine.items() if k.endswith("Title")}
    mine.update({"ShowActiveProcessInTitle": False, "ShowActiveProcessArgumentsInTitle": False})
    done = subprocess.run(["/usr/bin/defaults", "import", SHELL, "-"], input=plistlib.dumps(settings), capture_output=True)
    say("PROFILE", profile, before, "changed", done.returncode)


class Block:
    def __init__(self, name, seconds):
        self.name, self.seconds, self.marks = name, seconds, []
        self.titles = collections.Counter()

    def left(self):
        return self.end - time.time()

    def rest(self, seconds):
        time.sleep(max(0, min(seconds, self.left())))

    def stay(self, hands, seconds):
        until = time.time() + max(0, min(seconds, self.left()))
        step = 0
        while time.time() < until - 1:
            time.sleep(max(0, min(4, until - time.time())))
            hands(f"move {700 + step % 2 * 6} {600 + step % 3 * 4}")
            step += 1
        time.sleep(max(0, until - time.time()))

    def run(self, hands, recall):
        getattr(self, "before_" + self.kind, lambda *_: None)(hands)
        time.sleep(WARM)
        self.start, self.before = time.time(), recall.kept()
        self.end = self.start + self.seconds
        getattr(self, "do_" + self.kind)(hands)
        time.sleep(max(0, self.left()))
        self.after = recall.kept()
        getattr(self, "after_" + self.kind, lambda *_: None)(hands)

    @property
    def kind(self):
        return self.name.split(".")[0]

    @property
    def way(self):
        return self.name.split(".")[1] if "." in self.name else ""

    def before_title(self, hands):
        terminal(self.way.rstrip("0123456789"), int(re.search(r"\d+$", self.way)[0]) if self.way[-1].isdigit() else 1)
        hands("focus " + SHELL)

    def before_plain(self, hands):
        hide_program_name()
        self.before_title(hands)

    def do_plain(self, hands):
        self.do_title(hands)

    def do_title(self, hands):
        step = 0
        while self.left() > 0:
            if step % 20 == 0:
                hands(f"move {400 + step // 20 % 2 * 10} 400")
            self.titles[hands("title Terminal")] += 1
            self.rest(0.25)
            step += 1

    def load(self, hands, on):
        if self.way == "busy" and on:
            self.hogs = [spawn("/usr/bin/yes") for _ in range((os.cpu_count() or 6) * 2)]
        if self.way == "crowd" and on:
            quietly("/usr/bin/open", "-g", str(work / "Filler.app"))
            time.sleep(4)
        if not on:
            for hog in getattr(self, "hogs", []):
                hog.kill()
            close("Filler")

    def before_switch(self, hands):
        terminal("fixed")
        quietly("/usr/bin/open", "-a", "TextEdit", str(work / "note.txt"))
        browse("/start")
        time.sleep(4)
        self.load(hands, True)

    def do_switch(self, hands):
        step = 0
        pause = float(self.way) if self.way.isdigit() else {"fast": 1.2, "slow": 12}.get(self.way, 4)
        self.visits = []
        while self.left() > pause + 1:
            turn, mark = step % 3, f"{self.kind}{self.way}m{step:03d}z"
            left = time.time()
            hands("focus " + [EDITOR, WEB, SHELL][turn])
            if turn == 0:
                hands("type " + mark + " ")
                self.marks.append(mark)
            elif turn == 1:
                hands("key 37 cmd")
                hands("type " + BASE.removeprefix("http://") + "/" + mark)
                hands("key 36")
                hands("move 640 420")
                self.marks.append(mark)
            self.visits.append((left, time.time() + (1 if turn == 1 else 0), "page" if turn == 1 else "app"))
            step += 1
            self.rest(pause)
        self.steps = step

    def after_switch(self, hands):
        self.load(hands, False)

    def before_tabs(self, hands):
        browse("/start")
        time.sleep(4)
        hands("focus " + WEB)

    def do_tabs(self, hands):
        step = 0
        while self.left() > 6:
            mark = f"tabsm{step:03d}z"
            hands("key 17 cmd")
            self.rest(1)
            hands("type " + BASE.removeprefix("http://") + "/" + mark)
            hands("key 36")
            self.marks.append(mark)
            self.rest(4)
            if step % 3 == 2:
                hands("key 13 cmd")
                self.rest(1)
            step += 1
        self.steps = step

    def before_tips(self, hands):
        self.before_tabs(hands)

    def do_tips(self, hands):
        step = 0
        while self.left() > 4:
            turn = step % 4
            if turn == 0:
                hands(f"move {90 + step * 37 % 700} {230 + step % 3 * 2}")
                self.rest(2.5)
            elif turn == 1:
                hands("menu 500 450")
                self.rest(2)
                hands("key 53")
            elif turn == 2:
                hands("click 130 12")
                self.rest(2)
                hands("key 53")
            else:
                hands("key 37 cmd")
                hands("type gard")
                self.rest(2)
                hands("key 53")
                hands("key 53")
            self.rest(1)
            step += 1
        self.steps = step

    def do_apps(self, hands):
        names = ["Calculator", "Dictionary", "Chess", "System Settings", "Font Book"]
        step = 0
        while self.left() > 7:
            name = names[step % len(names)]
            hands("move 640 700")
            quietly("/usr/bin/open", "-a", name)
            self.stay(hands, 4)
            if step % 2:
                close(name)
            self.stay(hands, 2)
            step += 1
        self.steps = step

    def after_apps(self, hands):
        for name in ("Calculator", "Dictionary", "Chess", "System Settings", "Font Book"):
            close(name)

    def before_hide(self, hands):
        self.before_switch(hands)

    def do_hide(self, hands):
        step = 0
        while self.left() > 9:
            hands("focus " + WEB)
            self.rest(2)
            hands("key 46 cmd")
            self.stay(hands, 3)
            hands("focus " + EDITOR)
            self.rest(1)
            browse()
            self.stay(hands, 3)
            step += 1
        self.steps = step

    def before_full(self, hands):
        self.before_switch(hands)

    def do_full(self, hands):
        step = 0
        while self.left() > 9:
            hands("focus " + WEB)
            hands("key 3 cmd ctrl")
            self.rest(8)
            step += 1
        self.steps = step
        if step % 2:
            hands("key 3 cmd ctrl")
            time.sleep(3)

    def before_page(self, hands):
        browse(f"/{self.way}page")
        time.sleep(3)
        hands("focus " + WEB)

    def do_page(self, hands):
        self.do_title(hands)

    def before_plug(self, hands):
        self.before_page(hands)

    def do_plug(self, hands):
        global second
        self.changes = []
        def note(what):
            self.changes.append((time.time(), what))
        for step in range(6):
            if self.left() < 26:
                break
            second.kill()
            second.wait()
            note("out")
            self.rest(10)
            second = monitor()
            note("in")
            self.rest(14)
        self.steps = len(self.changes)

    def before_size(self, hands):
        self.before_page(hands)

    def do_size(self, hands):
        self.changes = []
        for step in range(8):
            if self.left() < 14:
                break
            second.send_signal(signal.SIGUSR1)
            if step % 4 == 3:
                time.sleep(0.4)
                second.send_signal(signal.SIGUSR1)
            self.changes.append((time.time(), "twice" if step % 4 == 3 else "once"))
            self.rest(13)
        self.steps = len(self.changes)

    def go(self, hands, mark):
        hands("key 37 cmd")
        hands("type " + BASE.removeprefix("http://") + "/" + mark)
        hands("key 36")
        self.marks.append(mark)

    def did(self, what):
        self.events.append((time.time(), what))

    def before_single(self, hands):
        self.before_switch(hands)
        hands("focus " + WEB)
        hands("move 700 600")

    def do_single(self, hands):
        self.events = []

        def tab():
            hands("key 17 cmd")
            time.sleep(1)
            self.go(hands, f"singletab{int(time.time()) % 100000}z")

        def menu(line):
            hands(line)
            time.sleep(2)
            hands("key 53")

        def suggest():
            hands("key 37 cmd")
            hands("type gard")
            time.sleep(2)
            hands("key 53")
            hands("key 53")

        def tip():
            hands("move 130 232")
            time.sleep(3)
            hands("move 700 600")

        steps = [
            ("nothing", lambda: None),
            ("page in the same tab", lambda: self.go(hands, f"singlepage{int(time.time()) % 100000}z")),
            ("new tab", tab),
            ("close tab", lambda: hands("key 13 cmd")),
            ("right click menu", lambda: menu("menu 500 450")),
            ("menu bar menu", lambda: menu("click 130 12")),
            ("tooltip", tip),
            ("address suggestion", suggest),
            ("switch to editor", lambda: hands("focus " + EDITOR)),
            ("switch to browser", lambda: hands("focus " + WEB)),
            ("minimize", lambda: hands("key 46 cmd")),
            ("bring back", browse),
            ("into full screen", lambda: hands("key 3 cmd ctrl")),
            ("out of full screen", lambda: hands("key 3 cmd ctrl")),
        ]
        for what, act in steps:
            if self.left() < 28:
                break
            self.did(what)
            began = time.time()
            act()
            self.stay(hands, 28 - (time.time() - began))
        self.steps = len(self.events)

    def before_calm(self, hands):
        self.before_switch(hands)
        hands("focus " + WEB)

    def do_calm(self, hands):
        self.events, self.visits = [], []

        def read(seconds):
            until = time.time() + min(seconds, max(0, self.left()))
            step = 0
            while time.time() < until - 1:
                hands(f"move {600 + step * 13 % 90} {500 + step * 29 % 120}")
                if step % 2:
                    hands("scroll -4")
                step += 1
                time.sleep(max(0, min(5, until - time.time())))

        def visit(what, act, seconds, kind):
            if self.left() < seconds + 3:
                return
            began = time.time()
            self.did(what)
            act()
            self.visits.append((began, time.time() + (1 if kind == "page" else 0), kind))
            read(seconds - (time.time() - began))

        def tab():
            hands("focus " + WEB)
            hands("key 17 cmd")
            time.sleep(1)
            self.go(hands, f"calmtab{len(self.events):03d}z")

        def write():
            hands("focus " + EDITOR)
            time.sleep(2)
            for part in range(3):
                mark = f"calmnote{len(self.events):03d}p{part}z"
                hands(f"type The plan for spring needs {mark} before Friday. ")
                self.marks.append(mark)
                time.sleep(3)

        def menu():
            hands("menu 500 450")
            time.sleep(1.5)
            hands("key 53")

        while self.left() > 60:
            visit("new tab", tab, 40, "page")
            visit("menu", menu, 15, "page")
            visit("page in the same tab", lambda: self.go(hands, f"calmpage{len(self.events):03d}z"), 30, "page")
            visit("switch to editor", write, 35, "app")
            visit("switch to browser and new tab", tab, 35, "page")
            visit("switch to terminal", lambda: hands("focus " + SHELL), 20, "app")
            visit("switch to browser", lambda: hands("focus " + WEB), 15, "page")
            visit("close tab", lambda: hands("key 13 cmd"), 15, "page")
        self.steps = len(self.events)

    def do_away(self, hands):
        pass

    def before_away(self, hands):
        self.before_page(hands)


def times(recall, start, end):
    found, since = [], start
    while since < end:
        reply = recall.get("/v1/frames", since=stamp(since), until=stamp(end), limit=1000)
        rows = reply.get("frames") or next((v for v in reply.values() if isinstance(v, list)), [])
        if not rows:
            return found, reply if "error" in reply else None
        for row in rows:
            text = next((str(row[k]) for k in ("capturedAt", "at", "time", "timestamp") if k in row), None)
            if text is None:
                return found, {"row": row}
            found.append((parse(text), row.get("displayID", 0)))
        if not reply.get("hasMore"):
            break
        since = found[-1][0] + 0.001
    return sorted(one for one in set(found) if start <= one[0] <= end), None


def stamp(value):
    return datetime.datetime.fromtimestamp(value, datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def parse(text):
    return datetime.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


def log_lines(start, end):
    text = subprocess.run(["/usr/bin/log", "show", "--style", "syslog", "--start", f"@{int(start)}", "--end", f"@{int(end) + 1}", "--predicate", 'subsystem == "io.github.harsha0912.recall"'], capture_output=True, text=True).stdout
    found = []
    for line in text.splitlines():
        match = re.match(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+)([+-]\d{4})\s+.*?\]: (?:\([^)]*\) )?\[[^\]]*:(\w+)\] (.*)", line)
        if match:
            found.append((datetime.datetime.strptime(match[1] + match[2], "%Y-%m-%d %H:%M:%S.%f%z").timestamp(), match[3], match[4]))
    return found


def drops(lines, start, end):
    count = collections.Counter()
    for at, _, text in lines:
        if start <= at <= end and text.startswith("visual frames:"):
            released = re.search(r"(\d+) released", text)
            count["released"] += int(released[1]) if released else 0
            inside = re.search(r"\((.*)\)", text)
            for number, why in re.findall(r"(\d+) ([a-z ]+)", inside[1] if inside else ""):
                count[why.strip()] += int(number)
    return count


def report(block, recall, lines, pace):
    rows, trouble = times(recall, block.start, block.end)
    screens = sorted({screen for _, screen in rows}) or [0]
    of = {screen: [at for at, one in rows if one == screen] for screen in screens}
    saved = [at for at, _ in rows]
    gaps = []
    for number, screen in enumerate(screens):
        points = [block.start, *of[screen], block.end]
        gaps += [(b - a, a, number) for a, b in zip(points, points[1:]) if b - a > max(LONGEST, 1.5 / pace)]
    seen = {mark: False for mark in block.marks}
    for mark in seen:
        reply = recall.get("/v1/search", q=mark, mode="keyword", kind="screen", limit=3)
        seen[mark] = mark in json.dumps(reply.get("results", []))
        trouble = trouble or (reply if "results" not in reply else None)
    total = drops(lines, block.start, block.end)
    slow = [float(n) for at, _, text in lines if block.start <= at <= block.end for n in re.findall(r"filter update (\d+\.\d) s", text)]
    say("BLOCK", json.dumps({
        "block": block.name, "at": int(block.start), "s": round(block.seconds), "steps": getattr(block, "steps", None),
        "saved": len(saved), "kept": block.after - block.before, "screens": [len(of[one]) for one in screens], "expected": round(block.seconds * pace),
        "gaps": len(gaps), "gap_s": round(sum(g[0] for g in gaps), 1), "longest": round(max((g[0] for g in gaps), default=0), 1),
        "marks": len(seen), "missing": [m for m, ok in seen.items() if not ok][:12], "missing_count": sum(not ok for ok in seen.values()),
        "drops": dict(total), "slow_filter": [len(slow), max(slow, default=0)],
    }))
    if block.titles:
        say(f"  TITLES {len(block.titles)} different, most often", json.dumps(block.titles.most_common(5), ensure_ascii=False)[:380])
    if trouble:
        say("  TROUBLE", json.dumps(trouble)[:400])
    for length, at, number in sorted(gaps, reverse=True)[:8]:
        why = drops(lines, at - 0.5, at + length + 2.5)
        say(f"  GAP {length:.1f} s screen {number} at +{at - block.start:.0f} {dict(why)}")
    visits = getattr(block, "visits", [])
    if len(visits) > 2:
        blind, unseen = [], collections.Counter()
        for (_, ready, what), (leaving, _, _) in zip(visits, visits[1:]):
            shown = [at + 0.5 for at in saved if ready - 0.5 <= at + 0.5 <= leaving + 0.5]
            unseen[what] += not shown
            unseen[what + "s"] += 1
            blind.append(leaving - max(shown, default=ready))
        blind.sort()
        say(f"  SWITCHES {len(blind)} seconds without a picture before leaving: middle {blind[len(blind) // 2]:.1f}, worst {blind[-1]:.1f}, over 2 s {sum(b > 2 for b in blind)}; never in a picture: {unseen['page']} of {unseen['pages']} pages, {unseen['app']} of {unseen['apps']} other visits")
    events = getattr(block, "events", [])
    lost = collections.defaultdict(list)
    for number, (at, what) in enumerate(events):
        until = min(events[number + 1][0] if number + 1 < len(events) else block.end, block.end)
        inside = [one for one in saved if at <= one + 0.5 < until]
        points = [at, *(one + 0.5 for one in inside), until]
        longest = max(b - a for a, b in zip(points, points[1:]))
        missing = max(0, until - at - len(inside) / pace)
        lost[what].append((round(missing, 1), round(longest, 1)))
        if block.kind == "single":
            say(f"  EVENT {what} | seconds {until - at:.1f} | lost {missing:.1f} | longest gap {longest:.1f} | {dict(drops(lines, at, until))}")
    if block.kind == "calm":
        for what, values in lost.items():
            say(f"  AFTER {what} | times {len(values)} | lost each {[v[0] for v in values]} | longest gap {[v[1] for v in values]}")
    for change, what in getattr(block, "changes", []):
        after = [round(min((at - change for at in of[one] if at > change), default=-1), 1) for one in screens]
        say(f"  CHANGE {what} at +{change - block.start:.0f}, first picture after it by screen {after}")


def first(hands, recall):
    hands("move 333 222")
    say("CHECK pointer moves", hands("where") == "333 222", hands("where"))
    quietly("/usr/bin/open", "-a", "TextEdit", str(work / "note.txt"))
    browse("/start")
    time.sleep(5)
    say("CHECK switch", hands("focus " + EDITOR), hands("focus " + WEB), hands("focus " + EDITOR))
    hands("click 1000 700")
    time.sleep(1)
    front = hands("front")
    say("CHECK click changes the front window", front, subprocess.run(["/bin/ps", "-o", "comm=", "-p", front], capture_output=True, text=True).stdout.strip()[-40:])
    say(" ", recall.command("call-mode", "on"))
    time.sleep(3)
    say("  PLAY", int(time.time()))
    (work / "play").touch()
    return time.time()


PLANS = {
    "first": [("title.fixed", 60), ("title.spin", 60), ("switch", 60)],
    "titles": [("title.fixed", 90), ("title.spin", 90), ("title.star", 60), ("title.slash", 60), ("title.dots", 60), ("title.words", 90), ("title.programs", 90), ("title.spin4", 60), ("title.programs4", 60), ("title.fixed4", 60)],
    "use": [("switch", 120), ("switch.slow", 120), ("tabs", 110), ("tips", 110), ("apps", 80), ("hide", 80), ("full", 80)],
    "chrome": [("switch", 120), ("switch.slow", 120), ("tabs", 110), ("tips", 110), ("hide", 80), ("full", 80), ("page.count", 60)],
    "pace": [("switch.2", 60), ("switch.4", 100), ("switch.7", 140), ("switch.12", 180), ("switch.30", 215)],
    "slowtitles": [("title.fixed", 75), ("title.third", 90), ("title.sixth", 90), ("title.fifteenth", 120), ("title.shell", 90), ("title.agent", 90), ("title.dots", 45), ("title.slash", 45), ("title.words", 60)],
    "two": [("title.fixed", 60), ("switch", 100), ("tips", 80), ("apps", 70), ("title.programs", 60), ("size", 120), ("plug", 160), ("title.fixed", 45)],
    "single": [("single", 400), ("single", 400), ("single", 400)],
    "calm": [("calm", 900)],
    "counting": [("page.steady", 60), ("page.every2", 80), ("page.every5", 100), ("page.every10", 120), ("page.every20", 160), ("page.every60", 200)],
    "names": [("title.fixed", 60), ("title.agent", 90), ("title.shell", 90), ("title.claudetools", 90), ("title.codextools", 90), ("plain.fixed", 60), ("plain.agent", 90), ("plain.shell", 90), ("plain.claudetools", 90), ("plain.codextools", 90)],
    "signs": [("title.fixed", 60), ("title.slash", 60), ("title.dots", 60), ("title.codexwait", 60), ("title.spin", 60), ("title.claude", 60), ("title.words", 60), ("title.fixed", 60)],
    "coding": [("title.fixed", 60), ("title.claude", 90), ("title.claudetools", 90), ("title.codex", 90), ("title.codextools", 90), ("title.codexwait", 60), ("title.cursor", 60), ("title.fixed", 60)],
    "load": [("switch.fast", 90), ("switch.busy", 120), ("switch.crowd", 120), ("page.count", 60), ("page.blink", 60), ("away", 150), ("title.fixed", 60)],
}
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
threading.Thread(target=server.serve_forever, daemon=True).start()
BASE = f"http://127.0.0.1:{server.server_address[1]}"
name, _, given = plan.partition("@")
pace = float(given or 1)
if name.endswith("chrome"):
    WEB = "com.google.Chrome"
if name not in PLANS:
    name = name[:-6]
(work / "note.txt").write_text("Planning notes\n\n")
say(subprocess.run([HANDS, "access"], capture_output=True, text=True).stdout.strip())
say("APPS", ", ".join(p.stem for p in pathlib.Path("/Applications").glob("*.app"))[:400])
for one in ("com.apple.Terminal", "com.apple.TextEdit", "com.apple.Safari"):
    quietly("/usr/bin/defaults", "write", one, "NSQuitAlwaysKeepsWindows", "-bool", "false")
if WEB == "com.google.Chrome":
    app_folder = "/Applications/Google Chrome.app"
    mark = quietly("/usr/bin/xattr", "-p", "com.apple.quarantine", app_folder).returncode == 0
    gone = quietly("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", app_folder).returncode
    say("BROWSER download mark", mark, "removed", gone, "signature", quietly("/usr/bin/codesign", "--verify", "--deep", "--strict", app_folder).returncode)
hands = Hands()
long = sum(seconds + 14 for _, seconds in PLANS[name]) + 150
watcher = subprocess.Popen([str(pathlib.Path(__file__).with_name("watch-recall.sh")), str(work / "watch"), str(int(min(long, float(os.environ["GAP_END"]) - time.time() - 90)))], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
time.sleep(15)
second = monitor() if name == "two" else None
if second:
    say("SECOND", (work / "display.log").read_text().strip()[:300], subprocess.run([HANDS, "access"], capture_output=True, text=True).stdout.strip())
quietly("/usr/bin/open", "-g", str(work / "Clock.app"))
time.sleep(2)
recall = Recall(pace)
time.sleep(4)
state = recall.state()
say("STATUS", json.dumps({k: state.get(k) for k in ("state", "message", "accessibilityTrusted", "screenRecording", "microphone")}))
if state.get("state") != "recording":
    say("NOT RECORDING", (work / "app.log").read_text(errors="replace")[-600:])
    recall.process.kill()
    sys.exit(4)
spoken = first(hands, recall) if name == "first" else None
blocks = []
for block, seconds in PLANS[name]:
    if time.time() + seconds + WARM + 230 > float(os.environ["GAP_END"]):
        say("SKIPPED", block)
        continue
    one = Block(block, seconds)
    one.run(hands, recall)
    blocks.append(one)
    say("RAN", block, "kept", one.after - one.before, "at", round(time.time() - BEGAN))
    if recall.process.poll() is not None:
        say("RECALL ENDED", recall.process.returncode)
        sys.exit(5)
time.sleep(75)
lines = log_lines(blocks[0].start - 10, time.time())
say("LOG", len(lines), "FOCUS", dict(hands.answers), "WINDOWS", hands("count"))
if spoken:
    say("CHECK speech", json.dumps(recall.get("/v1/search", q="pancakes", mode="keyword", kind="audio", limit=2))[:500])
    say("  FRAMES", json.dumps(recall.get("/v1/frames", since=stamp(blocks[0].start), until=stamp(blocks[0].end), limit=2))[:500])
for block in blocks:
    report(block, recall, lines, pace)
for line in recall.state().get("sources") or []:
    say("  SOURCE", line.replace("\n", " ")[:300])
ended = []
asked = time.monotonic()
waiter = threading.Thread(target=lambda: (recall.process.wait(), ended.append(time.monotonic())), daemon=True)
waiter.start()
say("QUIT on purpose", int(time.time()), recall.command("quit"))
try:
    waiter.join(20)
    if not ended:
        raise subprocess.TimeoutExpired("quit", 20)
    say("CHECK quit", recall.process.returncode, "after", round(ended[0] - asked, 2), "s")
except subprocess.TimeoutExpired:
    say("CHECK quit FAILED, stopping it")
    recall.process.kill()
for one in ("Terminal", "TextEdit", "Safari", "Google Chrome", "Clock", "Filler"):
    close(one)
if second:
    second.kill()
    say("MONITOR", (work / "display.log").read_text().strip()[-600:])
try:
    watched = watcher.communicate(timeout=max(30, float(os.environ["GAP_END"]) - time.time() - 20))[0].strip()
    if os.environ.get("GITHUB_ACTIONS") == "true":
        watched = "\n".join(line for line in watched.splitlines() if line.startswith(("REPORTS", "FREEZES", "WATCH")))
    say(watched)
except subprocess.TimeoutExpired:
    say("WATCH NOT DONE")
    watcher.kill()
say("GAPS DONE", round(time.time() - BEGAN))
