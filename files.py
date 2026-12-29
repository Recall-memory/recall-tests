import http.server, json, os, pathlib, plistlib, re, secrets, shutil, signal, subprocess, sys, threading, time, traceback

BROWSERS = {
    "edge": ("https://go.microsoft.com/fwlink/?linkid=2093504", "UBF8T346G9", "com.microsoft.edgemac", "Microsoft Edge.app"),
    "brave": ("https://referrals.brave.com/latest/Brave-Browser-arm64.dmg", "KL8N8XSYF4", "com.brave.Browser", "Brave Browser.app"),
}
PLAIN, KEYS = ["--no-first-run", "--no-default-browser-check"], ["--use-mock-keychain"]
KINDS = {"edge": ("edge", PLAIN + KEYS), "edge-keychain": ("edge", PLAIN), "brave": ("brave", PLAIN + KEYS),
         "brave-no-update": ("brave", PLAIN + KEYS + ["--disable-brave-update"]), "brave-keychain": ("brave", PLAIN)}
HOME = pathlib.Path.home()
MAC = [pathlib.Path(name) for name in ("/Applications", "/Library/Application Support", "/Library/LaunchAgents", "/Library/LaunchDaemons", "/Library/PrivilegedHelperTools",
                                       "/Library/Preferences", "/Library/Caches", "/Library/Logs", "/Users/Shared")]
OWN = [HOME / "Library" / name for name in ("Application Support", "LaunchAgents", "Caches", "Preferences", "HTTPStorages", "WebKit", "Cookies", "Saved Application State", "Logs")] + [HOME / "Applications"]
MAKERS = {"edge": re.compile(r"microsoft|(?<!knowl)edge|chromium|omaha", re.I), "brave": re.compile(r"brave|sparkle|chromium|omaha", re.I)}
NEAR = {"edge": re.compile(r"(?<!knowl)edge", re.I), "brave": re.compile(r"brave", re.I)}
INSTALLED = {"edge": pathlib.Path("/Applications/Microsoft Edge.app"), "brave": pathlib.Path("/Applications/Brave Browser.app")}
SIDE = {"edge": [], "brave": [HOME / "Library/Application Support/Google"]}
STRICT = ("/Applications", "/Library/LaunchAgents", "/Library/LaunchDaemons", "/Library/PrivilegedHelperTools", "/Users/Shared")
NOISE = re.compile(r"/com\.apple\.|/DiagnosticReports|/Library/Logs/|\.DS_Store")
ASKING = re.compile(r"SecurityAgent|coreauth|UserNotificationCenter|universalAccessAuthWarn|CoreServicesUIAgent|Installer", re.I)
CONTROL, CLOSED, LATER, OTHER, THIRD = "example.page.control", "example.page.closed", "example.page.later", "pagetwo", "pagethree"
FIRST, SECOND, AFTER = (int(os.environ.get(name, usual)) for name, usual in (("FIRST", 900), ("SECOND", 300), ("AFTER", 120)))
LIMIT = FIRST + SECOND + AFTER + 1300
BEGAN = time.time()


class OverTime(Exception):
    pass



def say(kind, **more):
    print(json.dumps({"s": round(time.time() - BEGAN), "kind": kind, **more}, ensure_ascii=False), flush=True)


def run(*command, limit=60, words=True):
    try:
        done = subprocess.run([str(word) for word in command], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit, cwd="/")
        return done.returncode, (done.stdout + done.stderr if words else done.stdout).strip()
    except (subprocess.TimeoutExpired, PermissionError):
        return None, ""


def as_root(*command, limit=60):
    return run("/usr/bin/sudo", "-n", "/usr/bin/perl", "-e", "alarm shift; exec @ARGV", limit, *command, limit=limit + 15, words=False)


def where(problem):
    return {"problem": type(problem).__name__, "lines": [row.lineno for row in traceback.extract_tb(problem.__traceback__)]}


