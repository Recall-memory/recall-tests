"""Plays the film of the live page. film.py <address> <picture folder> <safari-mac|chrome-mac>"""
import base64, json, pathlib, sys, time, urllib.request

ADDRESS, OUT, KIND = sys.argv[1:4]
DRIVER = "http://127.0.0.1:4455"
ELEMENT = "element-6066-11e4-a52e-4f735466cecf"
bad = 0


def call(way, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    ask = urllib.request.Request(DRIVER + path, data, {"Content-Type": "application/json"}, method=way)
    try:
        with urllib.request.urlopen(ask, timeout=60) as answer:
            return json.load(answer)["value"]
    except urllib.error.HTTPError as e:
        raise RuntimeError(e.read().decode()[:300])


def tell(ok, text):
    global bad
    bad += not ok
    print("GOOD" if ok else "MISS", f"{KIND}: {text}", flush=True)


BROWSER, SIZE = KIND.split("-")
wish = {"browserName": BROWSER}
if BROWSER == "chrome":
    wish["goog:loggingPrefs"] = {"browser": "ALL"}
    wish["goog:chromeOptions"] = {"args": ["--no-first-run"]}
    if SIZE == "iphone":
        wish["goog:chromeOptions"]["mobileEmulation"] = {
            "deviceMetrics": {"width": 375, "height": 553, "pixelRatio": 2, "touch": True, "mobile": True},
            "userAgent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/143.0.0.0 Mobile/15E148 Safari/604.1",
        }
made = call("POST", "/session", {"capabilities": {"alwaysMatch": wish}})
session = made["sessionId"]
print("BROWSER", KIND, made["capabilities"].get("browserName"), made["capabilities"].get("browserVersion"), flush=True)
S = f"/session/{session}"


def js(code, *args):
    return call("POST", S + "/execute/sync", {"script": code, "args": list(args)})


def picture(name):
    with open(f"{OUT}/{KIND}-{name}.png", "wb") as f:
        f.write(base64.b64decode(call("GET", S + "/screenshot")))


def press(element):
    call("POST", f"{S}/element/{element[ELEMENT]}/click", {})


def keys(*steps):
    call("POST", S + "/actions", {"actions": [{"type": "key", "id": "k", "actions": [{"type": t, "value": v} for t, v in steps]}]})


def until(code, limit=8):
    end = time.time() + limit
    while time.time() < end:
        if js(code):
            return True
        time.sleep(0.25)
    return False


def state():
    return json.loads(js("return film.state()"))


def reaches(second, limit=20):
    end = time.time() + limit
    now = state()
    while time.time() < end:
        now = state()
        if now["at"] >= second and now["ready"] >= 2:
            break
        time.sleep(0.2)
    return now


try:
    for width in (1280, 700):
        call("POST", S + "/window/rect", {"width": width, "height": 900})
        call("POST", S + "/url", {"url": ADDRESS})
        time.sleep(4)
        js(pathlib.Path(__file__).with_name("film.js").read_text())
        js("return film.see()")
        time.sleep(3)
        look = json.loads(js("return film.cover()"))
        picture(f"cover-{width}")
        tell(look["rows"] == 3 and look["clearOfButton"] and look["inside"], f"the cover's three lines are clear of the button {json.dumps(look)}")
    call("POST", S + "/window/rect", {"width": 1280, "height": 900})
    js(pathlib.Path(__file__).with_name("row.js").read_text())
    for number in range(1, 5):
        fold = js("return openRow.fold(arguments[0])", number - 1)
        time.sleep(1.5)
        if fold == "none":
            break
        picture(f"mark-{number}")
        if json.loads(fold)["last"]:
            break
    mark = {} if fold == "none" else json.loads(fold)
    tell(mark.get("open") and mark.get("ticket") and not mark.get("outside"), f"How do I mark one test? opens and stays inside the screen {fold}")
    time.sleep(1)
    js("return film.see()")
    time.sleep(1)
    press(js("return film.start"))
    first = reaches(1, 40)
    time.sleep(2)
    then = state()
    print("FILM", KIND, json.dumps(then), flush=True)
    tell(then["at"] > first["at"] + 1 and not then["paused"] and then["wide"] > 0 and not then["failed"], "the film starts with one click, and its time moves")
    sound = then["sound"]
    tell(not sound["muted"] and sound["volume"] > 0 and ((sound["bytes"] or 0) > 0 or (sound["tracks"] or 0) > 0), f"its sound track is there and not muted {json.dumps(sound)}")
    tell(abs(then["long"] - 117) < 1.5, f"it is 1:57 long ({then['long']})")
    reaches(5)
    picture("at-0-05")
    for name, second in (("One line", 51.07), ("My week", 84.5)):
        press(js("return film.chapter(arguments[0])", name))
        time.sleep(3)
        now = state()
        tell(second + 0.5 < now["at"] < second + 8 and not now["paused"], f"the chapter {name} jumps there and plays on {json.dumps(now)}")
        picture("chapter-" + name.lower().replace(" ", "-"))
    js("return film.captions(true)")
    for name, second in (("at-1-04", 64), ("at-1-14", 74)):
        js("return film.to(arguments[0])", second - 0.6)
        time.sleep(0.5)
        reaches(second)
        print("CUE", KIND, name, js("return film.cue()"), flush=True)
        picture(name + "-captions")
    cue = js("film.m.pause();film.to(64.3);return film.cue()")
    time.sleep(1.5)
    print("CUE", KIND, "paused at 1:04", js("return film.cue()"), flush=True)
    picture("paused-1-04-captions")
    js("return film.captions(false)")
    time.sleep(1)
    picture("paused-1-04-plain")
    js("film.to(film.m.duration-2.5);film.m.play();return 'ok'")
    ended = until("return !film.start.hidden", 20)
    time.sleep(3)
    now = state()
    picture("end")
    tell(ended and now["label"] == "Watch again", f"at the end the cover is back with Watch again {json.dumps(now)}")
finally:
    call("DELETE", S)
print("FILM", KIND, "faults", bad)
sys.exit(bad > 0)
