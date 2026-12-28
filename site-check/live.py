"""Opens the live page once. live.py <address> <picture folder> <safari-mac|chrome-mac|chrome-iphone>"""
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


FOCUS = "const d=document.querySelector('recall-demo');return document.activeElement===d&&d.shadowRoot.activeElement?.matches('.q')&&(b=>b.top>-200&&b.top<innerHeight)(document.querySelector('#demo').getBoundingClientRect())"
SHOWN = """const k=document.querySelector('.optf'),b=k.getBoundingClientRect();if(b.width<20||b.top<0||b.bottom>innerHeight)return false;
let o=1;for(let e=k;e;e=e.parentElement)o*=+getComputedStyle(e).opacity;
const t=document.elementFromPoint(b.left+b.width/2,b.top+b.height/2);return o>.8&&!!t&&k.contains(t)"""


def show_keys():
    if js("return document.querySelector('.dive').classList.contains('live')"):
        for i in range(60, 101, 2):
            js("const d=document.querySelector('.dive'),b=d.getBoundingClientRect();scrollTo({top:scrollY+b.top+(b.height-innerHeight)*arguments[0]/100,behavior:'instant'})", i)
            time.sleep(0.25)
            if js(SHOWN):
                return True
        return False
    js("document.querySelector('.optf').scrollIntoView({block:'center',behavior:'instant'})")
    time.sleep(0.6)
    return js(SHOWN)


try:
    if SIZE == "mac":
        call("POST", S + "/window/rect", {"width": 1024, "height": 700})
    if BROWSER == "chrome":
        call("POST", S + "/goog/cdp/execute", {"cmd": "Emulation.setEmulatedMedia", "params": {"features": [{"name": "prefers-reduced-motion", "value": "no-preference"}]}})
    call("POST", S + "/url", {"url": ADDRESS})
    time.sleep(5)
    size = js("return [innerWidth,innerHeight,document.documentElement.scrollWidth,location.href,document.title]")
    print("PAGE", KIND, json.dumps(size), flush=True)
    print("MOVES", KIND, json.dumps(js("return {live:document.querySelector('.dive').classList.contains('live'),calm:matchMedia('(prefers-reduced-motion: reduce)').matches,webgl:!!document.createElement('canvas').getContext('webgl2')}")), flush=True)
    picture("1-top")
    tell(size[2] <= size[0], "no sideways scrolling")
    js(pathlib.Path(__file__).with_name("steps.js").read_text())
    words = json.loads(js("return stepLook.words()"))
    tell(not words["missing"] and not words["left"], f"the four new headings are there, the old ones are gone {words}")
    for step in ("year", "week", "day", "keys"):
        js("return stepLook.go(arguments[0])", step)
        time.sleep(1.5)
        seen = json.loads(js("return stepLook.look(arguments[0])", step))
        picture(f"step-{step}")
        tell(not seen["faults"], f"step {json.dumps(seen)}")
    count = "const r=document.querySelector('recall-demo').shadowRoot;return r.querySelector('.lt-count').innerText"
    for text, some in (("launch", True), ("zzzzqq", False)):
        js("const q=document.querySelector('recall-demo').shadowRoot.querySelector('.q');q.scrollIntoView({block:'center',behavior:'instant'});q.value=arguments[0];q.dispatchEvent(new Event('input',{bubbles:true}))", text)
        time.sleep(0.8)
        found = js(count)
        tell(("moment" in found and not found.startswith("0 ")) == some, f"the search demo answers {text}: {found}")
        picture(f"search-{text}")
    button = js("const a=[...document.querySelectorAll('a')].filter(e=>e.checkVisibility()&&/Download for Mac/.test(e.innerText));return a.map(e=>e.getAttribute('href'))")
    if SIZE == "mac":
        tell(any(b.endswith("/Recall.dmg") for b in button), f"Download for Mac is there {button}")
    else:
        print("NOTE", KIND, "Download for Mac in sight on a phone:", button)
    files = js("const a=[...document.querySelectorAll('a')].find(e=>/Download all seven/.test(e.textContent));if(!a)return null;for(let e=a;e;e=e.parentElement)if(e.matches('details'))e.open=true;a.scrollIntoView({block:'center',behavior:'instant'});return [a.checkVisibility(),a.href]")
    tell(bool(files) and files[0], f"Download all seven is there {files}")
    time.sleep(0.6)
    picture("all-seven")
    js("scrollTo({top:0,behavior:'instant'})")
    time.sleep(0.6)
    press(js("return document.querySelector('.hero [data-watch]')"))
    moving = until("const m=document.querySelector('video');return m.currentTime>1&&!m.paused&&m.videoWidth>0", 25)
    print("FILM", KIND, json.dumps(js("const m=document.querySelector('video');return {at:m.currentTime,ready:m.readyState,paused:m.paused,muted:m.muted,wide:m.videoWidth,error:m.error?m.error.code:0}")))
    picture("film")
    tell(moving, "the film plays after one click")
    js("document.querySelector('video').pause()")
    broken = js("return performance.getEntriesByType('resource').filter(e=>e.responseStatus>=400).map(e=>e.responseStatus+' '+e.name)")
    tell(not broken, f"every file of the page arrived {broken}")
    if BROWSER == "chrome":
        log = [e for e in call("POST", S + "/se/log", {"type": "browser"}) if e["level"] == "SEVERE"]
        tell(not log, f"no errors in Chrome's console {json.dumps(log)[:900]}")
finally:
    call("DELETE", S)
print("LIVE", KIND, "faults", bad)
sys.exit(bad > 0)
