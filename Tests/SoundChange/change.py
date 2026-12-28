#!/usr/bin/python3
"""Changes the microphone or the output in the middle of made-up speech and counts what Recall loses.
Only for a throwaway GitHub Mac. Usage: change.py ZIP mic|call ROUNDS"""
import array, difflib, json, os, pathlib, queue, re, shutil, subprocess, sys, threading, time, wave

HERE = pathlib.Path(__file__).resolve().parent
for folder in ("BothDisplays", "Remarks"):
    sys.path.insert(0, str(HERE.parent / folder))
import run as kit
import speech

PART, ROUNDS = sys.argv[2], int(sys.argv[3])
OUT = pathlib.Path(os.environ["RUNNER_TEMP"]) / "sound-change" / f"{PART}-{ROUNDS}"
SENTENCES = [
    "The garden page opens with a large picture of a wooden gate.",
    "Below the picture there is a short menu with four links.",
    "When I open the second link the whole window turns blue for a moment.",
    "After that the list of plants comes back but the order has changed.",
    "The search field keeps the old word even when I clear it.",
    "On the right side the price is written twice in different colors.",
    "If I wait a little longer the warning disappears without any sound.",
    "At the end the customer only sees an empty table.",
]
CHANGED_IN, INTO, GAP, QUIET_AFTER, LONGEST = 2, 1.2, 0.35, 9, 3.0
A, B, C = "test.example.sound.A", "test.example.sound.B", "test.example.sound.C"
CASES = {
    "mic": ["same", "switch", "vanish", "back", "double"],
    "call": ["same", "switch", "vanish", "back", "both"],
}
if os.environ.get("SOUND_CASES"):
    CASES = {part: [case for case in cases if case in os.environ["SOUND_CASES"].split()] for part, cases in CASES.items()}
events, answers, states, results = [], queue.Queue(), [], []
helper = other = listener = None


def plain(text):
    return re.findall(r"[a-z]+", text.lower().replace("colour", "color"))


def tell(words):
    helper.stdin.write(words + "\n")
    helper.stdin.flush()
    at, said = answers.get(timeout=20)
    kit.say("   ", said)
    if not said.endswith("| OK"):
        raise RuntimeError(said)
    return at


def read_helper():
    for line in helper.stdout:
        moment, _, said = line.strip().partition(" ")
        try:
            at = float(moment)
        except ValueError:
            kit.say("   ", line.strip())
            continue
        if said.startswith("DONE "):
            answers.put((at, said))
        else:
            events.append((at, said))


def watch_status(recall, over):
    last = None
    while not over.is_set():
        line = next((one for one in recall.state().get("sources") or [] if one.startswith("Audio")), "no line about sound")
        line = re.sub(r"\d+", "#", line.replace("\n", " "))[:300]
        if line != last:
            states.append((time.time(), line))
            last = line
        time.sleep(0.1)


