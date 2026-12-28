"""Looks at the two new sentences about pausing on the live page. pause.py <address> <picture folder> <safari-mac|chrome-mac>"""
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


def size(wide, high):
    if BROWSER == "chrome":
        call("POST", S + "/goog/cdp/execute", {"cmd": "Emulation.setDeviceMetricsOverride", "params": {"width": wide, "height": high, "deviceScaleFactor": 1, "mobile": False}})
    else:
        ask = [wide, high]
        for _ in range(3):
            call("POST", S + "/window/rect", {"x": 0, "y": 0, "width": ask[0], "height": ask[1]})
            time.sleep(0.7)
            have = js("return [innerWidth, innerHeight]")
            if have == [wide, high]:
                break
            ask = [ask[0] + wide - have[0], ask[1] + high - have[1]]
    time.sleep(0.7)
    have = js("return [innerWidth, innerHeight]")
    if have != [wide, high]:
        print(f"NOTE {KIND}: asked for {wide} x {high}, got {have}", flush=True)


def look(name):
    tell(js("return pauseLook.show(arguments[0])", name) == "ok", f"{name} is on the page")
    time.sleep(1.5)
    if name == "question":
        press(js("return pauseLook.part('question').querySelector('summary')"))
        tell(until("return pauseLook.part('question').open"), "the question opens with a click")
        time.sleep(1)
        js("return pauseLook.show('question')")
        time.sleep(1.5)
    seen = json.loads(js("return pauseLook.look(arguments[0])", name))
    picture(name)
    tell(not seen["faults"], f"{name} {json.dumps(seen, ensure_ascii=False)}")


try:
    call("POST", S + "/url", {"url": ADDRESS})
    time.sleep(4)
    js(pathlib.Path(__file__).with_name("pause.js").read_text())
    size(1280, 800)
    look("step")
    look("question")
finally:
    call("DELETE", S)
print("PAUSE", KIND, "faults", bad)
sys.exit(bad > 0)
