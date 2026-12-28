"""Does Safari draw the sky behind the four steps? sky.py <address> <picture folder> <name>"""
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


PIXELS = """
const done=arguments[arguments.length-1],c=document.querySelector(arguments[0]);
dispatchEvent(new Event(arguments[0].startsWith('.hero')?'resize':'scroll'));
const read=()=>{const k=document.createElement('canvas');k.width=8;k.height=8;const x=k.getContext('2d');x.drawImage(c,0,0,8,8);
const d=x.getImageData(0,0,8,8).data,row=(y)=>[...d.slice((y*8+4)*4,(y*8+4)*4+3)];const gl=c.getContext('webgl2');
done({size:[c.width,c.height,c.clientWidth,c.clientHeight],top:row(0),middle:row(4),bottom:row(7),error:gl&&gl.getError(),lost:gl&&gl.isContextLost(),card:gl&&gl.getParameter(gl.RENDERER)})};
if(arguments[0].startsWith('.hero'))read();else requestAnimationFrame(read);"""


def pixels(where):
    return call("POST", S + "/execute/async", {"script": PIXELS, "args": [where]})


try:
    call("POST", S + "/window/rect", {"x": 0, "y": 0, "width": 1024, "height": 700})
    call("POST", S + "/url", {"url": ADDRESS})
    time.sleep(4)
    js(pathlib.Path(__file__).with_name("steps.js").read_text())
    print("HERO", json.dumps(pixels(".hero canvas")), flush=True)
    screen("hero")
    for step in ("year", "day", "keys"):
        js("return stepLook.go(arguments[0])", step)
        time.sleep(1.5)
        screen(f"{step}-1-jump")
        print("JUMP", step, json.dumps(pixels(".dive canvas")), flush=True)
        time.sleep(0.5)
        screen(f"{step}-2-drawn-again")
        for n in range(20):
            js("scrollBy({top:arguments[0],behavior:'instant'})", 4 if n % 2 else -4)
        time.sleep(0.5)
        screen(f"{step}-3-many-scrolls")
    js("scrollTo({top:document.querySelector('.dive').getBoundingClientRect().top+scrollY-300,behavior:'instant'})")
    time.sleep(1)
    wheel = subprocess.Popen([sys.argv[4]])
    for n in range(9):
        time.sleep(2)
        p = js("const d=document.querySelector('.dive'),b=d.getBoundingClientRect();return -b.top/(b.height-innerHeight)")
        screen(f"wheel-{n}")
        print("WHEEL", n, round(p, 2), flush=True)
    wheel.wait(30)
finally:
    call("DELETE", S)
