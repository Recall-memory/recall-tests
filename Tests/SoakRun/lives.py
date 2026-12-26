import math, os, pathlib, random, re, shutil, signal, subprocess, sys, tempfile, time

if len(sys.argv) != 7:
    sys.exit("usage: lives.py <SoakRun> <new work folder> <port> <minutes> <scale> <seed>")
program, work, port = sys.argv[1], pathlib.Path(sys.argv[2]).resolve(), sys.argv[3]
minutes, scale, seed = float(sys.argv[4]), sys.argv[5], int(sys.argv[6])
if "recall-hunt-data" not in str(work):
    sys.exit("the work folder has to be under a folder named recall-hunt-data")
work.mkdir(parents=True, exist_ok=False)
for name in ("tmp", "models", "voice"):
    (work / name).mkdir()
env = dict(os.environ, TMPDIR=f"{work}/tmp/", RECALL_MODELS_DIR=f"{work}/models")
pick = random.Random(seed)
start = time.time()
say = lambda *parts: print(*parts, flush=True)
LINES = [
    "Let us start with the budget review for the next quarter and then look at the travel plan.",
    "The design chart is almost ready, but the second page still needs new numbers from the report.",
    "Can you send the invoice again? The first one had the wrong date on it.",
    "I think the launch should move to the following week, because the test results came in late.",
    "Please check the draft before lunch, and tell me if the opening paragraph makes sense.",
    "The search results were slow this morning, so I restarted the server and tried it once more.",
    "Remember to book the small room on Thursday, since the large one is being painted.",
    "After the break, we will go through the open questions one at a time and write down the answers.",
]
PLANTS = {
    "text": "text", "sound-row": "sound", "video-row": "picture", "words": "words", "sound-file": "soundfile",
    "video-file": "picturefile", "sound-cut": "soundfile", "video-cut": "picturefile", "gone": "gone",
    "quit-sound": "sound", "kill-sound": "sound",
}
red, thin, helpers, count, current = [], [], [], 0, None
virtual = subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() == "1"
DAY = [(9, "busy"), (11, "paused"), (18, "busy"), (23, "quiet"), (25, "paused"), (40, "meeting"), (44, "locked"), (52, "busy"), (57, "asleep"), (60, "busy")]
planned = {"meeting": 0, "kill": 0}
signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))