def names(places, deep=3):
    found, closed = set(), set()

    found.update(str(place) for place in places if os.path.lexists(place))

    def walk(folder, left):
        try:
            entries = list(os.scandir(folder))
        except FileNotFoundError:
            return
        except OSError:
            closed.add(str(folder))
            return
        for entry in entries:
            found.add(entry.path)
            if left > 1 and entry.is_dir(follow_symlinks=False) and not entry.name.endswith(".app"):
                walk(entry.path, left - 1)

    for place in places:
        walk(place, deep)
    return found, closed


def listed():
    mac, closed_mac = names(MAC)
    temporary = run("/usr/bin/getconf", "DARWIN_USER_TEMP_DIR", words=False)[1]
    own, closed_own = names(OWN + ([pathlib.Path(os.path.realpath(temporary)).parent] if temporary else []))
    top = names([HOME / "Library"], 1)[0] | names([HOME / "Library" / name for name in ("Containers", "Group Containers", "Application Scripts")], 1)[0]
    return {"mac": mac, "own": own | top, "closed": closed_mac | closed_own}


def topmost(paths):
    kept = []
    for path in sorted(paths):
        if not any(path.startswith(one + "/") for one in kept):
            kept.append(path)
    return kept


def under(path, places):
    path, places = os.path.realpath(path), [os.path.realpath(place) for place in places]
    return any(path == place or path.startswith(place + "/") for place in places)


def fresh(before, after, maker):
    new = {place: {path for path in after[place] - before[place] if not under(path, before["closed"])} for place in ("mac", "own")}
    usual = lambda path: bool(NOISE.search(path)) or path.startswith(("/private/var/folders/", "/var/folders/"))
    gone = (before["mac"] | before["own"]) - after["mac"] - after["own"]
    return {"mac": topmost(new["mac"]), "own": topmost(new["own"]), "maker": topmost(path for path in new["own"] if maker.search(path)),
            "new agents": sorted(path for path in new["own"] if "/Library/LaunchAgents/" in path and path.endswith(".plist") and maker.search(path)), "others": topmost(path for path in new["own"] if not maker.search(path) and not usual(path)), "gone": topmost(path for path in gone if not usual(path)),
            "newly closed": sorted(path for path in after["closed"] - before["closed"] if not usual(path) or maker.search(path)), "mac that counts": sorted(topmost(path for path in new["mac"] if maker.search(path) or path.startswith(tuple(place + "/" for place in STRICT)) or not NOISE.search(path)))}


def keychain():
    code, words = run("/usr/bin/security", "dump-keychain")
    return None if code != 0 else sorted(re.findall(r'(?:0x00000007 <blob>|"svce"<blob>)="([^"]*)"', words))


def more_of(now, before):
    left = list(before)
    return [one for one in now if not (one in left and left.remove(one) is None)]


def services():
    code, words = run("/bin/launchctl", "list")
    mine = {row.split("\t")[-1] for row in words.splitlines()[1:]} if code == 0 else None
    code, words = run("/bin/launchctl", "print", "system")
    whole = set(re.findall(r"^\s+\S+\s+\S+\s+(\S+)$", words, re.M)) if code == 0 else None
    return mine, whole


def processes():
    rows = []
    code, words = run("/bin/ps", "-axo", "pid=,uid=,comm=", words=False)
    for row in words.splitlines() if code == 0 else []:
        parts = row.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            rows.append((int(parts[0]), int(parts[1]), parts[2]))
    return rows


def verdict(facts):
    bad = [name for name, found in facts.items() if name != "complete" and found]
    missing = [name for name, good in facts["complete"].items() if not good]
    return {"result": "differs" if bad else "unclear" if missing else "same as before", "differs": bad, "not complete": missing}


def asking(owners, before):
    return sorted(name for name in owners if ASKING.search(name) and name not in before)


def elsewhere(now, before, folder, maker):
    if not now or not before:
        return []
    listed_now = {path for found in now.values() if isinstance(found, list) for path in found}
    listed_before = {path for found in before.values() if isinstance(found, list) for path in found}
    return sorted({path for path in listed_now if path.startswith(str(folder) + "/") or (path not in listed_before and maker.search(path))} | ({now["default"]} - {before["default"]}))


class Pages(http.server.BaseHTTPRequestHandler):
    asked = 0

    def do_GET(self):
        if self.path.startswith("/p/"):
            Pages.asked += 1
        body = f"<!doctype html><meta charset=utf-8><title>Page {self.path}</title><h1>Page {self.path}</h1>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass

    def log_message(self, *_):
        pass


