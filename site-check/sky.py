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
const done=arguments[arguments.length-1],hero=arguments[0].startsWith('.hero'),c=document.querySelector(arguments[0]);
const out={},attempt=(name,work)=>{try{out[name]=work()}catch(e){out[name]=e.name+': '+e.message}};
attempt('size',()=>[c.width,c.height,c.clientWidth,c.clientHeight]);
const read=()=>{
const gl=c.getContext('webgl2');
attempt('state',()=>gl?{lost:gl.isContextLost(),error:gl.getError(),buffer:[gl.drawingBufferWidth,gl.drawingBufferHeight]}:'no context');
attempt('card',()=>gl.getParameter((gl.getExtension('WEBGL_debug_renderer_info')||{UNMASKED_RENDERER_WEBGL:gl.RENDERER}).UNMASKED_RENDERER_WEBGL));
attempt('direct',()=>[.1,.5,.9].map(y=>{const a=new Uint8Array(4);gl.readPixels(c.width>>1,Math.floor(c.height*y),1,1,gl.RGBA,gl.UNSIGNED_BYTE,a);return [...a]}));
attempt('copied',()=>{const k=document.createElement('canvas');k.width=k.height=8;const x=k.getContext('2d');x.drawImage(c,0,0,8,8);return [...x.getImageData(4,4,1,1).data]});
done(out)};
dispatchEvent(new Event(hero?'resize':'scroll'));
if(hero)read();else requestAnimationFrame(read);"""


def pixels(where):
    return call("POST", S + "/execute/async", {"script": PIXELS, "args": [where]})


def corners(name):
    screen(name)
    return name


try:
    call("POST", S + "/window/rect", {"x": 0, "y": 0, "width": 1024, "height": 700})
    call("POST", S + "/url", {"url": ADDRESS.rsplit("/", 2)[0] + "/control.html"})
    time.sleep(3)
    print("CONTROL", json.dumps(js("return window.facts")), flush=True)
    corners("control")
    call("POST", S + "/url", {"url": ADDRESS})
    time.sleep(4)
    js(pathlib.Path(__file__).with_name("steps.js").read_text())
    print("HERO", json.dumps(pixels(".hero canvas")), flush=True)
    corners("hero")
    for step in ("day", "keys"):
        js("return stepLook.go(arguments[0])", step)
        time.sleep(1.5)
        print("AS IT IS", step, json.dumps(pixels(".dive canvas")), flush=True)
        corners(f"{step}-1-as-it-is")
        js("document.querySelector('.dive .hold').style.overflow='visible';document.querySelector('.hero').style.overflow='visible';dispatchEvent(new Event('scroll'))")
        time.sleep(1)
        corners(f"{step}-2-overflow")
        js("for(const c of document.querySelectorAll('.dive canvas,.hero canvas'))c.style.transform='translateZ(0)';dispatchEvent(new Event('scroll'))")
        time.sleep(1)
        corners(f"{step}-3-own-layer")
        js("document.querySelector('.dive .hold').style.overflow='';document.querySelector('.hero').style.overflow='';for(const c of document.querySelectorAll('.dive canvas,.hero canvas'))c.style.transform=''")
    js("scrollTo({top:document.querySelector('.dive').getBoundingClientRect().top+scrollY-300,behavior:'instant'})")
    time.sleep(1)
    wheel = subprocess.Popen([sys.argv[4]])
    for n in range(9):
        time.sleep(2)
        print("WHEEL", n, js("const b=document.querySelector('.dive').getBoundingClientRect();return Math.round(-100*b.top/(b.height-innerHeight))"), flush=True)
        screen(f"wheel-{n}")
    wheel.wait(30)
finally:
    call("DELETE", S)
