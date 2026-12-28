"""Does Chrome's start option --disable-updater-scheduler keep Google's updater away? One round on a fresh Mac, one made-up page."""
import http.server, os, pathlib, plistlib, shutil, signal, subprocess, sys, tempfile, threading, time, traceback

if os.environ.get("CLOUD_JOB") != "1" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for cloud Macs. Nothing was opened.")
ROUND, SECONDS, OUT = sys.argv[1], int(sys.argv[2]), pathlib.Path(sys.argv[3])
if ROUND not in ("without", "with", "other-owner"):
    sys.exit("Unknown round. Nothing was opened.")
OPTION, LONGEST, PATIENCE, SIZE = "--disable-updater-scheduler", 240, 120, 200_000
HERE, HOME, BEGAN = pathlib.Path(__file__).resolve().parent, pathlib.Path.home(), time.time()
CHROME = pathlib.Path("/Applications/Google Chrome.app")
MAIN = str(CHROME / "Contents/MacOS/Google Chrome")
FOLDERS = [(top / name, deep) for top in (HOME / "Library", pathlib.Path("/Library"))
           for name, deep in (("LaunchAgents", 1), ("LaunchDaemons", 1), ("Google", 2), ("Application Support/Google", 2))]
UPDATER = ("googleupdater", "google.keystone", "googlesoftwareupdate.bundle", "googlesoftwareupdateagent")
notes, asked = [], []


def note(*words):
    notes.append(f"{time.time() - BEGAN:6.1f} " + " ".join(str(word) for word in words))