class Look:
    def __init__(self, tools):
        self.tools, self.owners, self.failed, self.row, self.good, self.ends = tools, {}, 0, 0, 0, threading.Event()
        self.thread = threading.Thread(target=self.watch, daemon=True)

    def watch(self):
        while not self.ends.is_set():
            code, words = run(self.tools / "known", "windows", limit=20, words=False)
            try:
                found = json.loads(words)
                if not found["answered"]:
                    raise ValueError
                for owner in found["owners"]:
                    self.owners.setdefault(owner, round(time.time() - BEGAN))
                self.row, self.good = 0, time.time()
            except Exception:
                self.row += 1
                self.failed = max(self.failed, self.row)
            self.ends.wait(3)


def signed(app, original, team):
    told = {}
    rule = f'-R=anchor apple generic and certificate leaf[subject.OU] = "{team}"'

    def ask(name, kind, *how):
        code, words = run("/usr/bin/codesign", "--verify", "--deep", *how, app if name == "copy" else original, limit=300)
        told[f"{name} {kind}"] = [code, sorted({re.sub(r" found on .*", "", row.split(": ", 1)[-1])[:160] for row in words.splitlines()})[:4]]
        return code == 0

    first = ask("copy", "strict", "--strict")
    if not first and any("com.apple.FinderInfo" in row or "Finder information" in row for row in told["copy strict"][1]):
        ask("original", "strict", "--strict")
        run("/usr/bin/xattr", "-dr", "com.apple.FinderInfo", app, limit=300)
        told["Finder marks taken off the copy"] = True
        first = ask("copy", "strict again", "--strict")
    return all([first, ask("copy", "plain", rule), ask("original", "plain", rule)]), told


def fetch(browser, folder):
    address, team, _, called = BROWSERS[browser]
    packed, opened = folder / "packed", folder / "open"
    code, words = run("/usr/bin/curl", "-fsSL", "--retry", "3", "-o", packed, address, limit=400)
    if browser == "edge":
        run("/usr/sbin/pkgutil", "--expand-full", packed, opened, limit=400)
        found = next(opened.rglob(called))
    else:
        opened.mkdir()
        run("/usr/bin/hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", opened, packed, limit=200)
        found = opened / called
    app = folder / called
    run("/usr/bin/ditto", found, app, limit=300)
    good, told = signed(app, found, team)
    if browser == "brave":
        run("/usr/bin/hdiutil", "detach", opened, limit=60)
    else:
        shutil.rmtree(opened)
    packed.unlink()
    signer = re.search(r"TeamIdentifier=(\S+)", run("/usr/bin/codesign", "-dv", "--verbose=2", app)[1])
    owners = {os.lstat(os.path.join(at, name)).st_uid for at, folders, files in os.walk(app) for name in folders + files} | {app.stat().st_uid}
    version = plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
    say("BROWSER", browser=browser, version=version, macos=run("/usr/bin/sw_vers", "-productVersion")[1], signed=good, told=told, owned_by_us=owners == {os.getuid()})
    if not good or not signer or signer[1] != team or owners != {os.getuid()}:
        raise RuntimeError("not signed by its maker, or not ours")
    return app


def made_app(tools, place, name, bundle):
    inside = place / f"{name}.app/Contents/MacOS"
    inside.mkdir(parents=True)
    shutil.copy(tools / "known", inside / "control")
    (inside.parent / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle, "CFBundleName": name, "CFBundleExecutable": "control", "CFBundlePackageType": "APPL", "CFBundleVersion": "1",
                                                              "CFBundleURLTypes": [{"CFBundleURLName": "Web", "CFBundleURLSchemes": ["http", "https"]}]}))
    run("/usr/bin/codesign", "-s", "-", inside.parent.parent)
    run("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", "-f", inside.parent.parent)


