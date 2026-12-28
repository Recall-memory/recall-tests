#!/usr/bin/python3
"""Speaks made-up remarks over made-up pages and writes down what comes back: the words, the screen text and the pictures.
Only for a throwaway cloud Mac. Usage: remarks.py ZIP REMARKS.json 1|2 off|on words|pictures"""
import html, http.server, json, os, pathlib, plistlib, queue, re, shutil, subprocess, sys, threading, time

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "BothDisplays"))
import run as kit
import speech

SPEC = pathlib.Path(sys.argv[2]).resolve()
MONITORS, SAMPLING, PICTURES = int(sys.argv[3]), sys.argv[4], sys.argv[5] == "pictures"
PLAN = json.loads(SPEC.read_text())
PAGES = {page["id"]: page for page in PLAN["pages"]}
OUT = pathlib.Path(os.environ["RUNNER_TEMP"]) / "remarks"
BOARD = kit.WORK / "board"
SHAPE = {"heard": "said", "real": "real", "main-display": "main", "second-display": "second"}
watchers = []
problems, noted = [], threading.Lock()


def trouble(where, error):
    line = f"{where}: {type(error).__name__} {error}"[:400]
    with noted:
        problems.append(line)
    kit.say("  TROUBLE", line)


def utc(moment):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(moment))


def local(moment):
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(moment))


def unix(text):
    return kit.seconds(text)


class Talker:
    def __init__(self, name, *command, env=None):
        self.errors = open(kit.WORK / f"{name}.log", "w")
        self.child = subprocess.Popen([str(word) for word in command], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.errors, text=True, env=env)
        kit.children.append(self.child)
        self.lines, self.lock = queue.Queue(), threading.Lock()
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.child.stdout:
            self.lines.put(line.strip())
        self.lines.put(None)

    def next(self, limit):
        line = self.lines.get(timeout=limit)
        if line is None:
            raise EOFError("the program ended")
        return line

    def ask(self, words, limit=15):
        with self.lock:
            while not self.lines.empty():
                self.lines.get_nowait()
            self.child.stdin.write(words + "\n")
            self.child.stdin.flush()
            return self.next(limit)