def start_devices():
    global helper, other
    tool = kit.WORK / "devices"
    speech.must("compile", "/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "5", HERE / "devices.swift", "-o", tool, limit=300)
    helper = subprocess.Popen([str(tool)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    kit.children.append(helper)
    threading.Thread(target=read_helper, daemon=True).start()
    until = time.time() + 20
    while time.time() < until and not (any(said.startswith("READY") for _, said in events) and any(said.startswith("OUTPUT") for _, said in events)):
        time.sleep(0.1)
    kit.say("DEVICES", events)
    other = chosen("OUTPUT")


def own_player():
    """The remarks' player, without its rule that the virtual device itself must be the chosen microphone: here it sits inside the chosen one."""
    text = (HERE.parent / "Remarks/mic.swift").read_text()
    old = "guard chosen(kAudioHardwarePropertyDefaultInputDevice) == device else {"
    if text.count(old) != 1:
        raise RuntimeError("the player changed")
    folder = kit.WORK / "player"
    folder.mkdir()
    (folder / "mic.swift").write_text(text.replace(old, "guard chosen(kAudioHardwarePropertyDefaultInputDevice) != 0 else {"))
    speech.HERE = folder


def start_listener():
    global listener
    tool = kit.WORK / "keep"
    speech.must("compile", "/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "5", HERE / "keep.swift", "-o", tool, limit=300)
    listener = OUT / "whole-mac.txt"
    kit.spawn(listener, tool)
    time.sleep(4)
    kit.say("WHOLE MAC", listener.read_text()[:200].splitlines()[:2])


def silent_stretch(since, until):
    """The longest time the Mac itself played nothing, by a second recorder beside Recall."""
    loud = [since]
    for line in listener.read_text().splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[0] == "LEVEL" and since <= float(parts[1]) <= until and float(parts[2]) > -55:
            loud.append(float(parts[1]))
    return round(max(after - before for before, after in zip(loud, loud[1:] + [until])), 1)


def start_watcher():
    """Freezes, memory and crashes of Recall, beside the test. It ends by itself."""
    count = sum(case != "same" or turn % 3 == 0 for turn in range(ROUNDS) for case in CASES[PART])
    seconds = 90 + 52 * count
    hidden = kit.WORK / "hidden"
    hidden.mkdir()
    log = open(hidden / "watch-summary.txt", "w")
    child = subprocess.Popen(["/bin/bash", str(HERE / "watch-recall.sh"), str(hidden / "watch"), str(seconds)], env=dict(os.environ, RECALL_CLOUD_JOB="1"), stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
    return child, time.time() + seconds + 60


def end_watcher(child, until):
    try:
        child.wait(max(5, until - time.time()))
    except subprocess.TimeoutExpired:
        kit.say("WATCHER didn't end by itself")
        child.terminate()
    for line in (kit.WORK / "hidden/watch-summary.txt").read_text().splitlines():
        if line.startswith(("REPORTS", "FREEZES", "WATCH")):
            kit.say("  ", line)


def seal():
    """The watcher's files leave this Mac only encrypted, or not at all."""
    hidden, packed, half = kit.WORK / "hidden", kit.WORK / "hidden.tar", kit.WORK / "hidden.sealed"
    if not hidden.exists():
        return
    try:
        subprocess.run(["/usr/bin/tar", "-C", str(hidden), "-cf", str(packed), "."], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
        subprocess.run(["/usr/bin/openssl", "smime", "-encrypt", "-binary", "-aes256", "-outform", "DER", "-in", str(packed), "-out", str(half), str(HERE / "lock.pem")], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
        shutil.move(str(half), str(OUT / "logs.sealed"))
        kit.say("SEALED", (OUT / "logs.sealed").stat().st_size)
    except Exception as error:
        kit.say("NOT SEALED, so the watcher's files aren't uploaded:", type(error).__name__)


def make_passage(voice):
    whole, spans = array.array("f"), []
    for number, sentence in enumerate(SENTENCES):
        samples = speech.loudness(speech.trimmed(speech.say(f"{voice}-{number}", voice, sentence)), speech.NORMAL)
        _, _, first, last = speech.spoken(samples)
        at = len(whole) / speech.RATE
        spans.append((at + first * speech.WINDOW / speech.RATE, at + last * speech.WINDOW / speech.RATE))
        whole.extend(samples)
        whole.extend(array.array("f", bytes(4 * int(GAP * speech.RATE))))
    speech.state["made"][f"passage-{voice}"] = speech.finished(f"passage-{voice}", whole, {"spans": spans, "voice": voice})
    with wave.open(str(speech.state["folder"] / f"passage-{voice}.wav"), "wb") as sound:
        sound.setparams((1, 2, speech.RATE, 0, "NONE", ""))
        sound.writeframes(array.array("h", (int(max(-1, min(1, one)) * 32767) for one in whole)).tobytes())
    timed = []
    for sentence, (start, end) in zip(SENTENCES, spans):
        length, place = len(sentence), 0
        for word in sentence.split():
            begin = sentence.index(word, place)
            place = begin + len(word)
            timed.append((plain(word)[0], start + (end - start) * begin / length, start + (end - start) * place / length))
    return {"voice": voice, "words": timed, "change": spans[CHANGED_IN][0] + INTO, "seconds": len(whole) / speech.RATE}


def change(case):
    if case == "same":
        return []
    if PART == "mic":
        if case == "switch":
            return [tell(f"input {B}")]
        if case == "vanish":
            return [tell("remove B")]
        if case == "back":
            made = tell(f"make B {speech.DRIVER}")
            while time.time() < made + 3:
                chose = [at for at, said in events if at >= made - 0.5 and said == f"INPUT {B}"]
                if chose:
                    return chose[:1]
                time.sleep(0.05)
            return [tell(f"input {B}")]
        first = tell(f"input {A}")
        time.sleep(2)
        return [first, tell(f"input {B}")]
    if case == "switch":
        return [tell(f"output {C}")]
    if case == "vanish":
        return [tell("remove C")]
    if case == "back":
        tell(f"make C {other}")
        return [tell(f"output {C}")]
    return [tell(f"output {other}"), tell(f"input {B if chosen('INPUT') == A else A}")]


def chosen(kind, before=None):
    found = [said.partition(" ")[2] for at, said in events if said.startswith(kind + " ") and (before is None or at <= before)]
    return found[-1] if found else "none"


def start_state(case):
    if PART == "mic" and case == "switch":
        tell(f"input {A}")
        time.sleep(6)
    if PART == "mic" and case == "back" and "vanish" not in CASES["mic"]:
        tell("remove B")
        time.sleep(6)
    if PART == "call" and case == "switch":
        tell(f"output {other}")
        time.sleep(3)


def say_it(passage, box):
    name = f"passage-{passage['voice']}"
    try:
        if PART == "mic":
            made = speech.state["made"][name]
            box["began"] = time.time() + 1
            start, _ = speech.play({"id": name}, at=box["began"] + made["first"])
            box["began"] = start - made["first"]
            box["whole"] = speech.was_whole({"id": name})
        else:
            box["began"] = time.time()
            code, said = kit.run("/usr/bin/afplay", speech.state["folder"] / f"{name}.wav", limit=90)
            box["whole"] = code == 0
            box["took"], box["said"] = time.time() - box["began"], said[:200]
    except Exception as error:
        box["error"] = f"{type(error).__name__} {error}"[:300]


def transcript(recall, since, until):
    text = kit.run(kit.APP / "recall", "transcript", "list", "--since", "90m", "--json", env=recall.env)[1]
    if "[" not in text:
        return []
    try:
        rows = json.JSONDecoder().raw_decode(text[text.index("["):])[0]
    except ValueError:
        return []
    if not all(isinstance(row, dict) for row in rows):
        return []
    stream = "mic" if PART == "mic" else "system"
    return sorted(((kit.seconds(row["start"]), row["text"]) for row in rows if row["stream"] == stream and since - 2 <= kit.seconds(row["start"]) <= until), key=lambda row: row[0])


def lost_words(passage, rows, began):
    said = [word for word, _, _ in passage["words"]]
    heard = [word for _, text in rows for word in plain(text)]
    matched = set()
    for block in difflib.SequenceMatcher(None, said, heard, autojunk=False).get_matching_blocks():
        matched.update(range(block.a, block.a + block.size))
    return [(index, word, began + start, began + end) for index, (word, start, end) in enumerate(passage["words"]) if index not in matched], len(heard) - len(matched)


def one_case(recall, passage, case, turn):
    start_state(case)
    box = {}
    talker = threading.Thread(target=say_it, args=(passage, box), daemon=True)
    begun = time.time()
    talker.start()
    while "began" not in box and "error" not in box:
        time.sleep(0.01)
    result = {"part": PART, "case": case, "round": turn, "voice": passage["voice"]}
    try:
        if "error" not in box:
            time.sleep(max(0, box["began"] + passage["change"] - time.time()))
            result["changes"] = change(case)
    except Exception as error:
        result["test_failed"] = f"{type(error).__name__} {error}"[:300]
    talker.join(120)
    until = box.get("began", begun) + passage["seconds"]
    time.sleep(QUIET_AFTER)
    for _ in range(8):
        rows = transcript(recall, begun, until)
        if rows and any(at > until - 12 for at, _ in rows):
            break
        time.sleep(2)
    began = box.get("began", begun)
    lost, added = lost_words(passage, rows, began)
    changes = result.get("changes") or []
    first, last = (changes[0], changes[-1]) if changes else (None, None)
    near = [one for one in lost if first and one[3] >= first - 3 and one[2] <= last + 30]
    run_of = []
    for one in near:
        if one[3] >= first - 1.5 and (not run_of or one[0] - run_of[-1][0] <= 3):
            run_of.append(one)
    result.update(
        began=began, words=len(passage["words"]), lost=len(lost), added=added, lost_near=len(near),
        lost_words=[word for _, word, _, _ in lost], whole=box.get("whole"), took=box.get("took"),
        quiet_from=round(run_of[0][2] - first, 1) if run_of else None,
        quiet_until=round(run_of[-1][3] - first, 1) if run_of else None,
        after_the_last=round(max(0.0, run_of[-1][3] - last), 1) if run_of else 0.0,
        came_back=not lost or lost[-1][0] < len(passage["words"]) - 6,
        heard=" / ".join(f"{at - began:.0f}: {text}" for at, text in rows),
        devices=[(round(at - began, 2), said) for at, said in events if begun <= at <= until + QUIET_AFTER],
        status=[(round(at - began, 2), line) for at, line in states if begun - 60 <= at <= until + QUIET_AFTER][-12:],
    )
    problem = box.get("error") or (None if box.get("whole") else "the test's own sound broke off")
    if problem and "test_failed" not in result:
        result["test_failed"] = problem
    if first and PART == "mic":
        fell_to = chosen("INPUT", last + 2)
        result["then"] = fell_to
        if fell_to not in (A, B, speech.DRIVER):
            result["test_failed"] = f"macOS chose a microphone that can't hear the voice: {fell_to}"
            tell(f"input {A}")
    if first and PART == "call":
        result["mac_silent"] = silent_stretch(first - 1, min(until, last + 12))
    result["log"] = log_lines(recall, begun, until + QUIET_AFTER, began)
    taps = [at for at, line in result["log"] if line.startswith("mic tap")]
    if first and PART == "mic":
        result["hears_again_after"] = [round(at - (first - began), 1) for at in taps if at > first - began]
    results.append(result)
    (OUT / "result.json").write_text(json.dumps(results, indent=1))
    if case == "same":
        good = result["lost"] <= 3
    else:
        good = result["came_back"] and result["after_the_last"] <= LONGEST
    word = "TEST FAILED" if "test_failed" in result else "GOOD" if good else "NOT GOOD"
    kit.say("CASE", PART, case, turn, passage["voice"], word, "| lost", result["lost"], "of", result["words"], "near the change", result["lost_near"], "| missing from", result["quiet_from"], "to", result["quiet_until"], "s after the change | after the last change", result["after_the_last"], "s | hears again", result.get("hears_again_after"), "| came back", result["came_back"], "| the Mac itself silent for", result.get("mac_silent"), "|", result.get("test_failed", ""))
    kit.say("   LOST", result["lost_words"], "| ADDED", added)
    for at, line in result["status"]:
        if at > passage["change"] - 1:
            kit.say("   MENU", at, line)
    for at, line in result["log"][:14]:
        kit.say("   LOG", at, line)


def log_lines(recall, since, until, began):
    text = kit.run(
        "/usr/bin/log", "show", "--info", "--style", "compact", "--start", time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since)),
        "--end", time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(until + 1)), "--predicate",
        f'processID == {recall.process.pid} AND subsystem == "io.github.harsha0912.recall" AND category == "audio"', limit=120)[1]
    found = []
    for line in text.splitlines():
        parts = re.match(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\.(\d{3}).*?\[io\.github\.harsha0912\.recall:audio\] (.*)", line)
        if parts:
            found.append((round(time.mktime(time.strptime(parts[1], "%Y-%m-%d %H:%M:%S")) + int(parts[2]) / 1000 - began, 2), parts[3][:260]))
    return found


def hello(recall):
    limit = time.time() + 180
    while time.time() < limit and not any("mic recording" in line for _, line in states[-1:]):
        time.sleep(0.5)
    if PART == "call":
        kit.say(kit.run(kit.APP / "recall", "call-mode", "on", env=recall.env))
        while time.time() < limit and "system recording" not in states[-1][1]:
            time.sleep(0.5)
    kit.say("SOUND", states[-1] if states else "no status")
    for _ in range(4):
        start = time.time()
        if PART == "mic":
            speech.play({"id": "hello"})
        else:
            kit.run("/usr/bin/afplay", speech.state["folder"] / "hello.wav")
        for _ in range(30):
            time.sleep(1)
            rows = transcript(recall, start, time.time())
            if len(speech.heard_words(" ".join(text for _, text in rows), ["morning", "test", "microphone"])) >= 2:
                kit.say("HELLO", rows)
                return
    raise RuntimeError("the test sentence never arrived, so nothing after it would count")


def report():
    for case in CASES[PART]:
        ran = [one for one in results if one["case"] == case and "test_failed" not in one]
        failed = sum(one["case"] == case and "test_failed" in one for one in results)
        if not ran:
            kit.say("RESULT", PART, case, "nothing counted, the test itself failed", failed, "times")
            continue
        shares = {name: sorted(one.get(name) or 0 for one in ran) for name in ("lost", "lost_near", "after_the_last")}
        kit.say("RESULT", PART, case, "| runs", len(ran), "| test failed", failed, "| came back", sum(one["came_back"] for one in ran), "| words lost", shares["lost"], "| near the change", shares["lost_near"], "| seconds after the last change", shares["after_the_last"], "| hears again", [one.get("hears_again_after") for one in ran])


def main():
    if PART not in CASES or not speech.on_githubs_mac():
        raise RuntimeError("Only mic or call, only for GitHub's Macs.")
    OUT.mkdir(parents=True, exist_ok=True)
    kit.prepare()
    own_player()
    speech.prepare(kit.WORK, dict(os.environ))
    passages = [make_passage(voice) for voice in ("Samantha", "Daniel", "Karen")]
    kit.say("PASSAGE", [(one["voice"], round(one["seconds"], 1), "change at", round(one["change"], 1)) for one in passages])
    start_devices()
    for name in ("A", "B"):
        tell(f"make {name} {speech.DRIVER}")
    tell(f"input {A}")
    if PART == "call":
        tell(f"make C {other}")
        start_listener()
    time.sleep(3)
    watcher, until = start_watcher()
    time.sleep(20)
    kit.say("RECALL STARTED BY THE TEST", round(time.time(), 1))
    recall = kit.Recall("sound", None)
    over = threading.Event()
    threading.Thread(target=watch_status, args=(recall, over), daemon=True).start()
    try:
        hello(recall)
        for turn in range(ROUNDS):
            for case in CASES[PART]:
                if case == "same" and turn % 3:
                    continue
                if recall.process.poll() is not None:
                    raise RuntimeError("Recall ended by itself")
                try:
                    one_case(recall, passages[turn % 3], case, turn + 1)
                except Exception as error:
                    results.append({"part": PART, "case": case, "round": turn + 1, "test_failed": f"{type(error).__name__} {error}"[:300]})
                    kit.say("CASE", PART, case, turn + 1, "TEST FAILED", results[-1]["test_failed"])
    finally:
        over.set()
        report()
        kit.say("AT THE END", recall.state().get("sources"))
        kit.say("RECALL QUIT ON PURPOSE", round(time.time(), 1))
        recall.quit()
        kit.say("RECALL ENDED, code", recall.process.poll(), "at", round(time.time(), 1))
        end_watcher(watcher, until)
    return True


if __name__ == "__main__":
    code = 1
    try:
        code = 0 if main() else 1
    except Exception as error:
        kit.say("TROUBLE", type(error).__name__, str(error)[:500])
    finally:
        try:
            speech.close()
            if helper and helper.poll() is None:
                helper.stdin.close()
                helper.wait(15)
        except (OSError, subprocess.TimeoutExpired) as error:
            kit.say("TROUBLE at the end", error)
        finally:
            for child in kit.children:
                kit.end(child)
        seal()
        if speech.state.get("log") and speech.state["log"].exists():
            shutil.copy2(speech.state["log"], OUT / "speech.jsonl")
    counted = sum("test_failed" not in one for one in results)
    kit.say("COMPLETE", PART, ROUNDS, "rounds, counted", counted, "of", len(results), "code", code)
    sys.exit(code)