def other_account(name):
    code, _ = as_root("/usr/sbin/sysadminctl", "-addUser", name, "-password", secrets.token_urlsafe(18), limit=120)
    as_root("/usr/sbin/createhomedir", "-c", "-u", name, limit=120)
    number, groups = run("/usr/bin/id", "-u", name, words=False)[1], run("/usr/bin/id", "-Gn", name, words=False)[1].split()
    say("OTHER ACCOUNT", name=name, made=code == 0 and number.isdigit(), ordinary="admin" not in groups)
    return int(number) if code == 0 and number.isdigit() and "admin" not in groups else None


def apps(tools, bundle, other=None, name=OTHER):
    ask = [tools / "known", "apps", bundle, CONTROL, CLOSED, LATER]
    words = (as_root("/bin/launchctl", "asuser", other, "/usr/bin/sudo", "-n", "-H", "-u", name, *ask) if other else run(*ask, limit=90, words=False))[1]
    try:
        found = json.loads(words.splitlines()[-1])
    except (ValueError, IndexError):
        return None
    return found if found["account"] == (other or os.getuid()) else None


def pictures_of(accounts):
    found = set()
    for name in accounts:
        words = run("/usr/bin/dscl", ".", "-read", f"/Users/{name}", "GeneratedUID", words=False)[1]
        number = re.fullmatch(r"GeneratedUID: ([0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12})", words)
        if number:
            found.add(f"/Library/Caches/Desktop Pictures/{number[1]}")
    return found


def without(new, ours):
    return {**new, **{key: [path for path in new[key] if path not in ours] for key in ("mac", "mac that counts", "newly closed")}}


def side(browser, new):
    found = {}
    for path in SIDE[browser]:
        if str(path) in new["others"]:
            inside = [os.path.join(at, name) for at, folders, files in os.walk(path) for name in folders + files]
            files = [one for one in inside if not os.path.isdir(one) or os.path.islink(one)]
            found[str(path)] = {"inside": sorted(inside)[:40], "only empty folders": not files}
    return found


def installed_before(browser):
    app = INSTALLED[browser]
    if not os.path.lexists(app):
        return None
    version = plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
    running = [number for number, _, path in processes() if under(path, [app])]
    for number in running:
        as_root("/bin/kill", "-KILL", number, limit=10)
    code, _ = as_root("/bin/rm", "-rf", str(app), limit=120)
    say("INSTALLED BEFORE", path=str(app), version=version, running=len(running), removed=code == 0 and not os.path.lexists(app))
    return version


def settled(tools, bundle, other, ready, seconds=150, name=OTHER):
    until, last = time.time() + seconds, None
    while time.time() < until:
        found = apps(tools, bundle, other, name)
        if found and ready(found) and found == last:
            return found
        last = found
        time.sleep(5)
    return None


def ours(folder, new_places):
    return [(number, path) for number, account, path in processes() if account == os.getuid() and number != os.getpid() and under(path, [folder, *new_places])]


def end(folder, new_places):
    for hard in (signal.SIGTERM, signal.SIGKILL):
        for number, _ in ours(folder, new_places):
            try:
                os.kill(number, hard)
            except ProcessLookupError:
                pass
        until = time.time() + 15
        while ours(folder, new_places) and time.time() < until:
            time.sleep(0.5)
    return len(ours(folder, new_places))


def session(app, options, folder, port, seconds, before, turn, maker):
    asked, ends, steps = Pages.asked, time.time() + seconds, [30, 300, 600]
    began, page = time.time(), 0
    while time.time() < ends:
        page += 1
        run("/usr/bin/open", "-na", app, "--args", *options, f"--user-data-dir={folder}/profile", f"http://localhost:{port}/p/{turn}-{page}", limit=40)
        time.sleep(min(30, max(1, ends - time.time())))
        while steps and time.time() - began >= steps[0]:
            steps.pop(0)
            now = fresh(before, listed(), maker)
            say("SO FAR", turn=turn, seconds=round(time.time() - began), mac=now["mac"], own=now["maker"])
    say("RAN", turn=turn, seconds=round(time.time() - began), pages=Pages.asked - asked, still_running=bool(ours(folder, [])))
    return Pages.asked - asked >= max(1, page // 2) and bool(ours(folder, []))


def remove(path):
    try:
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path)
        else:
            os.unlink(path)
        return "removed"
    except OSError as problem:
        return type(problem).__name__