def fact(*parts):
    handle = os.open(work / "list.txt", os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.write(handle, (" ".join(map(str, parts)) + "\n").encode())
    os.close(handle)


def cut():
    fact("edge", count, time.time(), "kill")
    fact("cut", count)


def wrong(*parts):
    say("RED", *parts)
    red.append(parts[0])


def snapshot(process):
    if not virtual:
        return say("NO SNAPSHOT, only taken on virtual Macs")
    file = work / f"stuck-{count}-{process.pid}.txt"
    try:
        subprocess.run(["/usr/bin/sample", str(process.pid), "2", "-mayDie", "-file", str(file)], capture_output=True, timeout=60)
        text = file.read_text(errors="replace")
    except (OSError, subprocess.TimeoutExpired) as error:
        return say("NO SNAPSHOT", error)
    names = re.findall(r"\(in ([\w.]+)\)", text)
    say("STUCK IN", {name: names.count(name) for name in sorted(set(names)) if re.search("Video|VT|Codec|Paravirt|AVF|CoreMedia|SoakRun", name)})
    say(text[max(0, text.find("Call graph")):][:3500])


def tool(*parts):
    process = subprocess.Popen([program, *parts], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    helpers.append(process)
    try:
        out, err = process.communicate(timeout=900)
    except subprocess.TimeoutExpired:
        snapshot(process)
        process.kill()
        out, err = process.communicate()
        wrong("tool", parts[0], "took over 15 minutes")
    helpers.remove(process)
    return subprocess.CompletedProcess(parts, process.returncode, out, err)


def check(folder, *more):
    return tool("check", str(folder), port, str(start), "0", scale, "scripted", *more)


def judge(*more):
    done = check(work, *more)
    say(done.stdout[-12000:], done.stderr[-1500:])
    if done.returncode == 4 and "RED untested" in done.stdout:
        return thin.append("check")
    if done.returncode or "CHECK GREEN" not in done.stdout:
        wrong("check", done.returncode)


def plants():
    with tempfile.TemporaryDirectory(prefix="plant-", dir=work.parent) as place:
        for kind in ["nothing", *PLANTS]:
            copy = pathlib.Path(place) / kind
            subprocess.run(["/bin/cp", "-Rc", str(work), str(copy)], check=True)
            if kind != "gone":
                (copy / "found.txt").unlink()
            if kind == "nothing":
                done = check(copy, "last")
                if done.returncode not in (0, 4):
                    return wrong("copy", "an untouched copy is red, the plants prove nothing", done.stdout[-3000:])
                continue
            put = tool("plant", str(copy), kind)
            if put.returncode:
                thin.append(kind)
                say("PLANT", kind, "NOT POSSIBLE, nothing fits", put.stderr[-300:])
                continue
            done = check(copy, "quick")
            found = done.returncode == 1 and re.search(rf"^.*\bRED {PLANTS[kind]} \d", done.stdout, re.M)
            say("PLANT", kind, "FOUND" if found else "NOT FOUND", " | ".join(re.findall(r"\bRED \w+ \d+", done.stdout)))
            if not found:
                wrong("plant", kind, done.stderr[-300:])
            shutil.rmtree(copy)


def ending(seconds):
    told = (work / "run.log").stat().st_size
    until = time.time() + seconds
    looked = False
    while time.time() < until:
        try:
            return current.wait(timeout=1)
        except subprocess.TimeoutExpired:
            pass
        if not looked and "STILL STOPPING" in (work / "run.log").read_bytes()[told:].decode(errors="replace"):
            looked = True
            snapshot(current)
    raise subprocess.TimeoutExpired("SoakRun", seconds)


def next_life():
    minute = (time.time() - start) / 60 * float(scale)
    into = minute % 60
    before = 0
    left = 0.0
    for until, phase in DAY:
        if before <= into < until and phase in ("busy", "meeting"):
            left = (until - into) / float(scale)
        before = until
    if 15 <= into <= 26 and (not planned["meeting"] or pick.random() < 0.4):
        planned["meeting"] += 1
        return (41.5 - into) / float(scale), "quit"
    if left >= 2.5 and (not planned["kill"] or pick.random() < 0.2):
        planned["kill"] += 1
        return pick.uniform(2, 2.4), "kill"
    return pick.uniform(0.7, 4), pick.choice(["quit", "quit", "kill"])


def life(length, end):
    global current
    fact("begin", count)
    log = open(work / "run.log", "a")
    limit = length + (0 if end == "finish" else 10)
    current = subprocess.Popen(
        [program, "run", str(work), port, str(start), str(limit), scale, "scripted"],
        env=dict(env, SOAK_STEP=str(count)), stdout=log, stderr=log,
    )
    try:
        code = ending(length * 60 + (600 if end == "finish" else 0))
        if end == "finish" and code == 0:
            fact("done", count)
        else:
            cut()
            wrong("life", count, "ended by itself with", code)
        return
    except subprocess.TimeoutExpired:
        pass
    if end == "kill" or end == "finish":
        if end == "finish":
            snapshot(current)
            wrong("life", count, "never finished")
        current.kill()
        code = current.wait()
        cut()
        if code != -signal.SIGKILL:
            wrong("life", count, "had already ended with", code)
        return
    asked = time.time()
    current.send_signal(signal.SIGUSR1)
    try:
        code = ending(120)
        took = round(time.time() - asked, 1)
        fact("done", count)
        say("QUIT", count, "code", code, "took", took, "s")
        if code or took > 20:
            wrong("quit", count, "code", code, "took", took)
    except subprocess.TimeoutExpired:
        snapshot(current)
        wrong("quit", count, "stuck for 120 s")
        current.kill()
        current.wait()
        cut()


def run():
    global count
    for number, line in enumerate(LINES):
        voice = ["Samantha", "Daniel"][number % 2]
        out = ["-o", str(work / "voice" / f"{number:02d}.wav"), "--data-format=LEI16@16000", line]
        if subprocess.run(["/usr/bin/say", "-v", voice, *out], capture_output=True).returncode:
            subprocess.run(["/usr/bin/say", *out], check=True)
    while time.time() - start < minutes * 60:
        count += 1
        life(*next_life())
        if count % 5 == 0:
            judge()
        time.sleep(pick.uniform(0, 8))
    count += 1
    life(max(3, math.ceil(100 / float(scale)) / 10), "finish")
    judge("last")
    for line in (work / "run.log").read_text(errors="replace").splitlines():
        if re.search(r"\b(MISSED|STUCK|FAILED|Fatal error|STILL STOPPING|K cleanup .* ERROR)\b", line):
            wrong("log", line[:300])
    if not red:
        plants()


say("LIVES seed", seed, "minutes", minutes, "scale", scale, "program", program)
try:
    run()
finally:
    for process in [current, *helpers]:
        if process and process.poll() is None:
            process.kill()
            process.wait()
            red.append("interrupted")
say("LIVES END", count, "planned", planned, f"RED {red}" if red else f"NOTHING LOST, NOT ENOUGH TESTED {thin}" if thin else "GREEN")
sys.exit(1 if red else 4 if thin else 0)
