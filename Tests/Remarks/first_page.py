#!/usr/bin/python3
"""Opens made-up pages in a browser and writes down when Recall's timeline has their text.
Only for a throwaway cloud Mac. Usage: first_page.py ZIP REMARKS.json 1 off words"""
import html, http.server, json, os, pathlib, signal, sys, threading, time

import remarks
from remarks import OUT, Memory, Talker, kit, plain, trouble, utc

PLANTS = "Tomato Basil Mint Apple Cherry Fennel Parsley Radish Spinach Lettuce Pumpkin Carrot Celery Lavender Rosemary Thyme Oregano Chive Leek Turnip Quince Plum Pear Peach Apricot Walnut Hazel Maple Willow Clover".split()
FLAGS = ["--no-first-run", "--no-default-browser-check"]
CHROME, EDGE = "Google Chrome", "Microsoft Edge"
LIMIT = 125
tries = []


class Pages(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = self.path.strip("/")
        known = name in PLANTS
        lines = "".join(f"<p>{html.escape(line)}</p>" for line in page_lines(name)) if known else ""
        body = f"<!doctype html><meta charset=utf-8><title>{name} garden</title><h1>{name} garden</h1>{lines}<div style='height:3000px'></div>".encode() if known else b""
        self.send_response(200 if known else 404)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *words):
        pass


def page_lines(name):
    return [f"{name} seeds arrive on Friday", f"Water the {name} bed before noon"]


class Browser:
    def __init__(self, name):
        self.name = name
        self.folder = kit.WORK / f"profile-{time.time():.0f}"

    def open(self, plant, *extra):
        return kit.run("/usr/bin/open", "-na", self.name, "--args", *FLAGS, f"--user-data-dir={self.folder}", *extra, address(plant))

    def number(self):
        program = f"/Applications/{self.name}.app/Contents/MacOS/{self.name} "
        for line in kit.run("/bin/ps", "-axww", "-o", "pid=,command=")[1].splitlines():
            words = line.strip().split(" ", 1)
            if len(words) == 2 and words[1].startswith(program) and f"--user-data-dir={self.folder}" in words[1]:
                return int(words[0])
        return None

    def close(self):
        number = self.number()
        if number is None:
            return
        os.kill(number, signal.SIGTERM)
        for _ in range(20):
            if self.number() is None:
                return
            time.sleep(0.5)
        kit.say("  the browser didn't close", number)


def address(plant):
    return f"http://127.0.0.1:{server.server_port}/{plant}"


def in_front():
    return kit.run("/usr/bin/lsappinfo", "info", "-only", "name", kit.run("/usr/bin/lsappinfo", "front")[1])[1][:80]


def follow(memory, kind, browser, plant, began, limit=LIMIT, steps=(), stop=True):
    found = {"kind": kind, "browser": browser.name, "page": plant, "address": None, "text": None, "steps": [], "asked": []}
    waiting = list(steps)
    while time.time() - began < limit:
        after = time.time() - began
        if waiting and found["address"] is not None and after >= found["address"] + waiting[0][0]:
            _, name, action = waiting.pop(0)
            action()
            found["steps"].append([name, round(time.time() - began, 1)])
        try:
            page = memory.call("get_timeline", since=utc(began - 1), limit=100)
        except Exception as error:
            trouble(f"{kind} {plant}", error)
            time.sleep(2)
            continue
        after = round(time.time() - began, 1)
        mine = [entry for entry in page["entries"] if entry["kind"] == "screen" and entry.get("app") == browser.name and plant in f"{entry.get('url')} {entry.get('windowTitle')}"]
        text = plain(" ".join(entry["text"] for entry in mine))
        whole = all(plain(line) in text for line in page_lines(plant))
        found["asked"].append([after, len(mine), whole])
        if mine and found["address"] is None:
            found["address"] = after
        if "front" not in found and (after > 5 or whole):
            found["front"] = in_front()
        if whole and found["text"] is None:
            found["text"] = after
            found["entries"] = mine
        if whole and stop:
            break
        time.sleep(2)
    if found["text"] is None:
        kit.run("/usr/sbin/screencapture", "-x", "-D", "1", OUT / f"missing-{len(tries)}.png")
        found["entries"] = mine if found["asked"] else []
    tries.append(found)
    kit.say("  PAGE", kind, "|", browser.name, "| address after", found["address"], "| text after", found["text"], "| steps", found["steps"], "| in front", found.get("front"))
    (OUT / "first-page.json").write_text(json.dumps(tries, indent=1))


