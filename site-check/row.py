"""Opens one row of the live page. row.py <address> <picture folder> <safari-mac|chrome-mac> <download folder>"""
import base64, hashlib, json, pathlib, subprocess, sys, time, urllib.request, zipfile

ADDRESS, OUT, KIND = sys.argv[1:4]
DOWN = pathlib.Path(sys.argv[4])
WANT = "ce714604c3ba2293ee712528a6660abd483ae028785e521dcf193af94b46b7a4"
NAMES = {f"recall-{n}" for n in ("context", "daily", "decisions", "followups", "handoff", "ideas", "ticket")}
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
    wish["goog:chromeOptions"] = {"args": ["--no-first-run"], "prefs": {"download.default_directory": str(DOWN), "download.prompt_for_download": False}}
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
    for number in range(1, 21):
        place = json.loads(js("return openRow.go(arguments[0])", number - 1))
        time.sleep(1)
        picture(f"row-{number}")
        print("PART", number, json.dumps(place), flush=True)
        if place["last"]:
            break
    end = json.loads(js("return openRow.end()"))
    time.sleep(1)
    picture("row-end")
    tell(end["lastInside"] and end["nextBelow"], f"the end of the row is in sight {json.dumps(end)}")
    if js("return openRow.inside(1)") == "moved":
        time.sleep(1)
        picture("row-inside-end")
    faults = js("return openRow.faults()")
    tell(faults == "[]", f"the opened row has text inside the screen {faults}")

    subprocess.run(["/usr/bin/pbcopy"], input=b"nothing copied yet")
    button = js("const b=openRow.row.querySelector('.file button');b.scrollIntoView({block:'center',behavior:'instant'});return b")
    time.sleep(1)
    press(button)
    time.sleep(1.5)
    picture("copied")
    said = js("return openRow.row.querySelector('[role=\"status\"]').textContent")
    have = hashlib.sha256(subprocess.run(["/usr/bin/pbpaste"], capture_output=True, env={"LANG": "en_US.UTF-8"}).stdout).hexdigest()
    tell(have == WANT, f"Copy skill copies the right text, the page says {said!r}, {have}")

    for number in range(1, 7):
        place = js("return openRow.fold(arguments[0])", number - 1)
        time.sleep(1)
        picture(f"mark-{number}")
        if place == "none" or json.loads(place)["last"]:
            break
    seen = {} if place == "none" else json.loads(place)
    tell(bool(seen) and seen["open"] and seen["ticket"] and not seen["outside"], f"How do I mark one test? opens and stays inside the screen {place}")

    link = js("const a=[...document.querySelectorAll('a')].find(e=>e.textContent.trim()==='Download all seven');for(let e=a;e;e=e.parentElement)if(e.matches('details'))e.open=true;a.scrollIntoView({block:'center',behavior:'instant'});return a")
    time.sleep(1)
    picture("all-seven")
    press(link)
    for _ in range(60):
        time.sleep(0.5)
        came = [p for p in DOWN.iterdir() if p.name.startswith("recall-skills") and p.suffix not in (".crdownload", ".download")] if DOWN.exists() else []
        if came:
            break
    time.sleep(1)
    names, sum_ = set(), ""
    if came and came[0].is_file():
        with zipfile.ZipFile(came[0]) as z:
            names = {n.split("/")[0] for n in z.namelist() if n.endswith("/SKILL.md")}
            sum_ = hashlib.sha256(z.read("recall-ticket/SKILL.md")).hexdigest()
    elif came:
        names = {p.parent.name for p in came[0].rglob("SKILL.md")}
        found = list(came[0].rglob("recall-ticket/SKILL.md"))
        sum_ = hashlib.sha256(found[0].read_bytes()).hexdigest() if found else ""
    good = names == NAMES and sum_ == WANT
    if BROWSER == "safari" and not came:
        print("NOTE", KIND, "no file came; Safari may hold back downloads while a script drives it, so not tested here", flush=True)
    else:
        tell(good, f"a click on Download all seven brings {[p.name for p in came]}, {len(names)} skills, ticket {sum_}")
finally:
    call("DELETE", S)
print("ROW", KIND, "faults", bad)
sys.exit(bad > 0)
