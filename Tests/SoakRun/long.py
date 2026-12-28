import os, pathlib, random, re, shutil, signal, statistics, subprocess, sys, tempfile, time

if len(sys.argv) != 7:
    sys.exit("usage: long.py <SoakRun> <new work folder> <minutes> <scale> <minutes of the second start> <plants or none>")
program, work = sys.argv[1], pathlib.Path(sys.argv[2]).resolve()
minutes, scale, second, planting = float(sys.argv[3]), sys.argv[4], float(sys.argv[5]), sys.argv[6] == "plants"
if "recall-hunt-data" not in str(work):
    sys.exit("the work folder has to be under a folder named recall-hunt-data")
work.mkdir(parents=True, exist_ok=False)
for name in ("tmp", "models", "voice"):
    (work / name).mkdir()
env = dict(os.environ, TMPDIR=f"{work}/tmp/", RECALL_MODELS_DIR=f"{work}/models")
port = str(random.randint(41000, 43000))
start = time.time()
DEADLINE = float(os.environ.get("LONG_DEADLINE") or time.time() + 10 ** 6)
red, thin, running = [], [], []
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
    "video-file": "picturefile", "sound-cut": "soundfile", "video-cut": "picturefile", "gone": "gone", "quit-sound": "sound",
}
LIMITS = {
    "memory growth, MB an hour": 10, "highest memory, MB": 1000, "more open files": 10, "more threads": 15, "more ports": 300, "more temporary MB": 20,
    "clips waiting": 5, "pages waiting for the index": 50, "largest wal, MB": 64, "minutes without a line": 5, "quit, seconds": 20,
}
DAY = [(9, "busy"), (11, "paused"), (18, "busy"), (23, "quiet"), (25, "paused"), (40, "meeting"), (44, "locked"), (52, "busy"), (57, "asleep"), (60, "busy")]
NOT_HERE = {"kill", "kill while recording", "a quit before the main thread knew of the lock"}
say = lambda *parts: print(*parts, flush=True)


def wrong(*parts):
    say("RED", *parts)
    red.append(str(parts[0]))


def fact(*parts):
    with open(work / "list.txt", "a") as file:
        file.write(" ".join(map(str, parts)) + "\n")


def snapshot(process):
    file = work / f"stuck-{process.pid}.txt"
    try:
        subprocess.run(["/usr/bin/sample", str(process.pid), "2", "-mayDie", "-file", str(file)], capture_output=True, timeout=90)
    except (OSError, subprocess.TimeoutExpired) as error:
        return say("NO SNAPSHOT", error)
    names = re.findall(r"\(in ([\w.]+)\)", file.read_text(errors="replace")) if file.exists() else []
    say("STUCK IN", {name: names.count(name) for name in sorted(set(names)) if re.search("Video|VT|Codec|Paravirt|AVF|CoreMedia|SoakRun", name)})


def begin(step, length):
    fact("begin", step)
    log = open(work / f"run-{step}.log", "w")
    process = subprocess.Popen(
        [program, "run", str(work), port, str(start), str(length), scale, "scripted"], env=dict(env, SOAK_STEP=str(step)), stdout=log, stderr=log
    )
    running.append(process)
    return process


def lines(step):
    return (work / f"run-{step}.log").read_text(errors="replace").splitlines()


def parse(line):
    words = line.split()
    values = dict(word.split("=", 1) for word in words[3:] if "=" in word)
    pair = lambda name, index: float(values[name].split("/")[index])
    return {
        "minute": int(words[1]), "active": words[2].lstrip("0123456789") in ("busy", "meeting"), "temporary": pair("tmp", 0), "index": pair("wait", 3) + pair("wait", 4), "bad": int(values["bad"]),
        "memory": float(values["mb"]), "peak": float(values["pk"]), "cpu": float(values["cpu"]), "wal": float(values["wal"]),
        "files": sum(map(int, values["fd"].split("/"))), "threads": int(values["th"]), "ports": int(values["port"]), "waiting": pair("wait", 1),
        "texts": pair("txt", 1), "pictures": pair("fr", 3), "sound": pair("mic", 1) + pair("sys", 1), "words": float(values["words"]),
    }


