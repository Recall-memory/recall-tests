import collections, http.server, json, os, pathlib, plistlib, re, shutil, signal, statistics, subprocess, sys, threading, time, traceback, urllib.request

here = pathlib.Path(__file__).resolve().parent
BROWSERS = {
    "edge": ("https://go.microsoft.com/fwlink/?linkid=2093504", "UBF8T346G9", "com.microsoft.edgemac"),
    "brave": ("https://referrals.brave.com/latest/Brave-Browser-arm64.dmg", "KL8N8XSYF4", "com.brave.Browser"),
}
OPTIONS = ["--no-first-run", "--no-default-browser-check", "--use-mock-keychain"]
WAITS, TIMES, SIZE, LIMIT = (0, 5, 20), 30, 8_000_000, int(os.environ.get("LIMIT", 1500))
COUNT = int(os.environ.get("COUNT", TIMES))
REPEATS = 2
LANGUAGES = ("en", "de", "es", "fr", "ja")
BEGAN = time.time()
WRONG = ("new address, old words", "old address, new words", "other words")
OPEN = ("two pages", "no address", "failed", "unanswered")
notes, events, plan, shown, asked_for = [], {}, {}, collections.defaultdict(list), collections.Counter()


def note(kind, **more):
    notes.append({"s": round(time.time() - BEGAN, 1), "kind": kind, **more})