def main(kind, tools):
    if os.environ.get("CLOUD_JOB") != "1" or run("/usr/sbin/sysctl", "-n", "kern.hv_vmm_present")[1] != "1":
        sys.exit("Only for cloud Macs. Nothing was opened.")
    if os.environ.get("GITHUB_ACTIONS") != "true" or HOME.name != "runner":
        sys.exit("Only for a Mac that is thrown away afterwards.")
    browser, options = KINDS[kind]
    maker, bundle, tools, complete = MAKERS[browser], BROWSERS[browser][2], pathlib.Path(tools), {}
    had = installed_before(browser)
    number = other_account(OTHER)
    complete["other account"] = number is not None
    folder, closed = HOME / "page-folder", HOME / "page-closed"
    for one in (folder, closed):
        one.mkdir(mode=0o700)
    made_app(tools, pathlib.Path("/Applications"), "Page Control", CONTROL)
    made_app(tools, closed, "Page Closed", CLOSED)
    app = fetch(browser, folder)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    theirs = settled(tools, bundle, number, lambda found: found[CONTROL]) if number else None
    mine = settled(tools, bundle, None, lambda found: found[CLOSED])
    say("CONTROL", own=mine, other=theirs)
    complete["other account sees the control"] = bool(theirs)
    complete["own account sees the closed one"] = bool(mine)
    complete["other account doesn't see the closed one"] = bool(theirs) and not theirs[CLOSED]
    before, chain, (agents, whole) = listed(), keychain(), services()
    near = NEAR[browser]
    all_before = [path for path in before["mac"] | before["own"] if "/Caches/Homebrew/" not in path]
    there = topmost(path for path in all_before if near.search(path))
    say("BEFORE", browser_installed_before=had, maker=there, more_of_the_maker=topmost(path for path in all_before if maker.search(path) and not near.search(path)), entries=len(before["mac"]) + len(before["own"]), closed=sorted(before["closed"]), services=[name for name in sorted((agents or set()) | (whole or set())) if maker.search(name)])
    complete["nothing of the maker before"] = not there
    complete["main folders open"] = not before["closed"] & {str(place) for place in [*MAC, *OWN]}
    made = [HOME / "Library/Application Support/Page Microsoft Brave Test", pathlib.Path("/Users/Shared/Page Test")]
    for one in made:
        one.mkdir()
    found = fresh(before, listed(), maker)
    complete["the list finds something new"] = str(made[0]) in found["maker"] and str(made[1]) in found["mac that counts"]
    for one in made:
        one.rmdir()
    look = Look(tools)
    look.thread.start()
    time.sleep(8)
    windows = set(look.owners)
    complete["no question before"] = not asking(look.owners, set())
    try:
        port = server.server_address[1]
        complete["first start"] = session(app, options, folder, port, FIRST, before, 1, maker)
        complete["quit"] = end(folder, []) == 0
        complete["second start"] = session(app, options, folder, port, SECOND, before, 2, maker)
    except Exception as problem:
        complete["both starts"] = False
        say("BROKE OFF", **where(problem))
    signal.alarm(AFTER + 1100)
    new, now, (agents_now, whole_now) = fresh(before, listed(), maker), keychain(), services()
    theirs_now, mine_now = number and apps(tools, bundle, number), apps(tools, bundle)
    say("NEW", **new, services=sorted((agents_now or set()) - (agents or set())), services_mac=sorted((whole_now or set()) - (whole or set())), keychain=more_of(now or [], chain or []))
    say("KNOWN", own=mine_now, other=theirs_now)
    later = pathlib.Path("/Applications/Page Later.app")
    made_app(tools, later.parent, "Page Later", LATER)
    noticed = bool(number and settled(tools, bundle, number, lambda found: found[LATER], 30))
    third = other_account(THIRD)
    fresh_account = settled(tools, bundle, third, lambda found: found[LATER] and found[CONTROL], name=THIRD) if third else None
    complete["a new account sees both apps"] = bool(fresh_account) and not fresh_account[CLOSED]
    in_new = sorted({path for found in (fresh_account or {}).values() for path in (found if isinstance(found, list) else [found]) if isinstance(path, str) and (path.startswith(str(folder) + "/") or near.search(path))})
    say("NEW ACCOUNT", known=fresh_account, older_account_noticed_the_later_app=noticed)
    shutil.rmtree(later)
    beside = side(browser, new)
    say("BESIDE", found=beside)
    places = new["maker"] + [path for path, how in beside.items() if how["only empty folders"]]
    for path in new["new agents"]:
        say("SERVICE", path=path, ended=run("/bin/launchctl", "bootout", f"gui/{os.getuid()}", path)[0])
    still = end(folder, places)
    results = {str(path): remove(path) for path in [*places, folder]}
    say("REMOVED", results=results, still_running=still)
    time.sleep(AFTER)
    last, late, (agents_late, whole_late) = fresh(before, listed(), maker), keychain(), services()
    pictures = pictures_of((OTHER, THIRD))
    made_by_us = sorted(pictures & {*last["mac"], *last["newly closed"]})
    last = without(last, pictures)
    mine_late, theirs_late = apps(tools, bundle), number and apps(tools, bundle, number)
    watching = look.thread.is_alive() and time.time() - look.good < 60
    look.ends.set()
    look.thread.join(30)
    say("WINDOWS", before=sorted(windows), owners=look.owners, failed_in_a_row=look.failed)
    say("AFTER", **last, pictures_of_the_accounts_made_here=made_by_us, services=sorted((agents_late or set()) - (agents or set())), own_known=mine_late, other_known=theirs_late, keychain=more_of(late or [], chain or []))
    complete["lists of services"] = None not in (agents, whole, agents_now, whole_now, agents_late, whole_late)
    complete["keychain list"] = None not in (chain, now, late)
    complete["windows watched"] = watching and look.failed < 3 and any(maker.search(name) for name in look.owners)
    complete["no folder closed later"] = not new["newly closed"] and not last["newly closed"]
    complete["own account knew it"] = bool(mine_now and any(path.startswith(str(folder)) for path in mine_now[bundle] + mine_now["web"]))
    complete["both accounts answered"] = None not in (theirs, theirs_now, theirs_late, mine_now, mine_late)
    complete["nothing else new at the end"] = not last["others"]
    complete["process list"] = bool(processes())
    service = lambda later, first: sorted(name for name in (later or set()) - (first or set()) if maker.search(name))
    keys = [name for name in more_of(now or [], chain or []) + more_of(late or [], chain or []) if maker.search(name) or "Safe Storage" in name]
    running = [path for _, _, path in processes() if under(path, [folder, *places]) or (maker.search(path) and "page-folder" in path)]
    facts = {"new for the whole Mac": sorted({*new["mac that counts"], *last["mac that counts"], *service(whole_now, whole), *service(whole_late, whole)}), "new keychain items": keys, "asked": asking(look.owners, windows),
             "known in a new account": in_new, "known in the other account": elsewhere(theirs_now, theirs, folder, maker) + elsewhere(theirs_late, theirs, folder, maker), "default changed": any(mine and one and mine["default"] != one["default"] for one in (mine_now, mine_late)),
             "left": last["maker"] + service(agents_late, agents) + [path for path in results if os.path.lexists(path)], "something is gone": last["gone"], "still running": running or still, "complete": complete}
    say("RESULT", browser=kind, installed_before=had or "none", **verdict(facts), complete=complete, facts={name: found for name, found in facts.items() if name != "complete" and found},
        new_in_own_account=new["maker"] + list(beside), others_new_at_the_end=last["others"], removal="complete" if not facts["left"] and not facts["still running"] and not facts["something is gone"] else "not complete", own_still_knows=elsewhere(mine_late, mine, folder, maker))


