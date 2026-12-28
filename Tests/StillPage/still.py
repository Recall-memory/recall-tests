#!/usr/bin/python3
"""Is a page that doesn't change saved again when somebody goes to another window and back?
Made-up page and notes, only for a throwaway cloud Mac. Usage: still.py ZIP TURN"""
import http.server, json, pathlib, queue, random, shutil, subprocess, sys, threading, time

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "BothDisplays"))
import run as kit

TURN = int(sys.argv[2])
ROWS = "".join(f"<p>Row {number}: a made-up garden tool with number {number * 37}</p>" for number in range(1, 90))
PAGE = f"<!doctype html><meta charset=utf-8><title>Garden Shop Checkout</title><h1>Garden Shop Checkout</h1><p>Two watering cans at 21 dollars</p><p>Total: 24 dollars</p>{ROWS}"
OTHER = "<!doctype html><meta charset=utf-8><title>Watering tips</title><h1>Watering tips</h1><p>Water in the morning</p>"
CHROME = "/Applications/Google Chrome.app"
asked, tools = [], {}


class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = (PAGE if self.path == "/checkout" else OTHER).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *words):
        pass


class Talker:
    def __init__(self, name, *command, env=None):
        self.child = subprocess.Popen([str(word) for word in command], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(kit.WORK / f"{name}.log", "w"), text=True, env=env)
        kit.children.append(self.child)
        self.lines = queue.Queue()
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.child.stdout:
            self.lines.put(line.strip())
        self.lines.put(None)

    def ask(self, words, limit=40):
        self.child.stdin.write(words + "\n")
        self.child.stdin.flush()
        line = self.lines.get(timeout=limit)
        if line is None:
            raise EOFError("the program ended")
        return line