def run(*command, limit=60):
    try:
        done = subprocess.run([str(word) for word in command], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit)
        return done.returncode, (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return None, f"no answer in {limit} s"


def mark(address):
    found = re.search(r"/p/(\d{4})/", address or "")
    return int(found[1]) if found else None


def numbers(words):
    return {int(n) for word in words for n in re.findall(r"(?:Heading|Text of) (\d{4})", word)}


def pair(page, old, new):
    if page["cut"]:
        return "failed"
    if page["address"] != page["again"]:
        return "moving"
    where, words = mark(page["address"]), numbers(page["words"])
    if where not in (old, new):
        return "no address" if words else "empty page"
    if not words:
        return "new address, no words" if where == new else "old address, no words"
    if words == {where}:
        return "new" if where == new else "old"
    if where == new and old in words:
        return "new address, old words"
    if where == old and new in words:
        return "old address, new words"
    return "other words"


def state(look, old, new):
    if "error" in look or look.get("cut"):
        return "failed"
    found = [pair(page, old, new) for page in look["pages"] if not page["inside"]]
    wrong = [one for one in found if one in WRONG]
    if wrong:
        return wrong[0]
    if len(found) == 1 and found[0] in ("new", "old"):
        return found[0]
    if look.get("unanswered"):
        return "unanswered"
    return "no page" if not found else found[0] if len(found) == 1 else "two pages"


def windowed(look, old, new):
    if "error" in look or look.get("cut"):
        return "failed"
    if not look.get("document"):
        return "none"
    if look["document"] != look.get("document again"):
        return "moving"
    where = mark(look["document"])
    words = set().union(*(numbers(page["words"]) for page in look["pages"] if not page["inside"]))
    if where not in (old, new):
        return "no address"
    if not words:
        return "no words"
    if words == {where}:
        return "fits"
    return WRONG[0] if where == new and old in words else WRONG[1] if where == old and new in words else WRONG[2]


def titles(look, old, new):
    pages = [page for page in look.get("pages", []) if not page["inside"]]
    if len(pages) != 1 or pages[0]["address"] != pages[0]["again"]:
        return {}
    if look.get("title") != look.get("title again"):
        return {}
    where, found = mark(pages[0]["address"]), {}
    for name, title in (("page", pages[0]["title"]), ("window", look.get("title"))):
        own = re.search(r"Title (\d{4})", title or "")
        if where in (old, new):
            found[name] = "none" if not own else "fits" if int(own[1]) == where else "new address, old title" if where == new else "old address, new title"
    return found


def lasted(rows, wrong):
    at = [i for i, row in enumerate(rows) if row[2] in wrong]
    if not at:
        return None
    before = rows[at[0] - 1][0] if at[0] else rows[at[0]][0]
    after = rows[at[-1] + 1][1] if at[-1] + 1 < len(rows) else None
    return [round(1000 * (rows[at[-1]][0] - rows[at[0]][0])), None if after is None else round(1000 * (after - before))]


def disturbances(rows):
    bad = [one[0] for one, after in zip(rows, rows[1:]) if after[0] - one[0] > 0.35] + [row[0] for row in rows if row[2] in OPEN]
    first = next((i for i, row in enumerate(rows) if row[2].startswith("new")), None)
    if first is None:
        return [len(bad), len(bad)]
    change = next((row[0] for row in reversed(rows[:first]) if row[2].startswith("old")), rows[0][0])
    return [len(bad), sum(change <= at <= rows[first][0] + 1 for at in bad)]


def apart(move):
    own = move["way"] in ("inside", "held")
    mixed = any(move["states"].get(name) for name in WRONG[1:])
    return bool(move["window wrong"] or (move["late"] or mixed if own else move["wrong"]))


def clean(move):
    return move["complete"] and move["gap"] <= 350 and not any(move["states"].get(name) for name in OPEN) and not move["window address"].get("no address")


def why_again(move):
    if clean(move) or apart(move) or move["gap"] > 1000 or any(move["states"].get(name) for name in ("two pages", "no address")) or move["window address"].get("no address"):
        return None
    if not move["began"]:
        return "never began"
    silent = move["states"].get("failed") or move["states"].get("unanswered") or move["gap"] > 350
    return "no answer" if silent and move["complete"] else None


def judged_moves(moves, disturbed=()):
    table = {}
    for move in moves:
        row = table.setdefault(f"{move['way']} {move['wait']}", collections.Counter())
        row["moves"] += 1
        row["to another site"] += move["other"]
        row["complete"] += move["complete"]
        row["wrong"] += move["wrong"] is not None
        row["wrong, to another site"] += bool(move["wrong"] and move["other"])
        row["late"] += bool(move["late"])
        row["mixed up"] += sum(move["states"].get(name, 0) for name in WRONG[1:])
        row["looks far apart"] += move["gap"] > 350
        row["from memory"] += move["memory"]
        for name, count in move["states"].items():
            row["looks: " + name] += count
        for name, count in move["window address"].items():
            row["window address: " + name] += count
        row["window address wrong"] += move["window wrong"] is not None
        for name in ("page", "window"):
            row[f"{name} title wrong"] += move["titles"].get(name) is not None
    for key, row in table.items():
        mine = [move for move in moves if f"{move['way']} {move['wait']}" == key]
        row["longest ms"] = max((99_999 if move["wrong"][1] is None else move["wrong"][1] for move in mine if move["wrong"]), default=0)
        row["longest late ms"] = max((move["late"][1] for move in mine if move["late"]), default=0)
        for name in ("page", "window"):
            row[f"longest {name} title ms"] = max((99_999 if move["titles"][name][1] is None else move["titles"][name][1] for move in mine if move["titles"].get(name)), default=0)
        row["longest window address ms"] = max((99_999 if move["window wrong"][1] is None else move["window wrong"][1] for move in mine if move["window wrong"]), default=0)
        given = any(set(move["window address"]) - {"none", "failed"} for move in mine)
        row["window address"] = "given" if given else "never given"
        again = [move for move in disturbed if f"{move['way']} {move['wait']}" == key]
        row["disturbed and repeated"] = len(again)
        for reason in ("no answer", "never began"):
            row["repeated: " + reason] = sum(move["why again"] == reason for move in again)
        row["disturbed looks"] = sum(move["disturbed"][0] for move in mine + again)
        row["disturbed looks in the first second"] = sum(move["disturbed"][1] for move in mine + again)
        row["longest gap ms"] = max(move["gap"] for move in mine + again)
        whole = all(clean(move) for move in mine) and len(mine) >= TIMES and 4 * len(again) <= len(mine + again) and row["longest gap ms"] <= 1000
        row["result"] = "differs" if any(apart(move) for move in mine) else "together" if whole else "unclear"
    return {key: dict(row) for key, row in table.items()}


def fitting(page):
    words, both = numbers(page["words"]), {mark(page["address"]), mark(page["again"])}
    if not words:
        return "no words"
    if (page["address"] or "").startswith("devtools"):
        return "inside the tools"
    if page["address"] != page["again"]:
        return "moving" if words <= both else "other words"
    if not page["address"]:
        return "no address"
    return "fits" if words <= both else "other words"


def judged_places(rounds):
    table = {}
    for one in rounds:
        row = table.setdefault(one["setup"], collections.Counter())
        row["rounds"] += 1
        row["ready"] += one["ready"]
        row["repeated"] += one["again"]
        for step in (100, 250, 500, 1000, 2000):
            row[f"missing for over {step} ms"] += one["longest"] > step
            row[f"second listed over {step} ms after its picture"] += one["late"] > step
        row["not offered"] += "no such item" in json.dumps(one["told"])
        row["not all listed"] += bool(one["missing"])
        row["nothing shows it"] += bool(one["unmarked"])
        row["second never listed"] += one["late"] == 99_999
        row["missing again"] += bool(one["lost"]["seen"])
        row["missing again, shown"] += bool(one["lost"]["shown"])
        row["missing again, picture unsure"] += bool(one["lost"]["unsure"])
        row["other words"] += bool(one["words"].get("other words"))
        for name, count in one["words"].items():
            row["looks at words: " + name] += count
        for name in ("longest", "late", "first look"):
            row[name + " ms"] = max(row[name + " ms"], one[name])
        row["unanswered"] = max(row["unanswered"], one["unanswered"])
    for row in table.values():
        row["result"] = "other words" if row["other words"] else "missing again" if row["missing again"] else "not listed" if row["nothing shows it"] else "shown as missing" if row["not all listed"] else "listed" if row["ready"] == row["rounds"] >= TIMES and 4 * row["repeated"] <= row["rounds"] + row["repeated"] else "not offered" if row["not offered"] == row["rounds"] else "unclear"
    return {key: dict(row) for key, row in table.items()}


def listing(looks, number, drawn):
    if drawn is None:
        return 0, 0
    first = next((i for i, look in enumerate(looks) if number in {mark(address) for address, _ in look[3]}), None)
    late = 99_999 if first is None else max(0, round(1000 * (looks[first][1] - drawn))) if first else 0
    return late, max(0, round(1000 * (looks[0][0] - drawn)))


def compared(looks, pings, began, known=()):
    seen, missing, sure, before, lost = [], [], 0, set(known), {"seen": 0, "shown": 0, "unsure": 0}
    for at, till, sign, pages in looks:
        listed = {mark(address) for address, _ in pages}
        there = [number for number, times in pings.items() if any(at - 0.5 < ping <= at for ping in times) and any(till <= ping < till + 0.5 for ping in times)]
        gone = [number for number in there if number not in listed]
        sure += not sign and len(there) == len(pings)
        for number in before & set(pings) - listed:
            lost["shown" if sign else "seen" if number in there else "unsure"] += 1
        before |= listed
        seen.append((at, till, "missing" if gone else "all" if len(there) == len(pings) else "unknown"))
        if gone:
            missing.append({"ms": round(1000 * (at - began)), "which": gone, "sign": sign, "pages": pages})
    return seen, missing, sure, lost


def pieces(title):
    return {piece for piece in re.split(r"[\s\-–—()\[\]:,|]+", title or "") if piece}


def judged_kinds(openings):
    table, words = {}, {}
    for language in sorted({one["language"] for one in openings}):
        for asked in (False, True):
            mine = [one for one in openings if (one["language"], one["asked"]) == (language, asked)]
            for kind in sorted({one["kind"] for one in mine}):
                for other in sorted({one["kind"] for one in mine} - {kind, "swapped"}):
                    left, right = ([one for one in mine if one["kind"] == name] for name in (kind, other))
                    rows = [row for one in left for row in one["rows"]]
                    usual = set().union(*(pieces(row["title"]) for one in right for row in one["rows"]))
                    named = [pieces(row["title"]) for row in rows if row["title"]]
                    only = (set.intersection(*named) if named else set()) - usual
                    empty = sum(not row["title"] for row in rows)
                    whole = min(len(left), len(right)) >= 6 and 4 * sum(bool(one.get("again")) for one in left) <= len(left) and all(one["came"] and one["rows"] and one.get("page", True) and one["speaks"] for one in left + right)
                    words[language, asked, kind, other] = only
                    changed = asked and only != words.get((language, False, kind, other), only)
                    table[f"{language} {'after' if asked else 'before'} {kind} / {other}"] = {
                        "openings": [len(left), len(right)], "did not come at first": sum(bool(one.get("again")) for one in left), "came": [sum(one["came"] for one in left), sum(one["came"] for one in right)],
                        "only here": sorted(only), "titles": sorted({row["title"] or "" for row in rows})[:12], "looks": len(rows), "looks without a title": empty,
                        "result": "unclear" if not whole else "nothing" if not only else "changed by asking" if changed else "only without a title" if empty else "always"}
    return table


class Pages(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        parts, body, kind = self.path.strip("/").split("/"), b"", "text/plain"
        if parts[0] == "note" and len(parts) == 3:
            if parts[1] == "shown":
                shown[int(parts[2])].append(time.time())
            else:
                events.setdefault((parts[1], int(parts[2])), time.time())
        elif parts[0] == "p" and len(parts) == 3:
            number, wait = int(parts[1]), int(parts[2])
            asked_for[number] += 1
            time.sleep(min(wait, 50) / 10)
            kind, body = "text/html; charset=utf-8", page(number, plan.get(number, {})).encode()
        self.send_response(200)
        self.send_header("Content-Type", kind)
        if not plan.get(int(parts[1]) if parts[0] == "p" else 0, {}).get("kept"):
            self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass

    def log_message(self, *_):
        pass


def page(number, how):
    act = ""
    if "next" in how:
        act = f"<a href='{how['next']}' style='position:fixed;inset:0;display:block'></a>"
    if "inside" in how:
        new, wait, held = how["inside"], how["wait"] * 100, how.get("held", 0)
        act = f"<a href='#' id=go style='position:fixed;inset:0;display:block'></a>"
        act += f"<script>go.onclick=e=>{{e.preventDefault();history.pushState(0,'','/p/{new}/00');setTimeout(()=>{{const put=()=>{{document.title='Title {new}';h.textContent='Heading {new}';t.textContent='Text of {new}'}};"
        act += f"if({held}){{fetch('/note/moved/{new}');setTimeout(put,{held})}}else{{put();fetch('/note/moved/{new}')}}}},{wait})}}</script>"
    if "frame" in how:
        act += f"<iframe src='{how['frame']}' style='width:400px;height:200px'></iframe>"
    watch = f"let last=0;const s=now=>{{if(now-last>120){{last=now;fetch('/note/shown/{number}')}}requestAnimationFrame(s)}};requestAnimationFrame(s);" if how.get("counts") else ""
    return (f"<!doctype html><meta charset=utf-8><title>Title {number}</title><h1 id=h>Heading {number}</h1><p id=t>Text of {number}</p>{act}"
            f"<script>addEventListener('load',()=>fetch('/note/loaded/{number}'));{watch}</script>")


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True


class Helper:
    def __init__(self, tool, app):
        self.process = subprocess.Popen([str(tool), str(app)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)

    def send(self, words):
        self.process.stdin.write(words + "\n")
        self.process.stdin.flush()

    def answer(self):
        return json.loads(self.process.stdout.readline() or '{"error": "helper ended"}')

    def __call__(self, words):
        self.send(words)
        return self.answer()


def signed(app, original, team):
    told = {}
    rule = f'-R=anchor apple generic and certificate leaf[subject.OU] = "{team}"'

    def ask(name, kind, *how):
        code, words = run("/usr/bin/codesign", "--verify", "--deep", *how, app if name == "copy" else original, limit=300)
        told[f"{name} {kind}"] = [code, sorted({re.sub(r" found on .*", "", row.split(": ", 1)[-1])[:160] for row in words.splitlines()})[:4]]
        return code == 0

    first = ask("copy", "strict", "--strict")
    if not first and any("com.apple.FinderInfo" in row or "Finder information" in row for row in told["copy strict"][1]):
        ask("original", "strict", "--strict")
        run("/usr/bin/xattr", "-dr", "com.apple.FinderInfo", app, limit=300)
        told["Finder marks taken off the copy"] = True
        first = ask("copy", "strict again", "--strict")
    return all([first, ask("copy", "plain", rule), ask("original", "plain", rule)]), told


class Browser:
    def __init__(self, name, work):
        self.name, self.work, self.number, self.port, self.hosts = name, work, 1000, 0, {}
        self.address, self.team, self.bundle = BROWSERS[name]
        self.app = self.fetch()
        self.profile = 0

    def fetch(self):
        packed, apps = self.work / "packed", self.work / "apps"
        apps.mkdir()
        code, words = run("/usr/bin/curl", "-fsSL", "--retry", "3", "-o", packed, self.address, limit=400)
        note("DOWNLOAD", browser=self.name, code=code, words=words[-200:], size=packed.stat().st_size if packed.exists() else 0)
        if self.name == "edge":
            run("/usr/sbin/pkgutil", "--expand-full", packed, self.work / "open", limit=400)
            found = next((self.work / "open").rglob("Microsoft Edge.app"))
        else:
            (self.work / "open").mkdir()
            run("/usr/bin/hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", self.work / "open", packed, limit=200)
            found = self.work / "open" / "Brave Browser.app"
        app = apps / found.name
        run("/usr/bin/ditto", found, app, limit=300)
        good, told = signed(app, found, self.team)
        team = re.search(r"TeamIdentifier=(\S+)", run("/usr/bin/codesign", "-dv", "--verbose=2", app)[1])
        version = plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
        note("BROWSER", browser=self.name, version=version, signed=good, team=team and team[1], told=told)
        print(self.name, version, "macOS", run("/usr/bin/sw_vers", "-productVersion")[1], flush=True)
        if not good or not team or team[1] != self.team:
            raise RuntimeError("the browser isn't signed by its maker")
        return app

    def open(self, *where):
        done = run("/usr/bin/open", "-na", self.app, "--args", *OPTIONS, f"--user-data-dir={self.work}/profile{self.profile}", *where, limit=40)
        if getattr(self, "hands", None) and self.hands.process.poll() is None:
            self.hands("front")
        return done

    def titled(self, number, seconds=8):
        return self.wait(lambda: f"Title {number}" in (self.hands("title").get("title") or ""), seconds)

    def start(self, language=None, **how):
        self.quit()
        self.profile += 1
        if language:
            run("/usr/bin/defaults", "write", self.bundle, "AppleLanguages", "-array", language)
        number = self.new(**how)
        self.open(self.url(number))
        self.look, self.hands = Helper(self.work / "window", self.app), Helper(self.work / "window", self.app)
        if not self.wait(lambda: ("loaded", number) in events, 60):
            raise RuntimeError("the first page didn't load")
        time.sleep(3)
        note("FRONT", active=self.hands("front"))
        return number

    def quit(self):
        for helper in (getattr(self, "look", None), getattr(self, "hands", None)):
            if helper:
                helper.process.kill()
        run("/usr/bin/pkill", "-KILL", "-f", str(self.app))
        time.sleep(1)

    def new(self, other=False, **how):
        self.number += 1
        self.hosts[self.number] = "127.0.0.1" if other else "localhost"
        plan[self.number] = how
        return self.number

    def url(self, number, wait=0):
        return f"http://{self.hosts[number]}:{self.port}/p/{number}/{wait:02d}"

    def wait(self, ready, seconds):
        end = time.time() + seconds
        while time.time() < end:
            if ready():
                return True
            time.sleep(0.02)
        return False

    def ask(self, number):
        asked, result = time.time(), self.look("ask")
        there = self.wait(lambda: time.sleep(0.23) or state(self.look("look"), -1, number) == "new", 20)
        note("ASKED", result=result, there=there, seconds=round(time.time() - asked, 2))
        return there


def one_move(browser, way, wait, pause, old, new, act):
    rows, whole, kinds, odd, settled, began = [], [], collections.defaultdict(list), [], None, time.time()
    first, before = browser.look("look"), asked_for[new]
    ready = state(first, -1, old) == "new"
    doing = threading.Thread(target=act, args=(first,), daemon=True)
    doing.start()
    while time.time() - began < pause / 10 + 9:
        at = time.time()
        look = browser.look("look")
        now = state(look, old, new)
        rows.append((look.get("at", at), time.time(), now))
        whole.append((*rows[-1][:2], windowed(look, old, new)))
        for name, found in titles(look, old, new).items():
            kinds[name].append((look["at"], time.time(), found))
        if (now in WRONG + OPEN or whole[-1][2] in WRONG) and len(odd) < 8:
            odd.append({"ms": round(1000 * (at - began)), "state": now, "window": [whole[-1][2], look.get("document")], "unanswered": look.get("unanswered"), "pages": look.get("pages"), "title": look.get("title")})
        settled = (settled or at) if now == "new" else None
        if settled and at - settled > 1.2:
            break
        time.sleep(max(0, 0.1 - (time.time() - at)))
    doing.join(5)
    moved, own = events.get(("moved", new)), way in ("inside", "held")
    late = [round(1000 * (row[0] - moved)) for row in rows if moved and row[2] == "new address, old words" and row[0] > moved]
    judged = [row for row in whole if not own or row[2] in WRONG[1:] or (moved and row[0] > moved)]
    if own:
        kinds = {name: [row for row in found if moved and row[0] > moved] for name, found in kinds.items()}
    began_at_all = asked_for[new] > before or bool(moved) or set(collections.Counter(row[2] for row in rows)) - {"old"} != set()
    return {"began": began_at_all, "way": way, "wait": wait, "old": old, "new": new, "other": browser.hosts[old] != browser.hosts[new], "complete": bool(ready and settled and (moved or not own)),
            "states": dict(collections.Counter(row[2] for row in rows)), "wrong": lasted(rows, WRONG), "window address": dict(collections.Counter(row[2] for row in whole)), "window wrong": lasted(judged, WRONG), "late": [len(late), late[-1]] if late else None,
            "memory": way == "back" and asked_for[new] == before, "titles": {name: lasted(found, ("new address, old title", "old address, new title")) for name, found in kinds.items()},
            "disturbed": disturbances(rows), "gap": round(1000 * max([after[0] - one[0] for one, after in zip(rows, rows[1:])] or [9.999])), "odd": odd}


def order(browser, ways):
    moves = []
    note("MOVES", moves=moves)
    current = browser.start(counts=False)
    if not browser.ask(current):
        note("STOPPED EARLY", why="no page after asking")
        return
    centre = lambda look: f"click {look['place'][0] + look['place'][2] // 2} {look['place'][1] + look['place'][3] * 2 // 3}" if "place" in look else "title"

    def typed(where):
        def act(_):
            browser.hands("key 37 cmd")
            time.sleep(0.15)
            browser.hands("type " + where)
            browser.hands("key 36")
        return act

    done, disturbed = {}, []
    note("DISTURBED", moves=disturbed)

    def go_to(number, wait=0):
        for _ in range(2):
            typed(browser.url(number, wait))(None)
            if browser.wait(lambda: state(browser.look("look"), -1, number) == "new", 5):
                return
        note("NOT THERE", number=number)

    try:
        for way in ways:
            for turn in range(3 if way == "held" else COUNT):
                for wait, attempt in ((wait, attempt) for wait in {"back": (*WAITS, "kept"), "held": (0,)}.get(way, WAITS) for attempt in range(REPEATS + 1)):
                    if attempt and done[way, wait]:
                        continue
                    pause, other = 0 if wait == "kept" else wait, bool(turn % 2)
                    if way == "link":
                        new = browser.new(other=other)
                        old = browser.new(next=browser.url(new, pause))
                        act = lambda look: browser.hands(centre(look))
                    elif way == "typed":
                        old, new = browser.new(), browser.new(other=other)
                        act = typed(browser.url(new, pause))
                    elif way == "back":
                        old, new = browser.new(), browser.new(other=other, kept=wait == "kept")
                        go_to(new, pause)
                        act = lambda _: browser.hands("key 33 cmd")
                    else:
                        new = browser.new()
                        old = browser.new(inside=new, wait=pause, held=1000 if way == "held" else 0)
                        act = lambda look: browser.hands(centre(look))
                    go_to(old)
                    move = one_move(browser, way, wait, pause, old, new, act)
                    move["why again"] = why_again(move) if attempt < REPEATS else None
                    done[way, wait] = move["why again"] is None
                    (moves if done[way, wait] else disturbed).append(move)
    finally:
        held = [move for move in moves if move["way"] == "held"]
        note("RESULT", part="order", table=judged_moves(moves, disturbed), held="found" if len(held) == 3 and all(move["late"] and move["late"][1] >= 700 for move in held) else "not used" if not held else "NOT FOUND")


def places(browser, setups):
    rounds = []
    note("ROUNDS", rounds=rounds)
    asked = browser.ask(browser.start(counts=True))
    try:
        for setup in setups:
            for turn in range(3 if setup == "left out" else COUNT):
                for again in range(REPEATS + 1):
                    one = one_place(browser, setup, turn, any(one["ready"] for one in rounds if one["setup"] == setup))
                    if one["sure"] or one["missing"] or one["late"] or one["lost"]["seen"] or one["words"].get("other words") or "no such item" in json.dumps(one["told"]):
                        break
                    note("ROUND NEVER BEGAN", setup=setup, turn=turn, told=one["told"])
                rounds.append({"setup": setup, **one, "ready": bool(asked and one["ready"]), "again": again})
    finally:
        left = [one for one in rounds if one["setup"] == "left out"]
        note("RESULT", part="places", table=judged_places(rounds), left_out="found" if len(left) == 3 and all(one["unmarked"] and one["first listed"] >= 10 for one in left) else "NOT FOUND")
    note("SHORTCUTS", items=browser.look("shortcuts"))


def one_place(browser, setup, turn, worked):
    second = browser.new(other=bool(turn % 2), counts=True)
    own = browser.new(counts=True, next=browser.url(second), **({"frame": browser.url(second)} if setup == "frame" else {}))
    browser.open("--new-window", browser.url(own))
    browser.titled(own, 4)
    browser.wait(lambda: any(mark(page["address"]) == own for page in browser.look("look").get("pages", [])), 6)
    look, told, began = browser.look("look"), None, time.time()
    if "place" in look and setup in ("side by side", "side panel"):
        x, y = look["place"][0] + look["place"][2] // 3, look["place"][1] + look["place"][3] * 2 // 3
        for _ in range(REPEATS + 1):
            told = browser.hands(f"menu {x} {y} {'side ?bar|side ?panel|side ?pane' if setup == 'side panel' else 'split'}")
            if told.get("error") != "no menu":
                break
            browser.hands("key 53")
            time.sleep(0.5)
    elif setup == "tools":
        browser.hands("key 34 cmd option")
    if setup not in ("tools", "left out") and not (told and "error" in told):
        browser.wait(lambda: bool(shown[second]), 8 if turn < 3 or worked else 2)
    known = {mark(page["address"]) for page in look.get("pages", [])} - {None} if setup != "left out" else set()
    looks, extra, unanswered, tools, tools_seen, own_seen, words, fit, odd = [], set(), 0, None, 0, 0, collections.Counter(), collections.Counter(), []
    since = time.time()
    while time.time() - since < 3 or len(looks) < 15:
        at = time.time()
        look = browser.look("look")
        own_seen += any(mark(page["address"]) == own for page in look.get("pages", []))
        pages = [[page["address"], page["inside"]] for page in look.get("pages", []) if setup != "left out" or mark(page["address"]) != own]
        extra |= {re.sub(r"[?#].*", "", address or "none")[:80] for address, _ in pages if mark(address) is None}
        for page in look.get("pages", []):
            words[fitting(page)] += 1
            fit[mark(page["address"])] += fitting(page) == "fits"
            if fitting(page) == "other words" and len(odd) < 4:
                odd.append({"ms": round(1000 * (at - since)), **page})
        sign = "error" in look or look.get("cut") or any(not address for address, _ in pages)
        unanswered = max(unanswered, look.get("unanswered", 0))
        if any((address or "").startswith("devtools") for address, _ in pages):
            tools, tools_seen = tools or at, tools_seen + 1
        elif tools and not sign:
            extra.add("tools went away")
        looks.append((at, time.time(), bool(sign), pages))
        time.sleep(max(0, 0.1 - (time.time() - at)))
    time.sleep(0.6)
    wanted = (own,) if setup in ("tools", "left out") else (own, second)
    seen, missing, sure, lost = compared(looks, {number: list(shown[number]) for number in wanted}, since, known)
    late, first_look = listing(looks, second, shown[second][0] if second in wanted and shown[second] else None)
    span, away = lasted(seen, ("missing",)), "tools went away" in extra
    left = browser.hands("close").get("left")
    if left:
        browser.hands("key 36")
        left = browser.hands("close").get("left")
    return {"ready": sure >= 10 and all(fit[number] >= 10 for number in wanted) and (setup != "tools" or tools_seen >= 10), "told": told if turn < 2 or told and "error" in told else None, "missing": len(missing) + away,
            "unmarked": sum(not one["sign"] for one in missing) + away, "longest": 0 if not span else 99_999 if span[1] is None else span[1],
            "late": late, "first look": first_look, "lost": lost, "words": dict(words), "odd": odd,
            "first": missing[:2], "last": missing[-1:], "others": sorted(extra), "looks": len(looks), "sure": sure, "first listed": own_seen, "unanswered": unanswered, "left": left}


def kinds(browser, languages):
    openings = []
    note("OPENINGS", openings=openings)
    ways = {"new window": ("N", 0, "key 45 cmd"), "new tab": ("T", 0, "key 17 cmd"), "private window": ("N", 1, "key 45 cmd shift")}
    if browser.name == "brave":
        ways["other private window"] = ("N", 2, "key 45 cmd option")
    try:
        for language in languages:
            base = browser.start(language)
            name = browser.hands("named N 0").get("title")
            speaks = bool(name) and (name.casefold() == "new window") == (language == "en")
            tor = browser.hands("named N 2").get("title") if "other private window" in ways else None
            note("LANGUAGE", language=language, name=name, speaks=speaks, other_private_window=tor)
            for asked in (False, True):
                if asked and not browser.ask(base):
                    raise RuntimeError("no page after asking")
                for turn in range(max(2, COUNT // 5)):
                    for kind, way in ways.items():
                        for again in (False, True):
                            one = one_opening(browser, kind, way, turn, asked)
                            browser.hands("close")
                            browser.open("--new-window", browser.url(base))
                            browser.titled(base)
                            if one["came"] or again:
                                break
                            note("DID NOT COME", language=language, window=kind, told=one["told"])
                        openings.append({"language": language, "asked": asked, "kind": kind, "speaks": speaks and (kind != "other private window" or named_tor(tor, one["told"])), "again": again, **one})
            note("MENU", language=language, items=browser.look("shortcuts"))
    finally:
        table = judged_kinds(openings + swapped(openings))
        real, changed = ([row["result"] for key, row in table.items() if f" {name} / new window" in key and "other" not in key] for name in ("private window", "swapped"))
        note("RESULT", part="kinds", table=table, swapped="found" if changed and set(changed) == {"nothing"} and "nothing" not in real else "NOT FOUND")


def named_tor(item, told):
    pressed = (told or {}).get("pressed", item) if isinstance(told, dict) else None
    return bool(item and pressed and re.search(r"(?<![A-Za-zÀ-ɏ])Tor(?![A-Za-zÀ-ɏ])", item) and pressed == item)


def swapped(openings):
    made = []
    for one in openings:
        if one["kind"] == "private window" and one["rows"]:
            usual = next((other["rows"][-1] for other in openings if other["kind"] == "new window" and other["language"] == one["language"] and other["rows"]), None)
            first = not any((other["language"], other["asked"]) == (one["language"], one["asked"]) for other in made)
            made.append({**one, "kind": "swapped", "rows": [*one["rows"][:-1], usual] if first and usual else one["rows"]})
    return made


def one_opening(browser, kind, way, turn, asked):
    key, flags, keys = way
    how = "menu" if turn % 2 else "keys"
    browser.look.send("follow 1.5" + (" names" if asked else ""))
    if browser.look.process.stdout.readline().strip() != "ready":
        return {"how": how, "came": False, "rows": [], "told": "not running"}
    told = browser.hands(f"press {key} {flags}" if how == "menu" else keys)
    one = {"how": how, "told": told, "came": False, "rows": [], **browser.look.answer()}
    if turn < 2 and one["came"]:
        number = browser.new()
        browser.hands("key 37 cmd")
        browser.hands("type " + browser.url(number))
        browser.hands("key 36")
        since, last = time.time(), None
        while time.time() - since < (4 if kind == "other private window" else 8):
            title = browser.look("title").get("title")
            if title != last or not one["rows"]:
                one["rows"].append({"ms": -1, "title": title, "new": True, "kind": "with a page"})
                last = title
            if f"Title {number}" in (title or "") and time.time() - since > 1.5:
                break
            time.sleep(0.02)
        if kind == "other private window":
            one["its page"] = ("loaded", number) in events
        else:
            one["page"] = ("loaded", number) in events and f"Title {number}" in (last or "")
    return one


PARTS = {
    "order-1": lambda browser: order(browser, ("link", "typed")),
    "order-2": lambda browser: order(browser, ("back",)),
    "order-3": lambda browser: order(browser, ("held", "inside")),
    "places": lambda browser: places(browser, ("left out", "side by side", "side panel", "tools", "frame")),
    "kinds-1": lambda browser: kinds(browser, LANGUAGES[:2]),
    "kinds-2": lambda browser: kinds(browser, LANGUAGES[2:]),
}


def check():
    ran = 0

    def same(found, wanted):
        nonlocal ran
        ran += 1
        if found != wanted:
            sys.exit(f"check {ran}: {found!r} instead of {wanted!r}")

    def one_page(address, words, again=None, title="Title 1001"):
        where = f"http://localhost:1/p/{address}/00"
        return {"inside": False, "address": where, "again": f"http://localhost:1/p/{again}/00" if again else where, "title": title, "words": [f"Heading {n}" for n in words], "cut": False}

    def seen(*pages, title="Title 1001 - Browser", **more):
        return {"at": 0, "title": title, "title again": title, "pages": list(pages), **more}

    new, old, bad = one_page(1002, [1002]), one_page(1001, [1001]), one_page(1002, [1001])
    for look, wanted in ((seen(new), "new"), (seen(old), "old"), (seen(bad), "new address, old words"), (seen(one_page(1002, [1001, 1002])), "new address, old words"),
                         (seen(one_page(1001, [1002])), "old address, new words"), (seen(one_page(1002, [])), "new address, no words"), (seen(one_page(1001, [1001], again=1002)), "moving"),
                         (seen(new, cut=True), "failed"), ({"error": "no window"}, "failed"), (seen(new, bad), "new address, old words"), (seen(new, old), "two pages"),
                         (seen(), "no page"), (seen(unanswered=2), "unanswered"), (seen(new, unanswered=2), "new"), (seen({**old, "address": None, "again": None}), "no address")):
        same(state(look, 1001, 1002), wanted)
    there, before = (f"http://localhost:1/p/{n}/00" for n in (1002, 1001))
    for look, wanted in ((seen(new), "none"), (seen(new, document=there, **{"document again": there}), "fits"), (seen(old, document=there, **{"document again": there}), "new address, old words"),
                         (seen(new, document=before, **{"document again": before}), "old address, new words"), (seen(old, document=before, **{"document again": there}), "moving"),
                         (seen(new, document="x", **{"document again": "x"}), "no address"), (seen(document=there, **{"document again": there}), "no words"), ({"error": "no window"}, "failed")):
        same(windowed(look, 1001, 1002), wanted)
    same(titles(seen(new), 1001, 1002), {"page": "new address, old title", "window": "new address, old title"})
    same(titles(seen(old), 1001, 1002), {"page": "fits", "window": "fits"})
    same(titles({**seen(old), "title again": "x"}, 1001, 1002), {})
    same(lasted([(0, 0.01, "old"), (0.1, 0.11, "x"), (0.2, 0.21, "x"), (0.3, 0.31, "new")], ("x",)), [100, 310])
    same(lasted([(0, 0.01, "old")], ("x",)), None)

    move = {"began": True, "why again": "no answer", "way": "link", "wait": 0, "other": True, "complete": True, "wrong": None, "late": None, "gap": 120, "disturbed": [0, 0], "memory": False, "states": {"new": 9}, "titles": {}, "window address": {"fits": 9}, "window wrong": None}

    def moves(last, count=30, **all_of_them):
        return next(iter(judged_moves([{**move, **all_of_them}] * (count - 1) + [{**move, **all_of_them, **last}]).values()))["result"]

    for last, more, wanted in (({}, {}, "together"), ({}, {"count": 29}, "unclear"), ({"complete": False}, {}, "unclear"), ({"wrong": [0, 200]}, {}, "differs"), ({"gap": 900}, {}, "unclear"), ({"window wrong": [0, 90]}, {}, "differs"), ({"window wrong": [0, 90]}, {"way": "inside"}, "differs"), ({"window address": {"no address": 1}}, {}, "unclear"),
                               ({"states": {"two pages": 1}}, {}, "unclear"), ({"states": {"no address": 1}}, {}, "unclear"), ({"states": {"unanswered": 1}}, {}, "unclear"),
                               ({"wrong": [0, 500]}, {"way": "inside"}, "together"), ({"late": [1, 90]}, {"way": "inside"}, "differs"), ({"states": {"old address, new words": 1}}, {"way": "inside"}, "differs")):
        same(moves(last, **more), wanted)

    for last, wanted in (({}, None), ({"gap": 400}, "no answer"), ({"gap": 1001}, None), ({"states": {"failed": 1}}, "no answer"), ({"states": {"unanswered": 1}}, "no answer"), ({"states": {"failed": 1, "two pages": 1}}, None),
                         ({"states": {"no address": 1}}, None), ({"states": {"failed": 1}, "wrong": [0, 90]}, None), ({"complete": False, "states": {"old": 9}, "began": False}, "never began"), ({"complete": False}, None), ({"window address": {"no address": 1}, "gap": 400}, None)):
        same(why_again({**move, **last}), wanted)
    same(disturbances([(0, 0, "old"), (0.1, 0, "old"), (0.2, 0, "failed"), (0.3, 0, "new"), (0.8, 0, "new"), (0.9, 0, "new"), (2, 0, "failed"), (2.1, 0, "new")]), [4, 3])
    same(disturbances([(0, 0, "failed"), (1, 0, "old"), (1.1, 0, "new"), (1.2, 0, "new")]), [2, 0])
    for more, wanted in (([], "together"), ([move] * 10, "together"), ([move] * 11, "unclear"), ([{**move, "gap": 1001}], "unclear"), ([{**move, "way": "typed"}] * 20, "together")):
        same(judged_moves([move] * 30, more)["link 0"]["result"], wanted)
    for last, wanted in (({}, (True, False)), ({"gap": 400}, (False, False)), ({"wrong": [0, 90], "gap": 400}, (False, True)), ({"way": "inside", "wrong": [0, 90]}, (True, False)), ({"way": "inside", "late": [1, 90]}, (True, True))):
        same((clean({**move, **last}), apart({**move, **last})), wanted)
    same(judged_moves([{**move, "window address": {"none": 9}}] * 30)["link 0"]["window address"], "never given")
    answers = []

    def signature(*codes):
        nonlocal answers
        answers = [(code, "x: resource fork, Finder information, or similar detritus not allowed" if code else "") for code in codes]
        return signed("A", "B", "T")[0]

    real = globals()["run"]
    globals()["run"] = lambda *command, **_: (0, "") if "xattr" in command[0] else answers.pop(0)
    for codes, wanted in (((0, 0, 0), True), ((1, 1, 0, 0, 0), True), ((1, 1, 1, 0, 0), False), ((0, 1, 0), False), ((0, 0, 1), False)):
        same(signature(*codes), wanted)
        same(answers, [])
    globals()["run"] = real
    place = {"setup": "frame", "ready": True, "told": None, "missing": 0, "unmarked": 0, "longest": 0, "late": 0, "first look": 0, "lost": {"seen": 0, "shown": 0, "unsure": 0}, "words": {"fits": 30}, "unanswered": 0, "again": 0}
    for last, count, wanted in (({}, 30, "listed"), ({}, 29, "unclear"), ({"ready": False}, 30, "unclear"), ({"again": 2}, 30, "listed"), ({"again": 11}, 30, "unclear"), ({"missing": 2, "unmarked": 1}, 30, "not listed"), ({"missing": 2}, 30, "shown as missing"),
                               ({"words": {"fits": 30, "other words": 1}, "missing": 2}, 30, "other words"), ({"lost": {"seen": 1, "shown": 0, "unsure": 0}, "missing": 1, "unmarked": 1}, 30, "missing again"), ({"lost": {"seen": 0, "shown": 1, "unsure": 1}}, 30, "listed")):
        same(judged_places([place] * (count - 1) + [{**place, **last}])["frame"]["result"], wanted)
    broken = compared([(1.0 + n / 10, 1.05 + n / 10, True, []) for n in range(20)], {1001: [n / 10 for n in range(60)]}, 1)
    same((len(broken[1]), broken[2]), (20, 0))
    same(judged_places([{**place, "ready": False, "told": {"error": "no such item"}}] * 30)["frame"]["result"], "not offered")
    where = "http://localhost:1/p/{}/00".format
    looks = [(1.0, 1.05, False, [[where(1001), False]]), (1.2, 1.25, False, [[where(1001), False], [where(1002), False]])]
    for pings, wanted in (([0.9, 1.1, 1.3], (["missing", "all"], 2)), ([1.1, 1.3], (["unknown", "all"], 1)), ([], (["unknown", "unknown"], 0))):
        found = compared(looks, {1001: [0.9, 1.1, 1.3], 1002: pings}, 1)
        same(([row[2] for row in found[0]], found[2]), wanted)
    away = [(1.0, 1.05, False, [[where(1001), False], [where(1002), False]]), (1.2, 1.25, False, [[where(1001), False]]), (1.4, 1.45, True, [])]
    steady = [0.9, 1.1, 1.3, 1.5]
    for rows, pings, known, wanted in ((away, steady, (), {"seen": 1, "shown": 2, "unsure": 0}), (away, [0.9], (), {"seen": 0, "shown": 2, "unsure": 1}), (looks, steady, (), {"seen": 0, "shown": 0, "unsure": 0}), (looks, steady, (1002,), {"seen": 1, "shown": 0, "unsure": 0})):
        same(compared(rows, {1001: steady, 1002: pings}, 1, known)[3], wanted)
    for rows, number, drawn, wanted in ((looks, 1002, 0.9, (350, 100)), (looks, 1001, 0.9, (0, 100)), (looks, 1003, 0.9, (99_999, 100)), (looks, 1002, None, (0, 0)), (looks, 1001, 1.1, (0, 0)), (looks, 1002, 1.9, (0, 0))):
        same(listing(rows, number, drawn), wanted)
    for one, wanted in ((new, "fits"), (bad, "other words"), (one_page(1002, [1001, 1002]), "other words"), (one_page(1002, []), "no words"), (one_page(1001, [1002], again=1002), "moving"), (one_page(1001, [1003], again=1002), "other words"),
                        ({**new, "address": None, "again": None}, "no address"), ({**new, "address": "x://y", "again": "x://y"}, "other words"), ({**new, "address": "devtools://x", "again": "devtools://x"}, "inside the tools"), ({**bad, "cut": True}, "other words")):
        same(fitting(one), wanted)

    def opening(kind, *names, asked=False, **more):
        return {"language": "en", "asked": asked, "kind": kind, "came": True, "speaks": True, "rows": [{"title": name} for name in names], **more}

    plain, marked = opening("new window", "New Tab - Browser"), opening("private window", "New Tab - Browser (Private)")
    same(judged_kinds([plain, marked] * 6 + [opening("private window", "New Tab - Browser")])["en before private window / new window"]["result"], "nothing")
    same(judged_kinds([plain, marked] * 4 + [plain, {**marked, "again": True}] * 2)["en before private window / new window"]["result"], "unclear")
    after = [{**plain, "asked": True}, opening("private window", "New Tab - Browser (Other)", asked=True)]
    for found, wanted in (([plain, marked], "always"), ([plain, opening("private window", "New Tab - Browser", "New Tab - Browser (Private)")], "nothing"),
                          ([plain, opening("private window", None, "New Tab - Browser (Private)")], "only without a title"), ([{**plain, "came": False}, marked], "unclear"),
                          ([{**plain, "rows": []}, marked], "unclear"), ([plain, {**marked, "page": False}], "unclear"), ([plain, {**marked, "speaks": False}], "unclear")):
        same(judged_kinds(found * 6)["en before private window / new window"]["result"], wanted)
    same(judged_kinds([plain, marked])["en before private window / new window"]["result"], "unclear")
    same(judged_kinds(([plain, marked] + after) * 6)["en after private window / new window"]["result"], "changed by asking")
    same(judged_kinds([plain, marked] * 6 + swapped([plain, marked] * 6))["en before swapped / new window"]["result"], "nothing")
    for item, told, wanted in (("New Window with Tor", {}, True), ("New Window with Tor", {"pressed": "New Window with Tor"}, True), ("New Window with Tor", {"pressed": "New Window"}, False), ("New Window", {}, False), (None, {}, False), ("New Window with Tor", {"error": "x"}, True), ("New Window with Tor", "not running", False), ("Torを使う新しいウィンドウ", {}, True), ("New Window (Tor)", {}, True), ("Tormenta", {}, False), ("Editor", {}, False)):
        same(named_tor(item, told), wanted)
    made = page(1001, {"inside": 1002, "wait": 5, "counts": True})
    same("Heading 1001" in made and "/p/1002/00" in made, True)
    print(f"CHECKS: {ran} ran, 0 failed")


def seal(work, out):
    words = "\n".join(json.dumps(one, ensure_ascii=False) for one in sorted(notes, key=lambda one: one["kind"] in ("MOVES", "DISTURBED", "ROUNDS", "OPENINGS", "SHORTCUTS", "MENU"))).encode()[:SIZE]
    (work / "result.txt").write_bytes(words + b"\n" * (SIZE - len(words)))
    out.mkdir(parents=True, exist_ok=True)
    return run("/usr/bin/openssl", "smime", "-encrypt", "-binary", "-aes256", "-outform", "DER", "-in", work / "result.txt", "-out", out / "result.sealed", here / "lock.pem")[0] == 0


def main(name, part, work, out):
    if os.environ.get("CLOUD_JOB") != "1" or run("/usr/sbin/sysctl", "-n", "kern.hv_vmm_present")[1] != "1":
        sys.exit("Only for cloud Macs. Nothing was opened.")
    work, out, ended = pathlib.Path(work).resolve(), pathlib.Path(out), False

    def too_long(*_):
        raise TimeoutError("over the time limit")

    signal.signal(signal.SIGALRM, too_long)
    signal.alarm(LIMIT)
    browser = None
    try:
        note("ACCESS", allowed=run(work / "window", "access")[1], macos=run("/usr/bin/sw_vers", "-productVersion")[1], part=part)
        if notes[-1]["allowed"] != "true":
            raise RuntimeError("no access to other windows")
        server = Server(("127.0.0.1", 0), Pages)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        browser = Browser(name, work)
        browser.port = server.server_address[1]
        PARTS[part](browser)
        ended = True
    except BaseException:
        note("STOPPED", words=traceback.format_exc()[-3000:])
    signal.alarm(0)
    if browser:
        browser.quit()
    sealed = seal(work, out)
    print("DONE" if sealed and ended else "NOT COMPLETE", flush=True)
    sys.exit(0 if sealed and ended else 1)


if __name__ == "__main__":
    if sys.argv[1:] == ["check"]:
        check()
    elif len(sys.argv) == 6 and sys.argv[1] == "run":
        main(*sys.argv[2:])
    else:
        sys.exit("check | run BROWSER PART WORK OUT")