def too_long(*_):
    raise OverTime("over the time limit")


def check():
    ran = 0

    def same(found, wanted):
        nonlocal ran
        ran += 1
        if found != wanted:
            sys.exit(f"check {ran}: {found!r} instead of {wanted!r}")

    same(topmost({"/a/b", "/a/b/c", "/a/bc", "/a"}), ["/a"])
    same(topmost({"/a/b/c", "/a/b", "/a/bc"}), ["/a/b", "/a/bc"])
    maker = MAKERS["edge"]
    old = {"mac": {"/L/x"}, "own": {"/o/y"}, "closed": {"/c"}}
    new = {"mac": {"/L/x", "/L/x/Edge", "/Library/Caches/com.apple.x", "/Library/LaunchAgents/com.apple.x"}, "own": {"/o/Library/LaunchAgents", "/o/Library/LaunchAgents/com.microsoft.x.plist", "/c/Edge", "/o/Knowledge"}, "closed": {"/c", "/z"}}
    same(fresh(old, new, maker), {"mac": ["/L/x/Edge", "/Library/Caches/com.apple.x", "/Library/LaunchAgents/com.apple.x"], "own": ["/o/Knowledge", "/o/Library/LaunchAgents"], "maker": ["/o/Library/LaunchAgents/com.microsoft.x.plist"],
                                  "new agents": ["/o/Library/LaunchAgents/com.microsoft.x.plist"], "others": ["/o/Knowledge", "/o/Library/LaunchAgents"], "gone": ["/o/y"], "newly closed": ["/z"], "mac that counts": ["/L/x/Edge", "/Library/LaunchAgents/com.apple.x"]})
    same(without({"mac": ["/a", "/b"], "mac that counts": ["/b"], "newly closed": ["/b"], "own": ["/b"]}, {"/b"}), {"mac": ["/a"], "mac that counts": [], "newly closed": [], "own": ["/b"]})
    same([bool(maker.search(name)) for name in ("Knowledge", "com.apple.knowledge-agent", "EdgeUpdater", "Microsoft")], [False, False, True, True])
    same(asking({"SecurityAgent": 5, "Dock": 1, "Installer": 1}, {"Installer"}), ["SecurityAgent"])
    known = {"web": ["/a"], "x": [], "default": "/a", "account": 5}
    same(elsewhere(known, known, "/f", maker), [])
    same(elsewhere({**known, "x": ["/f/Edge.app"]}, known, "/f", maker), ["/f/Edge.app"])
    same(elsewhere({**known, "x": ["/Applications/Other.app"]}, known, "/f", maker), [])
    same(elsewhere({**known, "x": ["/z/Microsoft Edge.app"]}, known, "/f", maker), ["/z/Microsoft Edge.app"])
    same(elsewhere({**known, "default": "/b"}, known, "/f", maker), ["/b"])
    same(more_of(["a", "a", "b"], ["a"]), ["a", "b"])
    answers = []

    def signature(*codes):
        nonlocal answers
        answers = [(code, "x: resource fork, Finder information, or similar detritus not allowed" if code else "") for code in codes]
        return signed("A", "B", "T")[0]

    real = globals()["run"]
    globals()["run"] = lambda *command, **_: (0, "") if "xattr" in command[0] else answers.pop(0)
    for codes, wanted in (((0, 0, 0), True), ((1, 1, 0, 0, 0), True), ((1, 1, 1, 0, 0), False), ((0, 1, 0), False), ((0, 0, 1), False)):
        same(signature(*codes), wanted)
        same(answers, [])
    globals()["run"] = real
    good = {"new for the whole Mac": [], "left": [], "asked": [], "complete": {"x": True}}
    same(verdict(good)["result"], "same as before")
    same(verdict({**good, "complete": {"x": False}})["result"], "unclear")
    for name in ("new for the whole Mac", "left", "asked"):
        same(verdict({**good, name: ["/L"]})["result"], "differs")
    try:
        too_long()
    except OSError:
        same("the time limit", "caught by a list")
    except OverTime:
        same(True, True)
    print(f"CHECKS: {ran} ran, 0 failed")


if __name__ == "__main__":
    if sys.argv[1:] == ["check"]:
        check()
    elif len(sys.argv) == 4 and sys.argv[1] == "run" and sys.argv[2] in KINDS:
        signal.signal(signal.SIGALRM, too_long)
        signal.alarm(LIMIT)
        try:
            main(*sys.argv[2:])
        except Exception as problem:
            say("STOPPED", **where(problem))
            sys.exit(1)
    else:
        sys.exit("check | run KIND TOOLS")