class Memory:
    def __init__(self, env):
        self.env, self.number, self.talker = env, 0, None

    def connect(self):
        self.talker = Talker(f"mcp-{time.time():.0f}", kit.APP / "recall", "mcp", env=self.env)
        self.send("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "remarks", "version": "1"}})
        self.talker.child.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        self.talker.child.stdin.flush()

    def send(self, method, params):
        self.number += 1
        reply = json.loads(self.talker.ask(json.dumps({"jsonrpc": "2.0", "id": self.number, "method": method, "params": params}), 40))
        if reply.get("id") != self.number or "result" not in reply:
            raise ValueError(json.dumps(reply)[:300])
        return reply["result"]

    def call(self, tool, **arguments):
        try:
            if self.talker is None:
                self.connect()
            result = self.send("tools/call", {"name": tool, "arguments": arguments})
        except (EOFError, OSError, queue.Empty, ValueError):
            if self.talker:
                kit.end(self.talker.child)
            self.talker = None
            raise
        text = "".join(part.get("text", "") for part in result.get("content", []))
        if result.get("isError"):
            raise ValueError(text[:300])
        return json.loads(text)


class Stage:
    def __init__(self, displays):
        self.displays, self.shown, self.boards, self.log = displays, {}, {}, []
        self.mouse = Talker("mouse", BOARD, "mouse")
        self.place, self.turn = (900.0, 60.0), 0
        wanted = [self.key(remark) for remark in PLAN["remarks"]]
        wanted += [self.key(remark, remark["click"]["page_before"]) for remark in PLAN["remarks"] if remark.get("click")]
        for key in wanted:
            if key not in self.boards:
                app = kit.WORK / ("board-a.app" if len(self.boards) % 2 == 0 else "board-b.app") / "Contents/MacOS/Board"
                self.boards[key] = Talker(f"board-{key[0]}", app, "board", SPEC, key[0], key[1])
                if self.boards[key].next(30) != "READY":
                    raise RuntimeError(f"page {key[0]} didn't start")

    def key(self, remark, page=None):
        return page or remark["page"], self.displays.get(remark["display"], self.displays["main"])

    def tell(self, key, words):
        said = self.boards[key].ask(words)
        self.log.append((time.time(), key[0], words, said))
        return said

    def show(self, remark, page=None):
        key = self.key(remark, page)
        before = self.shown.get(key[1])
        if before == key:
            return
        said = self.tell(key, "show")
        remark["page_shown"] = float(said.split()[1])
        self.shown[key[1]] = key
        if before:
            self.tell(before, "hide")
        for _ in range(5):
            if self.tell(key, "front").endswith(" 1"):
                remark["page_in_front"] = time.time()
                return
            time.sleep(0.1)
        x, y = self.tell(key, "corner").split()[1:]
        self.mouse.ask(f"click {x} {y}")
        time.sleep(0.2)
        remark["page_in_front"] = time.time() if self.tell(key, "front").endswith(" 1") else None

    def point(self, remark):
        if not remark.get("point"):
            self.place = (24.0, 500.0)
        else:
            key = self.shown.get(self.key(remark)[1], self.key(remark))
            x, y = self.tell(key, f"where {remark['point']}").split()[1:]
            self.place = (float(x), float(y))
            remark["box"] = [float(one) for one in self.tell(key, f"box {remark['point']}").split()[1:]]
        self.nudge()

    def click(self, remark):
        self.point(remark)
        before = time.time()
        self.mouse.ask(f"click {self.place[0]} {self.place[1]}")
        remark["clicked"] = round((before + time.time()) / 2, 3)
        self.show(remark)
        self.log.append((remark["clicked"], self.key(remark)[0], "click", remark["point"]))

    def nudge(self):
        self.turn += 1
        self.mouse.ask(f"move {self.place[0] + self.turn % 3} {self.place[1]}")


def prepare_boards():
    subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-O", str(HERE / "board.swift"), "-o", str(BOARD)], check=True)
    for name in ("a", "b"):
        folder = kit.WORK / f"board-{name}.app/Contents"
        (folder / "MacOS").mkdir(parents=True)
        shutil.copy2(BOARD, folder / "MacOS/Board")
        with open(folder / "Info.plist", "wb") as file:
            plistlib.dump({"CFBundleIdentifier": f"test.example.board{name}", "CFBundleName": f"Board {name.upper()}", "CFBundleExecutable": "Board", "CFBundlePackageType": "APPL"}, file)


def steady(recall):
    recall.quit()
    file = recall.data / "control.json"
    state = json.loads(file.read_text())
    state["visualTrial"] = {**(state.get("visualTrial") or {}), "steadySampling": True}
    part = file.with_suffix(".part")
    part.write_text(json.dumps(state))
    part.chmod(0o600)
    part.replace(file)
    recall.process = kit.spawn(recall.log, kit.APP / "RecallApp", env=recall.env)


def events_of(remark, stage):
    at = remark["at"]
    click = remark.get("click")
    first = click["page_before"] if click else None
    found = [(at - remark.get("shown", 5), "page", lambda: stage.show(remark, first)), (at - min(1.5, remark.get("shown", 5) / 2), "mouse", lambda: stage.point(remark))]
    if click and "after_previous" not in remark:
        found[-1] = (at + click["at"] - 1.5, "mouse", found[-1][2])
        found.append((at + click["at"], "click", lambda: stage.click(remark)))
    small = remark.get("small")
    if small:
        moment, titles = small["first"], small["titles"]
        turn = 0
        while moment <= small["last"]:
            found.append((at + moment, "small", lambda title=titles[turn % len(titles)]: stage.tell(stage.key(remark), f"small {title}")))
            moment, turn = moment + small["every"], turn + 1
        found.append((at + moment, "small", lambda: stage.tell(stage.key(remark), "no small")))
        found.append((at + 4, "window", lambda: stage.tell(stage.key(remark), "open Plant Details")))
    return found


def run_events(zero, stage, over):
    events = sorted(((*event, remark) for remark in PLAN["remarks"] for event in events_of(remark, stage)), key=lambda event: event[0])
    while events and not over.is_set():
        if zero + events[0][0] > time.time():
            time.sleep(min(0.05, max(0.005, zero + events[0][0] - time.time())))
            if time.time() % 3 < 0.05:
                try:
                    stage.nudge()
                except Exception as error:
                    trouble("mouse", error)
            continue
        moment, what, act, remark = events.pop(0)
        try:
            act()
        except Exception as error:
            trouble(f"{what} at {moment}", error)
            remark.setdefault("failed_parts", []).append(what)


def click_beside(stage, remark, start):
    def act():
        try:
            stage.click(remark)
        except Exception as error:
            trouble(f"click {remark['id']}", error)
            remark.setdefault("failed_parts", []).append("click")

    timer = threading.Timer(max(0, start + remark["click"]["at"] - time.time()), act)
    timer.daemon = True
    timer.start()


def speak(zero, stage, said_all):
    ended = None
    for remark in PLAN["remarks"]:
        try:
            if "after_previous" in remark:
                if remark.get("click") and ended:
                    click_beside(stage, remark, ended + remark["after_previous"])
                remark["began"], ended = speech.play(remark)
            else:
                start = zero + remark["at"]
                time.sleep(max(0, start - speech.lead(remark) - 0.7 - time.time()))
                remark["began"], ended = speech.play(remark, at=start)
            remark["ended"] = ended
            kit.say(f"  SPOKEN {remark['id']} {remark['kind']} at {remark['began'] - zero:.1f} s for {ended - remark['began']:.1f} s")
        except Exception as error:
            remark["failed"] = f"{type(error).__name__} {error}"
            trouble(f"speech {remark['id']}", error)
    said_all.set()


def talk_on(env, talk, said_all, over):
    try:
        said_all.wait()
        ended = [remark["ended"] for remark in PLAN["remarks"] if "ended" in remark]
        start = max(max(ended, default=0) + talk["starts"], time.time() + speech.lead(talk) + 0.7)
        time.sleep(max(0, start - speech.lead(talk) - 0.7 - time.time()))
        voice = threading.Thread(target=say_it_all, args=(talk, start), daemon=True)
        voice.start()
        memory, last = Memory(env), None
        while not over.is_set() and time.time() < talk.get("end", start + 200) + 62 and "failed" not in talk:
            began = time.time()
            if began >= start:
                try:
                    page = memory.call("get_transcript", since=utc(start - 2), limit=200)
                    talk["asked"] = talk.get("asked", 0) + 1
                    if page["entries"] != last:
                        last = page["entries"]
                        talk.setdefault("transcript", []).append({"at": time.time(), "answer": page})
                except Exception as error:
                    trouble("talk", error)
            time.sleep(max(0.05, began + 1 - time.time()))
        voice.join(5)
        talk["whole"] = "end" in talk and speech.was_whole(talk)
    except Exception as error:
        talk["failed"] = f"{type(error).__name__} {error}"
        trouble("talk", error)


def say_it_all(talk, start):
    try:
        talk["start"], talk["end"] = speech.play(talk, at=start)
        kit.say(f"  TALKED for {talk['end'] - talk['start']:.1f} s")
    except Exception as error:
        talk["failed"] = f"{type(error).__name__} {error}"
        trouble("talk", error)


def newest_words(talk):
    ages = {}
    for after in talk["ask_after_end"]:
        ends = [unix(entry.get("endedAt") or entry["startedAt"]) for one in talk.get("transcript", []) if one["at"] <= talk["end"] + after for entry in one["answer"]["entries"] if talk["start"] - 2 <= unix(entry["startedAt"]) <= talk["end"] + 1]
        ages[after] = round(max(0, talk["end"] - max(ends)), 1) if ends else None
    return ages


def heard_hello(memory, recall):
    began = time.time()
    while "Audio: mic recording" not in str(recall.state().get("sources")) and time.time() - began < 180:
        time.sleep(1)
    kit.say("  SOUND", recall.state().get("sources"), f"after {time.time() - began:.0f} s")
    for _ in range(4):
        start, end = speech.play({"id": "hello"})
        while time.time() - end < 45:
            try:
                page = memory.call("get_transcript", since=utc(start - 5), limit=50)
                text = " ".join(entry["text"] for entry in page["entries"])
                if len(speech.heard_words(text, ["morning", "test", "microphone"])) >= 2:
                    kit.say(f"  HELLO heard {time.time() - end:.1f} s after its end: {text[:160]!r}")
                    return
            except Exception as error:
                trouble("hello", error)
            time.sleep(1)
    raise RuntimeError("the test sentence never arrived, so nothing after it would count")


def place_change(passed):
    remarks, change = PLAN["remarks"], 300 - passed
    last = next((remark for remark in remarks if remark["kind"] == "change"), None)
    if not last:
        return
    while change < 140:
        change += 300
    last["at"] = round(change - 1, 1)
    before = [remark for remark in remarks if remark is not last]
    later = [remark for remark in before if remark["at"] > last["at"] - 22]
    if later and "after_previous" in later[0]:
        later.insert(0, before[before.index(later[0]) - 1])
    if later:
        move = last["at"] + 25 - later[0]["at"]
        for remark in later:
            remark["at"] = round(remark["at"] + move, 1)
    remarks.sort(key=lambda remark: remark["at"])
    kit.say("PLAN", [(remark["id"], remark["at"]) for remark in remarks])


def saved_pictures(recall, displays, since):
    found = {}
    if not recall.serve():
        raise RuntimeError("the list of pictures didn't open")
    try:
        for name, number in displays.items():
            times, begin = [], since
            while begin < time.time():
                times += [at for at, _ in recall.pictures(number, begin, begin + 120)]
                begin += 120
            found[name] = sorted(set(times))
    finally:
        kit.end(recall.server)
    return found


def plain(text):
    return " " + " ".join(re.findall(r"[a-z0-9']+", text.lower().replace("-", " "))) + " "


def words_found(remark, text):
    rest, found = plain(text), []
    for wanted in remark["important"]:
        places = [(rest.find(plain(way)), way) for way in wanted.split("|")]
        places = [(place, way) for place, way in places if place >= 0]
        if places:
            place, way = min(places)
            found.append(wanted)
            rest = rest[place + len(plain(way)) - 1:]
    return found


def note(remark, kind, answer, value, mark=None):
    seen, mark = remark.setdefault(kind, []), value if mark is None else mark
    if not seen or seen[-1]["mark"] != mark:
        seen.append({"at": time.time(), "after": round(time.time() - remark["ended"], 1), "value": value, "mark": mark, "answer": answer})


def fetch_words(memory, remark):
    page = memory.call("get_transcript", since=utc(remark["began"] - 15), limit=200)
    spans = sorted((unix(entry["startedAt"]), unix(entry.get("endedAt") or entry["startedAt"]), entry["text"]) for entry in page["entries"])
    spans = [span for span in spans if span[0] <= remark["ended"] + 5 and span[1] >= remark["began"] - 2]
    text = " ".join(span[2] for span in spans)
    note(remark, "words", page, text, [list(span) for span in spans])
    own = [span for span in spans if span[0] >= remark["began"] - 2] or spans
    own = [span[0] for span in own if any(plain(way) in plain(span[2]) for wanted in remark["important"] for way in wanted.split("|"))]
    if own:
        remark["said_at"] = own[0]
    if len(words_found(remark, text)) == len(remark["important"]) and "words_after" not in remark:
        remark["words_after"] = round(time.time() - remark["ended"], 1)


def fetch_screen(memory, remark):
    page = memory.call("get_timeline", since=utc(remark["began"] - 80), until=utc(remark["ended"] + 6), limit=200)
    best = []
    before = [unix(entry["startedAt"]) for entry in page["entries"] if entry["kind"] == "screen" and unix(entry["startedAt"]) <= remark["began"]]
    earliest = min(remark["began"] - 5.5, max(before, default=remark["began"]))
    for entry in page["entries"]:
        if entry["kind"] != "screen":
            continue
        if not earliest <= unix(entry["startedAt"]) <= remark["began"] + 5:
            continue
        text = plain(" ".join([entry.get("windowTitle") or "", entry["text"]]))
        found = [wanted for wanted in remark["screen"] if plain(wanted) in text]
        best = max(best, found, key=len)
    note(remark, "screen_text", page, best)
    if len(best) == len(remark["screen"]) and "screen_after" not in remark:
        remark["screen_after"] = round(time.time() - remark["ended"], 1)


def fetch_picture(recall, remark, moment, name, display=None):
    file = OUT / f"remark-{remark['id']}-{name}.png"
    command = [kit.APP / "recall", "frame", "--at", local(moment), "--out", file]
    if display:
        command += ["--display", display]
    code, said = kit.run(*command, env=recall.env, limit=60)
    entry = {"at": time.time(), "asked": int(moment), "display": "unknown", "pointer": None, "file": file.name}
    remark.setdefault("frames_asked", {}).setdefault(SHAPE[name], []).append(entry)
    saved = re.search(r"Saved the frame from ([0-9-]+ [0-9:]+)", said)
    if code != 0 or not saved:
        entry["error"] = said[:300]
        note(remark, f"picture_{name}", said[:300], "no picture")
        return False
    taken = time.mktime(time.strptime(saved[1], "%Y-%m-%d %H:%M:%S"))
    pages = [int(word) for word in kit.run(BOARD, "look", file)[1].split()[1:] if word.isdigit()]
    shown = remark["page"] if remark["page"] in pages else next(iter(pages), None)
    size = re.search(r"pixelWidth: (\d+)", kit.run("/usr/bin/sips", "-g", "pixelWidth", file)[1])
    if size:
        remark["picture_width"] = int(size[1])
    entry.update(taken=taken, page=shown, pages=pages, display=home(shown))
    value = {"taken": round(taken - remark["began"], 1), "pages": pages, "right_page": remark["page"] in pages}
    note(remark, f"picture_{name}", said[:300], value)
    good = value["right_page"] and abs(taken - remark["began"]) <= 3
    if good and f"{name}_after" not in remark:
        remark[f"{name}_after"] = round(time.time() - remark["ended"], 1)
    return good


def home(page):
    places = {remark["display"] if MONITORS == 2 else "main" for remark in PLAN["remarks"] if page in (remark["page"], (remark.get("click") or {}).get("page_before"))}
    return places.pop() if len(places) == 1 else "unknown"


def due(remark, kind, every, limit):
    now, ended = time.time(), remark.get("ended")
    if not ended or now - ended > limit or now - remark.get(f"asked_{kind}", 0) < every:
        return False
    remark[f"asked_{kind}"] = now
    return True


def watch(memory, recall, over):
    while not over.is_set():
        for remark in PLAN["remarks"]:
            try:
                if "words_after" not in remark and due(remark, "words", 1, 180):
                    fetch_words(memory, remark)
                if "screen_after" not in remark and due(remark, "screen", 4, 180):
                    fetch_screen(memory, remark)
            except Exception as error:
                trouble(f"asking about {remark['id']}", error)
        time.sleep(0.2)


def watch_pictures(recall, over):
    while not over.is_set():
        for remark in PLAN["remarks"]:
            age = time.time() - remark.get("ended", time.time())
            if "heard_after" in remark or not due(remark, "picture", 5 if age < 30 else 15, 400):
                continue
            try:
                fetch_picture(recall, remark, remark.get("said_at", remark["began"]), "heard" if "said_at" in remark else "real")
            except Exception as error:
                trouble(f"picture {remark['id']}", error)
        time.sleep(0.5)


def is_done(remark):
    if "failed" in remark:
        return True
    if "ended" not in remark:
        return False
    age = time.time() - remark["ended"]
    told = age > 180 or ("words_after" in remark and "screen_after" in remark)
    return told and (not PICTURES or age > 370 or "heard_after" in remark)


def reasons(begin, end):
    predicate = 'subsystem == "io.github.harsha0912.recall" AND category == "visual"'
    text = kit.run("/usr/bin/log", "show", "--style", "compact", "--start", local(begin), "--end", local(end + 1), "--predicate", predicate, limit=120)[1]
    counts = {"released": sum(int(count) for count in re.findall(r"(\d+) released", text))}
    for dropped in re.findall(r"dropped \(([^)]*)\)", text):
        for count, why in re.findall(r"(\d+) ([^,]+)", dropped):
            counts[why.strip()] = counts.get(why.strip(), 0) + int(count)
    return counts


def last_look(memory, recall, displays, stage):
    for remark in PLAN["remarks"]:
        if "ended" not in remark:
            continue
        for what, act in (("words", lambda: fetch_words(memory, remark)), ("screen", lambda: fetch_screen(memory, remark)), ("log", lambda: remark.update(frames=reasons(remark["began"] - 3, remark["ended"] + 3)))):
            try:
                act()
            except Exception as error:
                trouble(f"last {what} {remark['id']}", error)
        if not PICTURES:
            continue
        asks = [("heard", remark.get("said_at", remark["began"]), None), ("real", remark["began"], None)]
        asks += [(f"{name}-display", remark["began"], number) for name, number in displays.items()] if len(displays) > 1 else []
        for name, moment, number in asks:
            try:
                fetch_picture(recall, remark, moment, name, number)
            except Exception as error:
                trouble(f"last picture {remark['id']}", error)


def report(zero):
    kit.say("REMARKS with steady sampling", SAMPLING, "monitors", MONITORS)
    for remark in PLAN["remarks"]:
        title = f"  {remark['id']} {remark['kind']}:"
        if "ended" not in remark:
            kit.say(title, "NOT SPOKEN", remark.get("failed", ""))
            continue
        text = remark["words"][-1]["value"] if remark.get("words") else ""
        found = words_found(remark, text)
        off = f"{remark['said_at'] - remark['began']:+.1f} s" if "said_at" in remark else "none"
        kit.say(title, f"words {len(found)} of {len(remark['important'])}, all after {remark.get('words_after', 'never')} s, Recall's start {off}, heard: {text[:160]!r}")
        screen = remark["screen_text"][-1]["value"] if remark.get("screen_text") else []
        kit.say("     ", f"screen {len(screen)} of {len(remark['screen'])}, all after {remark.get('screen_after', 'never')} s; frames {remark.get('frames')}")
        if PICTURES:
            for kind in sorted(key for key in remark if key.startswith("picture_")):
                kit.say("     ", kind, remark[kind][-1]["value"], "good after", remark.get(kind.removeprefix("picture_") + "_after", "never"))


def in_pixels(remark):
    if "box" not in remark or "picture_width" not in remark:
        return {}
    x, y, width, height, left, top, whole = remark["box"]
    scale = remark["picture_width"] / whole
    return {"button_box": [round(one * scale, 1) for one in (x, y, width, height)], "pointer_at": [round((x + width / 2) * scale, 1), round((y + height / 2) * scale, 1)]}


def shaped(name, pictures, dropped, talk):
    remarks = []
    for remark in PLAN["remarks"]:
        failed = remark.get("failed") or ("not spoken" if "ended" not in remark else None)
        if not failed and not remark.get("whole"):
            failed = "the test lost a part of the sound"
        if {"page", "click"} & set(remark.get("failed_parts", [])):
            failed = "the page or the click didn't come"
        remarks.append({
            "id": remark["id"], "start": remark.get("began", 0), "end": remark.get("ended", 0), "test_failed": failed,
            "transcript": [{"at": one["at"], "answer": one["answer"]} for one in remark.get("words", [])],
            "timeline": [{"at": one["at"], "answer": one["answer"]} for one in remark.get("screen_text", [])],
            "frames": remark.get("frames_asked", {}),
            "failed_parts": remark.get("failed_parts", []), "log": remark.get("frames"), "clicked": remark.get("clicked"), **in_pixels(remark),
        })
    more = {}
    if talk and talk.get("whole"):
        more["talk"] = {key: talk[key] for key in ("start", "end", "asked", "transcript") if key in talk}
    elif talk:
        more["talk_failed"] = talk.get("failed") or "the test lost a part of the sound"
    return {**more, "run": name, "steady": SAMPLING == "on", "macos": kit.answer_of("/usr/bin/sw_vers", "-productVersion"), "monitors": MONITORS, "voice": speech.state.get("voice"), "remarks": remarks, "pictures": pictures, "dropped": dropped}


def pieces(recall, zero):
    found = []
    for file in recall.data.rglob("*"):
        try:
            if file.is_file() and file.stat().st_size > 20000:
                found.append((round(file.stat().st_birthtime - zero, 1), file.suffix, file.stat().st_size))
        except OSError:
            continue
    return sorted(found)


def keep_logs(began):
    hidden = kit.WORK / "hidden"
    reports = hidden / "reports"
    reports.mkdir(parents=True, exist_ok=True)
    try:
        time.sleep(5)
        for folder in (pathlib.Path.home() / "Library/Logs/DiagnosticReports", pathlib.Path("/Library/Logs/DiagnosticReports")):
            for file in folder.glob("*") if folder.is_dir() else ():
                try:
                    if "recall" in file.name.lower() and file.is_file() and file.stat().st_mtime >= began:
                        shutil.copy2(file, reports / file.name)
                except OSError:
                    kit.say("  A REPORT COULDN'T BE COPIED")
        kit.say("REPORTS WITH RECALL IN THE NAME", len(list(reports.iterdir())))
        if (kit.WORK / "remarks/app.log").exists():
            shutil.copy2(kit.WORK / "remarks/app.log", hidden / "app.log")
        with open(hidden / "recall.log", "w") as out:
            subprocess.run(["/usr/bin/log", "show", "--info", "--style", "compact", "--start", local(began), "--predicate", 'subsystem == "io.github.harsha0912.recall"'], stdout=out, stderr=out, timeout=180)
    except Exception as error:
        kit.say("  LOGS NOT COMPLETE", type(error).__name__)
    seal(hidden)


def start_watcher():
    if os.environ.get("REMARKS_WATCH") != "yes":
        return None
    folder = kit.WORK / "hidden/watch"
    folder.mkdir(parents=True)
    kit.say("WATCHER on, so this run isn't counted with the others")
    return subprocess.Popen(["/bin/bash", str(HERE / "watch-recall.sh"), str(folder), "2100"], env=dict(os.environ, RECALL_CLOUD_JOB="1"), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def stop_watcher(watcher):
    folder = kit.WORK / "hidden/watch"
    (folder / "stop").touch()
    try:
        watcher.wait(90)
    except subprocess.TimeoutExpired:
        kit.end(watcher)
    for line in (folder / "watch.log").read_text().splitlines():
        if line.startswith(("REPORTS", "FREEZES", "WATCH")):
            kit.say(" ", line)


def seal(hidden):
    packed, half = kit.WORK / "hidden.tar", kit.WORK / "hidden.sealed"
    try:
        subprocess.run(["/usr/bin/tar", "-C", str(hidden), "-cf", str(packed), "."], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
        subprocess.run(["/usr/bin/openssl", "smime", "-encrypt", "-binary", "-aes256", "-outform", "DER", "-in", str(packed), "-out", str(half), str(HERE / "lock.pem")], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
        OUT.mkdir(parents=True, exist_ok=True)
        shutil.move(str(half), str(OUT / "logs.sealed"))
        kit.say("SEALED", (OUT / "logs.sealed").stat().st_size)
    except Exception as error:
        kit.say("NOT SEALED, so the logs aren't uploaded:", type(error).__name__)


def beside_the_video(memory, first):
    page = memory.call("get_transcript", since=utc(first), limit=1000)
    (OUT / "transcript.json").write_text(json.dumps(page, indent=1))
    made = {}
    for line in pathlib.Path(speech.state["log"]).read_text().splitlines():
        step = json.loads(line)
        if step.get("step") == "made" and step.get("clip_text"):
            made[step["id"]] = step
    for remark in PLAN["remarks"]:
        if remark["id"] not in made or "ended" not in remark:
            continue
        speech.save(remark, OUT / f"scene-{remark['id']}.wav")
        clip = set(plain(made[remark["id"]]["clip_text"]).split())
        begin, end = remark["began"] - speech.lead(remark) - 2, remark["ended"] + 6
        kit.say("  SCENE", remark["id"], "pause", remark.get("pause", "none, both at once"), "whole", remark["whole"], "words", len(words_found(remark, remark["words"][-1]["value"])) if remark.get("words") else 0, "of", len(remark["important"]))
        for entry in sorted(page["entries"], key=lambda one: one["startedAt"]):
            at = unix(entry["startedAt"])
            if not begin <= at <= end:
                continue
            said = plain(entry["text"]).split()
            source = "words from the video" if said and sum(word in clip for word in said) >= 0.7 * len(said) else "other words"
            kit.say(f"    {at - remark['began']:+.1f} s, {source}: {entry['text'][:200]!r}")


def web_pages(memory, recall):
    class Pages(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            number = self.path.strip("/")
            page = PAGES.get(int(number)) if number.isdigit() else None
            title = html.escape(page["title"]) if page else ""
            lines = "".join(f"<p>{html.escape(line)}</p>" for line in page["lines"]) if page else ""
            buttons = "".join(f"<p><button>{html.escape(name)}</button></p>" for name in page["buttons"]) if page else ""
            body = f"<!doctype html><meta charset=utf-8><title>{title}</title><h1>{title}</h1>{lines}{buttons}".encode()
            self.send_response(200 if page else 404)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *words):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    found = []
    try:
        chrome = ["-na", "Google Chrome", "--args", "--no-first-run", "--no-default-browser-check", f"--user-data-dir={kit.WORK}/chrome"]
        app = "/Applications/Google Chrome.app"
        kit.say("  CHROME", kit.run("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", app)[0], kit.run("/usr/bin/codesign", "--verify", "--deep", "--strict", app, limit=120)[0], kit.run("/usr/bin/defaults", "read", f"{app}/Contents/Info", "CFBundleShortVersionString")[1][:40])
        for browser, how, opening in (("Safari", "as it is", ["-a", "Safari"]), ("Google Chrome", "without its first questions", chrome)):
            if not pathlib.Path(f"/Applications/{browser}.app").exists():
                kit.say("  WEB", browser, "isn't on this Mac")
                continue
            for number in (1, 3):
                began = time.time()
                kit.run("/usr/bin/open", *opening, f"http://127.0.0.1:{server.server_port}/{number}")
                time.sleep(20)
                kit.run("/usr/sbin/screencapture", "-x", "-D", "1", OUT / f"web-{len(found)}.png")
                time.sleep(5)
                kit.say("  WEB", browser, how, "in front:", kit.run("/usr/bin/lsappinfo", "info", "-only", "name", kit.run("/usr/bin/lsappinfo", "front")[1])[1][:120])
                for line in recall.state().get("sources") or []:
                    if line.startswith(("Screen text", "  OCR", "Visual record", "  frames")):
                        kit.say("     ", line.replace("\n", " ")[:300])
                page = memory.call("get_timeline", since=utc(began), limit=100)
                entries = [entry for entry in page["entries"] if entry["kind"] == "screen" and entry.get("app") == browser]
                text = plain(" ".join(entry["text"] for entry in entries))
                parts = {kind: {word: plain(word) in text for word in PAGES[number][kind]} for kind in ("lines", "buttons")}
                kit.say("  WEB", browser, "page", number, "entries", len(entries), json.dumps(parts))
                found.append({"browser": browser, "how": how, "page": number, "saved": parts, "answer": page})
    finally:
        server.shutdown()
        (OUT / "web.json").write_text(json.dumps(found, indent=1))


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    kit.prepare()
    prepare_boards()
    displays = {"main": kit.main_display()}
    if MONITORS == 2:
        number = kit.add_display(1600, 1000, 5000, 0)[1]
        if not number:
            raise RuntimeError("the second display didn't start")
        displays["second"] = number
    kit.say(kit.run(kit.WORK / "page", "desktop", kit.WORK / "gray.png")[1])
    speech.prepare(kit.WORK, dict(os.environ))
    watcher = start_watcher()
    if watcher:
        watchers.append(watcher)
    only = [int(word) for word in os.environ.get("REMARKS_ONLY", "").split()]
    PLAN["remarks"] = [remark for remark in PLAN["remarks"] if not only or remark["id"] in only]
    for remark in PLAN["remarks"]:
        speech.make(remark)
    talk = None
    if PLAN.get("talk") and not only:
        try:
            talk = {**PLAN["talk"], "id": "talk", "kind": "talk"}
            speech.make(talk)
        except Exception as error:
            trouble("making the talk", error)
            talk = None
    stage = Stage(displays)
    recall = kit.Recall("remarks", None)
    if SAMPLING == "on":
        steady(recall)
    if not recall.wait_until_filming(120):
        raise RuntimeError("no first picture")
    first = time.time()
    kit.say("FIRST PICTURE", utc(first), recall.state().get("sources"))
    memory, over = Memory(recall.env), threading.Event()
    heard_hello(memory, recall)
    zero, said_all = time.time(), threading.Event()
    place_change(zero - first)
    workers = [threading.Thread(target=run_events, args=(zero, stage, over)), threading.Thread(target=speak, args=(zero, stage, said_all)), threading.Thread(target=watch, args=(memory, recall, over))]
    talking = threading.Thread(target=talk_on, args=(recall.env, talk, said_all, over))
    if talk:
        workers.append(talking)
    if PICTURES:
        workers.append(threading.Thread(target=watch_pictures, args=(recall, over)))
    for worker in workers:
        worker.daemon = True
        worker.start()
    while time.time() - zero < max(remark["at"] for remark in PLAN["remarks"]) + 420 and (talking.is_alive() or not all(is_done(remark) for remark in PLAN["remarks"])):
        time.sleep(1)
        if recall.process.poll() is not None:
            trouble("recall", RuntimeError("Recall ended by itself"))
            break
    for remark in PLAN["remarks"]:
        remark["whole"] = "ended" in remark and speech.was_whole(remark)
    over.set()
    for worker in workers:
        worker.join(60)
    kit.say("AT THE END", recall.state().get("sources"))
    last_look(memory, recall, displays, stage)
    try:
        report(zero)
    except Exception as error:
        trouble("the table", error)
    (OUT / "result.json").write_text(json.dumps({"macos": kit.answer_of("/usr/bin/sw_vers", "-productVersion"), "commit": kit.COMMIT, "sampling": SAMPLING, "monitors": MONITORS, "first_picture": first, "zero": zero, "displays": displays, "remarks": PLAN["remarks"], "stage": stage.log, "problems": problems, "talk": talk, "sources": recall.state().get("sources")}, indent=1, default=str))
    shutil.copy2(speech.state["log"], OUT / "speech.jsonl")
    pictures, dropped = {}, {}
    try:
        dropped = reasons(first, time.time())
        pictures = saved_pictures(recall, displays, first)
    except Exception as error:
        trouble("the list of pictures", error)
    for which, times in pictures.items():
        holes = [(round(before - zero), round(after - before)) for before, after in zip(times, times[1:]) if after - before > 3]
        kit.say("  PICTURES", which, len(times), "holes over 3 s (from, length):", holes)
    kit.say("  LOG, whole run", dropped)
    if talk and "end" in talk:
        kit.say("  TALK, asked", talk.get("asked"), "times, whole", talk.get("whole"), "seconds the newest words are behind, by seconds after the end:", newest_words(talk))
    name = f"run-{os.environ.get('GITHUB_RUN_ID', 'x')}-{MONITORS}-{SAMPLING}"
    (OUT / f"{name}.json").write_text(json.dumps(shaped(name, pictures, dropped, talk), default=str))
    if any(remark["kind"] == "after_video" for remark in PLAN["remarks"]):
        try:
            beside_the_video(memory, first)
        except Exception as error:
            trouble("the video's words", error)
    for born, kind, size in pieces(recall, first):
        kit.say("  FILE", born, "s", kind, size)
    if only and os.environ.get("REMARKS_WEB") != "no":
        try:
            web_pages(memory, recall)
        except Exception as error:
            trouble("the web pages", error)
    recall.quit()
    try:
        after = saved_pictures(recall, displays, first - 60)
        for which, times in after.items():
            moments = [round(at - zero) for at in times]
            kit.say("  AFTER THE QUIT", which, len(times), "pictures, at", moments if len(moments) <= 40 else moments[:20] + ["..."] + moments[-20:])
        (OUT / "after-the-quit.json").write_text(json.dumps({"zero": zero, "pictures": after}))
    except Exception as error:
        trouble("the pictures after the quit", error)
    return all("ended" in remark and (not only or "words_after" in remark) for remark in PLAN["remarks"])


if __name__ == "__main__":
    code, began = 1, time.time()
    try:
        code = 0 if main() else 1
    except Exception as error:
        trouble("the run", error)
    finally:
        try:
            speech.close()
        finally:
            for child in kit.children:
                if child.poll() is None and "RecallApp" in str(child.args):
                    kit.say("  THE SCRIPT ENDS RECALL", child.pid, utc(time.time()))
                kit.end(child)
            for watcher in watchers:
                try:
                    stop_watcher(watcher)
                except Exception as error:
                    kit.say("  WATCHER", type(error).__name__)
            try:
                keep_logs(began)
            except Exception as error:
                kit.say("NO LOGS", type(error).__name__)
    kit.say("PROBLEMS", len(problems))
    sys.exit(code)
