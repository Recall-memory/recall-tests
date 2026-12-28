"""Opens one row of the live page. row.py <address> <picture folder> chrome-mac"""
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


try:
    call("POST", S + "/window/rect", {"width": 1280, "height": 900})
    call("POST", S + "/url", {"url": ADDRESS})
    time.sleep(5)
    js(pathlib.Path(__file__).with_name("row.js").read_text())
    js("return openRow.show()")
    time.sleep(1)
    picture("row-closed")
    press(js("return openRow.row.querySelector('summary')"))
    tell(until("return openRow.row.open"), "the row opens with a click")
    time.sleep(1)
    print("ROW", js("return openRow.facts()"), flush=True)
    for number in range(1, 13):
        place = json.loads(js("return openRow.go(arguments[0])", number - 1))
        time.sleep(1)
        picture(f"row-{number}")
        print("PART", number, json.dumps(place), flush=True)
        if place["last"]:
            break
    if js("return openRow.inside(1)") == "moved":
        time.sleep(1)
        picture("row-inside-end")
    faults = js("return openRow.faults()")
    tell(faults == "[]", f"the opened row has text inside the screen {faults}")
finally:
    call("DELETE", S)
print("ROW", KIND, "faults", bad)
sys.exit(bad > 0)