def numbers(step):
    rows = [parse(line) for line in lines(step) if re.match(r"M \d+ ", line)]
    if not rows:
        return wrong("numbers", "no line of numbers")
    hours = [[row for row in rows if (row["minute"] - 1) // 60 == hour] for hour in range((rows[-1]["minute"] - 1) // 60 + 1)]
    hours = [[row for row in hour if row["active"]] for hour in hours if len(hour) >= 30]
    low = lambda hour, name: min(row[name] for row in hour)
    last = {name: 0.0 for name in ("cpu", "texts", "pictures", "sound", "words")}
    for index, hour in enumerate(hours):
        more = {name: round(hour[-1][name] - last[name], 1) for name in last}
        last = {name: hour[-1][name] for name in last}
        say(
            "HOUR", index + 1, "lowest memory", low(hour, "memory"), "highest", max(row["peak"] for row in hour), "files", low(hour, "files"), "threads", low(hour, "threads"),
            "median memory", statistics.median(row["memory"] for row in hour), "ports", low(hour, "ports"), "temporary MB", low(hour, "temporary"), "waiting for the index", low(hour, "index"), "clips waiting", low(hour, "waiting"), "largest wal", max(row["wal"] for row in hour), "processor seconds", more["cpu"],
            "new", {name: more[name] for name in ("texts", "pictures", "sound", "words")},
        )
        for name in ("texts", "pictures", "sound", "words"):
            if more[name] <= 0:
                wrong("nothing-new", name, "in hour", index + 1)
        hour[0]["spent"] = more["cpu"] / len(hour)
    if max(row["peak"] for row in rows) > LIMITS["highest memory, MB"]:
        wrong("memory", "highest", max(row["peak"] for row in rows))
    if max(row["wal"] for row in rows) > LIMITS["largest wal, MB"]:
        wrong("wal", max(row["wal"] for row in rows), "MB")
    if rows[-1]["bad"]:
        wrong("index", rows[-1]["bad"], "items failed")
    if len(hours) < 3:
        if not planting:
            thin.append("memory growth")
        return say("NOTE under three hours, no growth judged")
    first, end, apart = hours[1], hours[-1], len(hours) - 2
    middle = lambda hour: statistics.median(row["memory"] for row in hour)
    for kind, growth in (("lowest", (low(end, "memory") - low(first, "memory")) / apart), ("median", (middle(end) - middle(first)) / apart)):
        say("GROWTH", kind, round(growth, 1), "MB an hour from hour 2 to hour", len(hours), "while recording")
        if growth > LIMITS["memory growth, MB an hour"]:
            wrong("memory", kind, "grows by", round(growth, 1), "MB an hour")
    more = {"files": "more open files", "threads": "more threads", "ports": "more ports", "temporary": "more temporary MB"}
    for name, limit in ((name, LIMITS[text]) for name, text in more.items()):
        if low(end, name) - low(first, name) > limit:
            wrong(name, low(first, name), "in hour 2,", low(end, name), "in the last hour")
    if low(end, "waiting") > LIMITS["clips waiting"]:
        wrong("waiting", low(end, "waiting"), "clips always wait in the last hour")
    if low(end, "index") > LIMITS["pages waiting for the index"]:
        wrong("waiting", low(end, "index"), "pages always wait for the index in the last hour")
    if end[0]["spent"] > 1.5 * first[0]["spent"] and end[0]["spent"] - first[0]["spent"] > 1.8:
        wrong("processor", round(first[0]["spent"], 1), "seconds a minute in hour 2,", round(end[0]["spent"], 1), "in the last hour")


def tool(*parts, limit=1500):
    process = subprocess.Popen([program, *parts], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    running.append(process)
    allowed = max(60, min(limit, DEADLINE - time.time()))
    try:
        out, err = process.communicate(timeout=allowed)
    except subprocess.TimeoutExpired:
        snapshot(process)
        process.kill()
        out, err = process.communicate()
        wrong("tool", parts[0], "took over", round(allowed), "s,", "out of time" if allowed < limit else "stuck")
    return process.returncode, out, err


def check(folder, *more):
    return tool("check", str(folder), port, str(start), "0", scale, "scripted", *more)


def judge(name, *more):
    began = time.time()
    code, out, err = check(work, *more)
    say(f"CHECK {name}, {round(time.time() - began)} s")
    say(out[-9000:], err[-1500:])
    if code not in (0, 1, 4) or "CHECK " not in out:
        return wrong("check", name, "ended with", code)
    for kind, count in re.findall(r"^RED (\w+) (\d+)", out, re.M):
        if kind != "untested":
            wrong(kind, count, name)
    for left in re.findall(r"^NOT ENOUGH TESTED (.+)$", out, re.M):
        thin.extend(part for part in left.split(", ") if part not in NOT_HERE)
        say("NOT COVERED BY THIS TEST", ", ".join(part for part in left.split(", ") if part in NOT_HERE))
    orphans = re.search(r"^FILES all \d+ without_row (\d+)", out, re.M)
    if "last" in more and orphans and int(orphans[1]):
        wrong("files-without-row", orphans[1])


def plants():
    found = 0
    with tempfile.TemporaryDirectory(prefix="plant-", dir=work.parent) as place:
        for kind, sign in PLANTS.items():
            copy = pathlib.Path(place) / kind
            subprocess.run(["/bin/cp", "-Rc", str(work), str(copy)], check=True)
            if kind != "gone":
                (copy / "found.txt").unlink()
            if tool("plant", str(copy), kind)[0]:
                say("PLANT", kind, "NOT POSSIBLE, nothing fits")
                continue
            code, out, _ = check(copy, "quick")
            if code == 1 and re.search(rf"^RED {sign} \d", out, re.M):
                found += 1
                say("PLANT", kind, "FOUND")
            else:
                wrong("plant", kind, "not found")
            shutil.rmtree(copy)
    say("PLANTS found", found, "of", len(PLANTS))
    if found < 7:
        wrong("plants", "only", found, "found")


def ending(at):
    while at > time.time() + 60:
        minute = (at - start) / 60 * float(scale) % 60
        begins, (ends, phase) = 0, DAY[0]
        for ends, phase in DAY:
            if minute < ends:
                break
            begins = ends
        if phase in ("busy", "meeting") and (minute - begins) / float(scale) > 0.5 and (ends - minute) / float(scale) > 0.3:
            say("THE END comes after", round((at - start) / 60, 1), "minutes, in made-up minute", round(minute, 1), phase)
            return at
        at -= 5
    raise SystemExit("no time left to record")


def record(length):
    until = ending(min(start + length * 60, DEADLINE - 40 * 60 - second * 60))
    process = begin(1, (until - time.time()) / 60 + 30)
    shown, grown = 0, time.time()
    while time.time() < until and process.poll() is None:
        time.sleep(min(5, max(0.1, until - time.time())))
        written = [line for line in lines(1) if re.match(r"M \d+ ", line)]
        if len(written) > shown:
            if len(written) % 5 == 0 or len(written) == 1:
                say(written[-1])
            shown, grown = len(written), time.time()
        elif time.time() - grown > LIMITS["minutes without a line"] * 60:
            snapshot(process)
            wrong("stalled", "no line of numbers for", LIMITS["minutes without a line"], "minutes after minute", shown)
            break
    if process.poll() is not None:
        fact("edge", 1, time.time(), "kill")
        fact("cut", 1)
        return wrong("crash", "ended by itself with", process.returncode, "after", shown, "minutes")
    asked = time.time()
    process.send_signal(signal.SIGUSR1)
    try:
        code = process.wait(timeout=120)
    except subprocess.TimeoutExpired:
        snapshot(process)
        process.kill()
        process.wait()
        fact("edge", 1, time.time(), "kill")
        fact("cut", 1)
        return wrong("quit", "stuck for 120 s")
    took = round(time.time() - asked, 1)
    fact("done", 1)
    say("QUIT code", code, "took", took, "s")
    if code or took > LIMITS["quit, seconds"]:
        wrong("quit", "code", code, "took", took)


def run():
    for number, line in enumerate(LINES):
        out = ["-o", str(work / "voice" / f"{number:02d}.wav"), "--data-format=LEI16@16000", line]
        if subprocess.run(["/usr/bin/say", "-v", ["Samantha", "Daniel"][number % 2], *out], capture_output=True, timeout=120).returncode:
            subprocess.run(["/usr/bin/say", *out], check=True, timeout=120)
    record(minutes)
    numbers(1)
    judge("after the quit")
    process = begin(2, (ending(time.time() + (second + 4) * 60) - time.time()) / 60)
    try:
        code = process.wait(timeout=max(60, min((second + 4) * 60 + 600, DEADLINE - 120 - time.time())))
        fact("done", 2)
        if code:
            wrong("second-start", "ended with", code)
    except subprocess.TimeoutExpired:
        snapshot(process)
        process.kill()
        process.wait()
        fact("edge", 2, time.time(), "kill")
        fact("cut", 2)
        wrong("second-start", "never finished")
    judge("after the second start", "last")
    again = [parse(line) for line in lines(2) if re.match(r"M \d+ ", line)]
    if not again or again[-1]["bad"]:
        wrong("index", "after the second start", again[-1]["bad"] if again else "no line of numbers")
    for step in (1, 2):
        for line in lines(step):
            if re.search(r"\b(MISSED|STUCK|FAILED|Fatal error|STILL STOPPING|K cleanup .* ERROR)\b", line):
                wrong("log", line[:300])
    stalls = [line for step in (1, 2) for line in lines(step) if line.startswith("STALL")]
    say("STALLS", len(stalls), stalls[:20])
    if planting and not red:
        plants()


say("LONG RECORDING minutes", minutes, "scale", scale, "second start", second, "limits", LIMITS)
try:
    run()
finally:
    for process in running:
        if process.poll() is None:
            process.kill()
            process.wait()
            red.append("interrupted")
say("LONG END", f"RED {red}" if red else f"NOTHING LOST, NOT ENOUGH TESTED {thin}" if thin else "GREEN")
sys.exit(1 if red else 4 if thin else 0)
