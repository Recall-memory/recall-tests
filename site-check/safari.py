"""Presses through the page in real Safari with safaridriver. safari.py <address> <picture folder> <usual|nogl>"""
import base64, json, os, pathlib, subprocess, sys, time, urllib.request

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


session = call("POST", "/session", {"capabilities": {"alwaysMatch": {"browserName": "safari"}}})["sessionId"]
S = f"/session/{session}"


def js(code, *args):
    return call("POST", S + "/execute/sync", {"script": code, "args": list(args)})


def picture(name):
    with open(f"{OUT}/{KIND}-{name}.png", "wb") as f:
        f.write(base64.b64decode(call("GET", S + "/screenshot")))


def screen(name):
    subprocess.run(["/usr/sbin/screencapture", "-x", f"{OUT}/{KIND}-screen-{name}.png"], timeout=30)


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
    call("POST", S + "/window/rect", {"width": 1024, "height": 700})
    call("POST", S + "/url", {"url": ADDRESS})
    time.sleep(4)
    facts = js("""return {platform:navigator.platform,touch:navigator.maxTouchPoints,calm:matchMedia('(prefers-reduced-motion: reduce)').matches,
        live:document.querySelector('.dive').classList.contains('live'),canvas:!!document.querySelector('.hero canvas'),wide:innerWidth,content:document.documentElement.scrollWidth,
        phoneLines:[...document.querySelectorAll('p')].filter(e=>e.checkVisibility()&&/On your (phone|iPad|tablet)/.test(e.innerText)).length,
        top:document.querySelector('.hero h1').getBoundingClientRect().height,back:getComputedStyle(document.querySelector('.hero')).backgroundImage.slice(-14)}""")
    print("FACTS", KIND, json.dumps(facts))
    if KIND == "moving":
        tell(facts["live"] and not facts["calm"], "the year, week and day part moves with the scrolling")
    picture("1-top")
    tell(facts["content"] <= facts["wide"], "no sideways scrolling")
    tell(facts["phoneLines"] == 0, "no phone line on a Mac")
    look = js("const s=e=>getComputedStyle(document.querySelector(e)).backgroundColor;return [s('.hero a.btn.solid'),s('.top a.get'),getComputedStyle(document.querySelector('.top')).color]")
    print("COLOURS", look)
    tell(look[0] == "rgb(14, 28, 63)" and look[1] == "rgb(255, 255, 255)" and look[2] == "rgb(255, 255, 255)", "the buttons and the menu have faded in to their colours")
    if KIND == "nogl":
        tell(js("return document.createElement('canvas').getContext('webgl2')===null"), "WebGL2 is really off")
        tell(not facts["canvas"], "the empty drawing is gone")
        tell("year.jpg" in facts["back"], "the still picture is there")

    js(pathlib.Path(__file__).with_name("steps.js").read_text())
    words = json.loads(js("return stepLook.words()"))
    tell(not words["missing"] and not words["left"], f"the four new headings are there, the old ones are gone {words}")
    for step in ("year", "week", "day", "keys"):
        js("return stepLook.go(arguments[0])", step)
        time.sleep(1.5)
        seen = json.loads(js("return stepLook.look(arguments[0])", step))
        picture(f"step-{step}")
        screen(f"step-{step}")
        tell(not seen["faults"], f"step {json.dumps(seen)}")
    if os.environ.get("STEPS_ONLY"):
        call("DELETE", S)
        print("SAFARI", KIND, "faults", bad, flush=True)
        os._exit(bad > 0)
    js("scrollTo({top:0,behavior:'instant'})")
    time.sleep(0.5)

    ready = show_keys()
    tell(ready, "the Option F keys are in sight")
    if ready:
        picture("2-keys")
        press(js("return document.querySelector('.optf')"))
        tell(until(FOCUS), "a click on the keys leads to the search field")
        time.sleep(1.5)
        picture("3-after-keys")
    js("document.querySelector('recall-demo').shadowRoot.querySelector('.q').blur();scrollTo({top:0,behavior:'instant'})")
    time.sleep(0.5)
    keys(("keyDown", "\ue00a"), ("keyDown", "f"), ("keyUp", "f"), ("keyUp", "\ue00a"))
    tell(until(FOCUS), "Option F on the keyboard leads there too")
    time.sleep(1)

    count = "const r=document.querySelector('recall-demo').shadowRoot;return r.querySelector('.lt-count').innerText+' / '+[...r.querySelectorAll('.row')].filter(e=>e.checkVisibility()).length"
    field = js("return document.querySelector('recall-demo').shadowRoot.querySelector('.q')")
    print("DEMO at first:", js(count))
    for text, some in (("launch", True), ("zzzzqq", False), ("checklist", True)):
        js("arguments[0].select()", field)
        call("POST", f"{S}/element/{field[ELEMENT]}/value", {"text": text})
        time.sleep(0.6)
        typed, found = js("return arguments[0].value", field), js(count)
        print("DEMO", typed, "->", found)
        tell(typed == text and (not found.startswith("0 ")) == some, f"typing {text} finds {'something' if some else 'nothing'}")
    picture("4-search")
    rows = js("const r=document.querySelector('recall-demo').shadowRoot;r.querySelector('.clear').click();return [...r.querySelectorAll('.row')].filter(e=>e.checkVisibility()).length")
    tell(rows > 1, f"clearing shows the recent moments ({rows})")

    folded = js("return document.querySelectorAll('details').length")
    worked = 0
    for i in range(folded):
        js("for(let e=document.querySelectorAll('details')[arguments[0]].parentElement;e;e=e.parentElement)if(e.matches('details'))e.open=true", i)
        summary = js("const s=document.querySelectorAll('details')[arguments[0]].querySelector('summary');s.scrollIntoView({block:'center',behavior:'instant'});return s", i)
        time.sleep(0.15)
        states = [js("const d=document.querySelectorAll('details')[arguments[0]];return [d.open,d.getBoundingClientRect().height]", i)]
        for _ in range(2):
            press(summary)
            time.sleep(0.45)
            states.append(js("const d=document.querySelectorAll('details')[arguments[0]];return [d.open,d.getBoundingClientRect().height]", i))
        before, opened, closed = states
        ok = not before[0] and opened[0] and opened[1] > before[1] + 10 and not closed[0]
        worked += ok
        if not ok:
            print("FOLD", js("return arguments[0].innerText", summary)[:60], states)
    tell(folded > 0 and worked == folded, f"{worked} of {folded} folded parts open and close with a click")
    js("const d=document.querySelector('details.script');d.open=true;d.scrollIntoView({block:'start',behavior:'instant'})")
    time.sleep(0.6)
    picture("5-transcript")
    js("const d=document.querySelector('details.skillfile');d.open=true;d.scrollIntoView({block:'start',behavior:'instant'})")
    time.sleep(0.6)
    picture("6-skill")
    js("scrollTo({top:0,behavior:'instant'})")
    time.sleep(0.4)
    press(js("return document.querySelector('.hero [data-watch]')"))
    moving = until("const m=document.querySelector('video');return m.currentTime>1&&!m.paused&&m.videoWidth>0", 20)
    print("FILM", json.dumps(js("const m=document.querySelector('video');return {at:m.currentTime,ready:m.readyState,paused:m.paused,wide:m.videoWidth,error:m.error?m.error.code:0}")))
    picture("8-film")
    tell(moving, "the film plays after one click")
    js("document.querySelector('video').pause()")
    js("document.querySelector('#install').scrollIntoView({behavior:'instant'})")
    time.sleep(0.6)
    picture("7-install")
finally:
    call("DELETE", S)
print("SAFARI", KIND, "faults", bad)
sys.exit(bad > 0)