def start(recall):
    recall.process = kit.spawn(recall.log, kit.APP / "RecallApp", env=recall.env)


def unlock(app):
    checks = [kit.run("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", app)[0], kit.run("/usr/bin/codesign", "--verify", "--deep", "--strict", app, limit=120)[0]]
    kit.say("  BROWSER", app.stem, *checks, kit.run("/usr/bin/defaults", "read", app / "Contents/Info", "CFBundleShortVersionString")[1][:40])


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    kit.prepare()
    remarks.prepare_boards()
    browsers = [name for name in (CHROME, EDGE) if pathlib.Path(f"/Applications/{name}.app").exists()]
    kit.say("  BROWSERS", browsers)
    for name in browsers:
        unlock(pathlib.Path(f"/Applications/{name}.app"))
    if CHROME not in browsers:
        raise RuntimeError("Chrome isn't on this Mac")
    plants = iter(PLANTS)
    mouse = Talker("mouse", remarks.BOARD, "mouse")
    recall = kit.Recall("remarks", None)
    if not recall.wait_until_filming(120):
        raise RuntimeError("no first picture")
    memory = Memory(recall.env)

    def fresh(kind, name=CHROME, keep=False, **more):
        browser, plant, began = Browser(name), next(plants), time.time()
        browser.open(plant)
        follow(memory, kind, browser, plant, began, **more)
        if keep:
            return browser
        browser.close()
        time.sleep(3)

    def click():
        mouse.ask("click 500 550")

    def elsewhere():
        kit.run("/usr/bin/open", kit.WORK / "board-a.app/Contents")

    fresh("left open", limit=305, stop=False)
    for _ in range(4):
        browser = fresh("fresh browser", keep=True)
        if len(tries) == 2:
            for kind, extra in (("second tab", []), ("new window", ["--new-window"])):
                plant, began = next(plants), time.time()
                browser.open(plant, *extra)
                follow(memory, kind, browser, plant, began)
        browser.close()
        time.sleep(3)
    def scroll():
        mouse.ask("scroll 500 550")

    def back():
        kit.run("/usr/bin/open", "-a", CHROME)

    away = [(10, "other window", elsewhere), (16, "back", back)]
    fresh("click", steps=[(10, "click", click)])
    fresh("scroll", steps=[(10, "scroll", scroll)])
    fresh("away and back", steps=away)
    for touch, steps in [("untouched", [])] * 5 + [("scroll", [(10, "scroll", scroll)]), ("away and back", away)]:
        recall.quit()
        browser, plant = Browser(CHROME), next(plants)
        browser.open(plant)
        time.sleep(10)
        began = time.time()
        start(recall)
        follow(memory, f"Chrome open first, {touch}", browser, plant, began, limit=LIMIT + 20, steps=steps)
        browser.close()
        time.sleep(3)
    if EDGE in browsers:
        for _ in range(3):
            fresh("fresh browser", EDGE)
    kit.say("AT THE END", recall.state().get("sources"))
    recall.quit()
    for kind in dict.fromkeys((one["browser"], one["kind"]) for one in tries):
        times = [one["text"] for one in tries if (one["browser"], one["kind"]) == kind]
        kit.say("RESULT", *kind, "tries", len(times), "text after", times)
    return True


if __name__ == "__main__":
    code, began = 1, time.time()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        code = 0 if main() else 1
    except Exception as error:
        trouble("the run", error)
    finally:
        server.shutdown()
        for child in kit.children:
            if child.poll() is None and "RecallApp" in str(child.args):
                kit.say("  THE SCRIPT ENDS RECALL", child.pid, utc(time.time()))
            kit.end(child)
        try:
            remarks.keep_logs(began)
        except Exception as error:
            kit.say("NO LOGS", type(error).__name__)
    kit.say("PROBLEMS", len(remarks.problems))
    sys.exit(code)