def run(*command, limit=30):
    try:
        done = subprocess.run([str(word) for word in command], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit)
        return done.returncode, (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return None, f"no answer in {limit} s"


def names():
    found = set()
    for folder, deep in FOLDERS:
        try:
            level = [folder] if folder.is_dir() else []
            for _ in range(deep):
                level = [one for each in level if each.is_dir() and not each.is_symlink() for one in each.iterdir()]
                found |= {str(one).replace(str(HOME), "~") for one in level}
        except OSError as error:
            note("COULDN'T LOOK", folder, repr(error))
    return found


def programs():
    code, said = run("/bin/ps", "-axww", "-o", "pid=,user=,args=", limit=10)
    if code != 0 or not said:
        raise RuntimeError("macOS doesn't give the list of programs")
    return [line.strip() for line in said.splitlines()]


def is_updater(text):
    return any(word in text.lower() for word in UPDATER)


def updaters():
    found = {"as " + line.split(None, 1)[1][:200] for line in programs() if is_updater(line) or "/Updater.app/" in line}
    return found | {"job " + line.split()[-1] for line in run("/bin/launchctl", "list")[1].splitlines() if "google" in line.lower() and "com.google.Chrome" not in line}


def version():
    with open(CHROME / "Contents/Info.plist", "rb") as file:
        return plistlib.load(file)["CFBundleShortVersionString"]


class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        asked.append((self.path, time.time()))
        body = b"<!doctype html><title>Made-up page</title><h1>Made-up page for a test</h1>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def main():
    note("MACOS", run("/usr/bin/sw_vers", "-productVersion")[1], "CHROME", version(), "ROUND", ROUND, SECONDS, "s")
    note("CHROME BELONGS TO", CHROME.stat().st_uid, "| this account is", os.geteuid(), "| administrator:", "admin" in run("/usr/bin/id", "-Gn")[1].split())
    note("DOWNLOAD MARK before:", run("/usr/bin/xattr", "-p", "com.apple.quarantine", CHROME)[0] == 0)
    run("/usr/bin/sudo", "-n", "/usr/bin/xattr", "-dr", "com.apple.quarantine", CHROME, limit=120)
    marked = run("/usr/bin/xattr", "-p", "com.apple.quarantine", CHROME)[0] == 0
    note("DOWNLOAD MARK after:", marked)
    if marked:
        note("RESULT", ROUND, SECONDS, "NOTHING PROVEN, macOS would hold Chrome's first start")
        return
    before, running = names(), updaters()
    note("BEFORE", sorted(before), "| updater running:", sorted(running) or "no")
    if CHROME.stat().st_uid != os.geteuid():
        note("RESULT", ROUND, SECONDS, "NOTHING PROVEN, Chrome doesn't belong to this account at the start")
        return
    fresh = not any(is_updater(name) for name in before) and not running
    if not fresh:
        note("RESULT", ROUND, SECONDS, "NOTHING PROVEN, an updater was there before")
        return
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Page)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    profile = pathlib.Path(tempfile.mkdtemp(prefix="option-", dir="/private/tmp")) / "chrome-profile-1"
    profile.mkdir(mode=0o700)
    options = [f"--user-data-dir={profile}", "--remote-debugging-port=0", "--use-mock-keychain", "--no-first-run", "--no-default-browser-check", "--disable-sync", "--disable-background-networking", "--disable-component-update",
               "--host-resolver-rules=MAP * 127.0.0.1", "--disable-features=MediaRouter,DialMediaRouteProvider", "--disable-default-apps", "--mute-audio", "--window-position=0,30", "--window-size=1020,700",
               f"--log-net-log={profile}/network.json", "--net-log-capture-mode=IncludeSensitive"]
    if ROUND == "with":
        options.append(OPTION)

    def chrome():
        return [int(line.split()[0]) for line in programs() if MAIN + " " in line and f"--user-data-dir={profile}" in line]

    def pages():
        return [when for path, when in asked if path == "/"]

    seen, opened, looks, gone = {}, None, 0, 0

    def look():
        for one in (names() - before) | {"RUNNING " + text for text in updaters()}:
            if one not in seen:
                seen[one] = round(time.time() - opened, 1) if opened else -1
                note("NEW after", seen[one], "s:", one)

    try:
        said = run("/usr/bin/open", "-na", "Google Chrome", "--args", *options, f"http://127.0.0.1:{server.server_address[1]}/")
        for _ in range(240):
            if chrome():
                break
            time.sleep(0.25)
        else:
            raise RuntimeError("Chrome didn't open: " + said[1][:200])
        note("OPEN, macOS said:", said[0], said[1][:200])
        line = next(line for line in programs() if MAIN + " " in line and f"--user-data-dir={profile}" in line)
        note("OPEN, the option is in its command line:", OPTION in line.split())
        if (OPTION in line.split()) != (ROUND == "with"):
            raise RuntimeError("the option isn't as planned")
        began = time.time()
        while not pages() and time.time() - began < PATIENCE:
            time.sleep(0.1)
        if not pages():
            note("WHERE IT HANGS", run("/usr/bin/sample", chrome()[0], "2", "-mayDie")[1][:6000])
            note("RESULT", ROUND, SECONDS, f"NOTHING PROVEN, Chrome opened no page in {PATIENCE} s")
            return
        opened = pages()[0]
        note("FIRST PAGE after", round(opened - began, 1), "s, the time counts from here")
        if ROUND == "other-owner":
            code, words = run("/usr/bin/sudo", "-n", "/usr/sbin/chown", "599", CHROME)
            note("CHROME BELONGS TO", CHROME.stat().st_uid, "since", round(time.time() - opened, 1), "s after the first page", words[:200])
            if CHROME.stat().st_uid != 599 or time.time() - opened > 10:
                raise RuntimeError("the owner wasn't changed in time")
        while time.time() - opened < SECONDS or ROUND == "without" and time.time() - opened < LONGEST and not any(map(is_updater, seen)):
            looks += 1
            gone += not chrome()
            look()
            time.sleep(2)
        lasted = round(time.time() - opened, 1)
    finally:
        for hard in (signal.SIGTERM, signal.SIGKILL):
            for number in chrome():
                try:
                    os.kill(number, hard)
                except ProcessLookupError:
                    pass
            for _ in range(40):
                if not chrome():
                    break
                time.sleep(0.25)
    left = chrome()
    for _ in range(10):
        look()
        time.sleep(2)
    shutil.rmtree(profile.parent, ignore_errors=True)
    updater, other = sorted(one for one in seen if is_updater(one)), sorted(one for one in seen if not is_updater(one))
    note("CHROME open", lasted, "s,", looks, "looks, not running in", gone, "of them, still running at the end:", left or "no", "| page asked for", len(pages()), "times | version after:", version())
    sound = not gone and not left and len(pages()) > 0
    note("NEW, updater:", updater or "nothing")
    note("NEW, other:", other or "nothing")
    note("RESULT", ROUND, SECONDS, "UPDATER CAME" if updater else "NO UPDATER" if sound else "NOTHING PROVEN, Chrome wasn't open the whole time or showed no page")


def seal():
    with tempfile.TemporaryDirectory(dir="/private/tmp") as folder:
        text, sealed = "\n".join(notes).encode()[:SIZE], pathlib.Path(folder) / "result.sealed"
        plain = pathlib.Path(folder) / "result.txt"
        plain.write_bytes(text + b"\n" * (SIZE - len(text)))
        if run("/usr/bin/openssl", "smime", "-encrypt", "-binary", "-aes256", "-outform", "DER", "-in", plain, "-out", sealed, HERE / "lock.pem", limit=120)[0]:
            return False
        OUT.mkdir(parents=True, exist_ok=True)
        shutil.move(str(sealed), str(OUT / "result.sealed"))
        return True


def too_long(*_):
    raise TimeoutError("over the time limit")


signal.signal(signal.SIGALRM, too_long)
signal.alarm(SECONDS + 330 + PATIENCE)
try:
    main()
except BaseException:
    note("STOPPED, NOTHING PROVEN", traceback.format_exc()[-2000:])
signal.alarm(0)
done = seal()
print("DONE" if done else "NOT SEALED", flush=True)
sys.exit(0 if done else 1)