class Memory:
    def __init__(self, env):
        self.number, self.talker = 0, Talker("mcp", kit.APP / "recall", "mcp", env=env)
        self.send("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "still-page", "version": "1"}})
        self.talker.child.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")

    def send(self, method, params):
        self.number += 1
        reply = json.loads(self.talker.ask(json.dumps({"jsonrpc": "2.0", "id": self.number, "method": method, "params": params})))
        if reply.get("id") != self.number or "result" not in reply:
            raise ValueError(json.dumps(reply)[:300])
        return reply["result"]

    def saved(self, since, until):
        result = self.send("tools/call", {"name": "get_timeline", "arguments": {"since": kit.stamp(since), "until": kit.stamp(until), "limit": 200}})
        text = "".join(part.get("text", "") for part in result.get("content", []))
        if result.get("isError"):
            raise ValueError(text[:300])
        entries = [entry for entry in json.loads(text)["entries"] if entry.get("kind") == "screen"]
        return [(entry.get("windowTitle") or "", kit.seconds(entry["startedAt"]), "Total: 24 dollars" in entry["text"]) for entry in entries]


def busy(seconds):
    until = time.time() + seconds
    while time.time() < until:
        tools["turn"] = tools.get("turn", 0) + 1
        tools["mouse"].ask(f"move {500 + tools['turn'] % 40} {400 + tools['turn'] % 30}")
        time.sleep(min(0.5, max(0, until - time.time())))


def front():
    return kit.run("/usr/bin/lsappinfo", "info", "-only", "name", kit.run("/usr/bin/lsappinfo", "front")[1])[1]


def go(name):
    kit.run("/usr/bin/open", "-a", name)
    for _ in range(60):
        if f'"{name}"' in front():
            return time.time()
        time.sleep(0.05)
    raise RuntimeError(f"{name} didn't come to the front, there is {front()[:120]}")


def judge(case, since, arrived, until, note=""):
    busy(until + 4 - time.time())
    seen = tools["memory"].saved(since, until)
    pages = [at for title, at, whole in seen if "Garden Shop" in title and whole]
    asked.append({"case": case, "since": since, "until": until, "found": bool(pages)})
    others = sorted({title for title, _, whole in seen if "Garden Shop" not in title or not whole})
    kit.say(f"RESULT {case} | {'FOUND' if pages else 'not found'} | saved {[round(at - (arrived or since), 1) for at in pages]} s after {'coming back' if arrived else 'the start'} | others {others} {note}")


def visit(stay):
    left = go("TextEdit")
    busy(left + stay - time.time())
    arrived = go("Google Chrome")
    judge(f"{stay} s in TextEdit", left + 0.2, arrived, arrived + 15, f"really {arrived - left:.1f} s")


def settings(recall, stay):
    said = kit.run(kit.WORK / "helper", "menu", recall.process.pid, "Settings", limit=40)[1]
    for _ in range(40):
        if '"Recall"' in front():
            break
        time.sleep(0.05)
    since, seen = time.time(), front()
    busy(stay)
    arrived = go("Google Chrome")
    judge(f"{stay} s in Recall's Settings", since, arrived, arrived + 15, f"{said} in front {seen[:60]}")


def scroll():
    since = time.time()
    busy(2)
    said = kit.run(kit.WORK / "helper", "keys", "down,down,down,down,down,down")[1]
    judge("scrolled a little", since, None, since + 17, said)


def still():
    since = time.time()
    judge("nobody switches", since, None, since + 15)


def main():
    kit.prepare()
    for source, name in (("board", "board"), ("helper", "helper")):
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-O", str(HERE / f"{source}.swift"), "-o", str(kit.WORK / name)], check=True)
    (kit.WORK / "work").unlink(missing_ok=True)
    shutil.copy2(kit.WORK / "helper", kit.WORK / "work")
    kit.run("/usr/bin/pkill", "-9", "-x", "Safari")
    kit.run("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", CHROME)
    tools["mouse"] = Talker("mouse", kit.WORK / "board", "mouse")
    recall = kit.Recall("still", None)
    kit.say("STARTED", [line[:90] for line in recall.state().get("sources") or [] if line.startswith(("Screen text", "Visual"))])
    notes = kit.WORK / "Shopping notes.txt"
    notes.write_text("Made-up shopping notes. Buy seeds, gloves and a small shovel for the garden.\n")
    kit.run("/usr/bin/open", "-a", "TextEdit", notes)
    busy(8)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    chrome = ["-na", "Google Chrome", "--args", "--no-first-run", "--no-default-browser-check", f"--user-data-dir={kit.WORK}/chrome"]
    kit.run("/usr/bin/open", *chrome, f"http://127.0.0.1:{server.server_port}/tips")
    busy(20)
    tools["memory"] = Memory(recall.env)
    opened, first = time.time(), []
    kit.run("/usr/bin/open", *chrome, f"http://127.0.0.1:{server.server_port}/checkout")
    while time.time() - opened < 75 and not any("Garden Shop" in title and whole for title, _, whole in first):
        busy(5)
        first = tools["memory"].saved(opened, time.time())
    kit.say(f"OPENED, whole page there after {time.time() - opened:.0f} s, in front", front()[:80], "saved", [(title[:40], round(at - opened, 1), whole) for title, at, whole in first])
    if not any("Garden Shop" in title and whole for title, _, whole in first):
        kit.say("SOURCES", recall.state().get("sources"))
        raise RuntimeError("the page was never saved, so nothing after it would count")
    busy(opened + 75 - time.time())
    plan = [lambda stay=stay: visit(stay) for stay in (3, 5, 10) * 3 + (1, 1)] + [lambda stay=stay: settings(recall, stay) for stay in (5, 10)] + [scroll, scroll, still]
    random.Random(TURN).shuffle(plan)
    still()
    broken = 0
    for step in plan:
        try:
            step()
        except (RuntimeError, ValueError, queue.Empty) as error:
            broken += 1
            kit.say("BROKEN STEP", type(error).__name__, str(error)[:200])
            go("Google Chrome")
    for one in asked:
        late = any("Garden Shop" in title and whole for title, _, whole in tools["memory"].saved(one["since"], one["until"]))
        if late != one["found"]:
            kit.say("CHANGED LATER", one["case"], late)
    for case in sorted({one["case"] for one in asked}):
        mine = [one["found"] for one in asked if one["case"] == case]
        kit.say(f"COUNT {case}: found {sum(mine)} of {len(mine)}")
    enough = [one["found"] for one in asked if one["case"] in ("3 s in TextEdit", "5 s in TextEdit", "10 s in TextEdit")]
    kit.say(f"LIMIT, every time after 3 s or more: {'HOLDS' if len(enough) == 9 and all(enough) else 'DOES NOT HOLD'}, {sum(enough)} of {len(enough)}, broken steps {broken}")
    recall.quit()


if __name__ == "__main__":
    code = 1
    try:
        main()
        code = 0
    except Exception as error:
        kit.say("TROUBLE", type(error).__name__, str(error)[:400])
    finally:
        for child in kit.children:
            kit.end(child)
    sys.exit(code)
