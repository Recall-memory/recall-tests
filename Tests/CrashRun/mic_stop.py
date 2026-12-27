import json, os, pathlib, signal, struct, subprocess, sys, time

if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
    sys.exit("Only for GitHub's own Macs")
here = pathlib.Path(__file__).resolve().parent
engine = here.parent.parent / "Sources/RecallAudioEngine"
work = pathlib.Path(sys.argv[1])
work.mkdir(parents=True)
REPORTS = [pathlib.Path.home() / "Library/Logs/DiagnosticReports", pathlib.Path("/Library/Logs/DiagnosticReports")]
OLD_MINUTES, NEW_MINUTES, AGAIN_MINUTES, ENOUGH, NEEDED, AT_ONCE = 45, 60, 12, 10, 5, 4
TAP = """    @try {
        [engine.inputNode removeTapOnBus:0];
    } @catch (NSException *exception) {
        NSLog(@"Recall could not remove the microphone tap: %@", exception.reason);
    }
"""
STOP = """    @try {
        [engine stop];
    } @catch (NSException *exception) {
        NSLog(@"Recall could not stop the microphone: %@", exception.reason);
    }
"""
NAMES = ("starts", "stops", "heard", "silent starts", "buffers during stop", "buffers after stop", "failed starts")


def say(*parts):
    print(*parts, flush=True)


def build(order):
    folder = work / f"program-{order}"
    folder.mkdir()
    text = (engine / "RecallAudioEngine.m").read_text()
    if text.count(TAP + STOP) != 1:
        sys.exit("The stop in RecallAudioEngine.m is not the expected one")
    (folder / "RecallAudioEngine.m").write_text(text if order == "old" else text.replace(TAP + STOP, STOP + TAP))
    program = folder / f"mic-stop-{order}"
    subprocess.run(["/usr/bin/xcrun", "clang", "-O2", "-fobjc-arc", "-framework", "Foundation", "-framework", "AVFoundation", "-framework", "AVFAudio", "-I", str(engine / "include"), str(here / "mic_stop.m"), str(folder / "RecallAudioEngine.m"), "-o", str(program)], check=True)
    return program


def read(path):
    data = path.read_bytes()[:64] if path.exists() else b""
    return struct.unpack("<7Qd", data) if len(data) == 64 else (0,) * 7 + (0.0,)


def phase(name, program, minutes, enough=None, stops=None):
    folder = work / name
    folder.mkdir()
    began, running, files, crashed, other, number = time.time(), {}, [], [], [], 0
    total = lambda: sum(read(path)[1] for path in files)
    shown = began
    while time.time() - began < minutes * 60 and (enough is None or len(crashed) < enough) and (stops is None or total() < stops):
        for process in [process for process in running if process.poll() is not None]:
            running.pop(process).close()
            if process.returncode == -signal.SIGSEGV:
                crashed.append(process.pid)
                say(f"  {name} CRASH {len(crashed)} at {time.time() - began:.0f} s after {total()} stops, pid {process.pid}")
            elif process.returncode:
                other.append(process.returncode)
                say(f"  {name} ended with {process.returncode}, pid {process.pid}")
        if len(other) > 30:
            say(name, "TOO MANY OTHER ENDINGS")
            break
        while len(running) < AT_ONCE:
            number += 1
            files.append(folder / f"counts-{number}")
            log = open(folder / f"log-{number}.txt", "w")
            running[subprocess.Popen([str(program), str(files[-1]), str(minutes * 60), str(number)], stdin=subprocess.DEVNULL, stdout=log, stderr=log)] = log
        if time.time() - shown > 300:
            shown = time.time()
            say(f"  {name} {shown - began:.0f} s {total()} stops {len(crashed)} crashes load {os.getloadavg()[0]:.1f}")
        time.sleep(0.2)
    for process, log in running.items():
        if process.poll() is None:
            process.terminate()
        elif process.returncode == -signal.SIGSEGV:
            crashed.append(process.pid)
        process.wait()
        log.close()
    all_counts = [read(path) for path in files]
    result = {key: sum(row[n] for row in all_counts) for n, key in enumerate(NAMES)}
    result |= {"longest stop s": round(max((row[7] for row in all_counts), default=0), 3), "crashes": len(crashed), "other endings": other, "seconds": round(time.time() - began), "pids": crashed}
    say(name.upper(), json.dumps(result))
    say("  FIRST LINES", " | ".join((folder / "log-1.txt").read_text().splitlines()[:4])[:400])
    return result


def signatures(pids):
    found, alike = {}, 0
    time.sleep(20)
    for folder in REPORTS:
        for path in folder.glob("mic-stop-*.ips") if folder.is_dir() else []:
            try:
                data = json.loads(path.read_text(errors="replace").split("\n", 1)[1])
                thread = data["threads"][data["faultingThread"]]
                images = data["usedImages"]
                frames = [(images[frame["imageIndex"]].get("name", "?"), frame.get("symbol", ""), frame["imageOffset"]) for frame in thread["frames"]]
                state = thread["threadState"]
                same = state["pc"]["value"] == 0 and any("HALC_ProxyIOContext::IOWorkLoop" in frame[1] for frame in frames[:4])
                registers = [hex(value["value"]) for value in state["x"][:7]]
            except (OSError, ValueError, KeyError, IndexError, TypeError) as error:
                say("  UNREADABLE REPORT", path.name, repr(error)[:200])
                continue
            found[data["pid"]] = same
            say("  REPORT", path.name, "SAME" if same else "OTHER", data.get("procName"), [f"{name}+{offset:#x} {symbol}" for name, symbol, offset in frames[:4]], registers)
            if len(found) <= 3:
                (work / path.name).write_bytes(path.read_bytes())
    alike = sum(found.get(pid) is True for pid in pids)
    say("REPORTS", len(found), "for these crashes", sum(pid in found for pid in pids), "of", len(pids), "same as Recall's", alike)
    return found


programs = {order: build(order) for order in ("old", "new")}
old = phase("old", programs["old"], OLD_MINUTES, enough=ENOUGH)
found = signatures(old["pids"])
same = [pid for pid in old["pids"] if found.get(pid)]
if not old["heard"]:
    say("PROVES NOTHING, no sound arrived")
elif not same:
    say(f"OLD ORDER DID NOT CRASH LIKE RECALL in {old['stops']} stops, so nothing to compare")
elif len(same) < NEEDED:
    say(f"TOO FEW CRASHES TO COMPARE, {len(same)} in {old['stops']} stops")
else:
    new = phase("new", programs["new"], NEW_MINUTES, stops=old["stops"])
    again = phase("again", programs["old"], AGAIN_MINUTES, enough=1)
    found = signatures(new["pids"] + again["pids"])
    fair = new["stops"] >= old["stops"] and new["heard"] >= 0.9 * new["starts"] and old["heard"] >= 0.9 * old["starts"]
    say("ANSWER", json.dumps({"old": [len(same), old["stops"]], "new": [new["crashes"], new["stops"]], "old again": [sum(found.get(pid) is True for pid in again["pids"]), again["stops"]], "same number of stops with sound": fair}))
    if new["crashes"]:
        say("THE NEW ORDER CRASHES TOO")
    elif not fair:
        say("NOT PROVEN, the new order had fewer stops or less sound")
    else:
        say("THE NEW ORDER HELD, chance of that without a real difference at most", f"{0.5 ** len(same):.4f}")
