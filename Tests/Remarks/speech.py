"""Made-up speech into the virtual microphone of a throwaway GitHub Mac, with the real start and end of every sentence."""
import array, json, math, os, pathlib, queue, random, re, subprocess, threading, time, wave

HERE = pathlib.Path(__file__).resolve().parent
DRIVER, PACKAGE = "BlackHole2ch_UID", "BlackHole2ch-0.7.1.pkg"
SUM = "57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf"
RATE, WINDOW = 48000, 480
VOICES = ["Samantha", "Daniel", "Karen", "Moira", "Tessa"]
NORMAL, QUIET, ROOM, BELOW = -28.0, -40.0, -60.0, 15.0
QUIET_ONES, VIDEO_BEFORE, VIDEO_AFTER = {8}, 6.0, 3.0
WAIT_ONES, PAUSE = {2: 0.7}, 0.3
CLIP = "Pour the water slowly and close to the ground. Wet leaves can get spots. A young plant needs a little every day. An older one needs more, but only twice a week."
HELLO = "Good morning. This is a short test of the microphone."
state = {"made": {}, "last_end": None, "helper": None, "lines": None, "log": None}


def on_githubs_mac():
    return os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"


def out(*command, limit=120, env=None):
    done = subprocess.run([str(word) for word in command], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=limit)
    return done.returncode, (done.stdout + done.stderr).strip()


def must(name, *command, limit=120, env=None):
    code, text = out(*command, limit=limit, env=env)
    if code != 0:
        raise RuntimeError(f"{name}: code {code} {text[-400:]}")
    return text


def note(**what):
    with open(state["log"], "a") as file:
        file.write(json.dumps({"at": round(time.time(), 3), **what}) + "\n")
    print("SPEECH", json.dumps(what), flush=True)


def level(samples):
    return 20 * math.log10(max(math.sqrt(sum(one * one for one in samples) / max(len(samples), 1)), 1e-9))


def windows(samples):
    return [level(samples[at:at + WINDOW]) for at in range(0, len(samples) - WINDOW + 1, WINDOW)]


def spoken(samples):
    levels = windows(samples)
    limit = max(levels) - 35
    loud = [index for index, one in enumerate(levels) if one > limit]
    return levels, limit, loud[0], loud[-1] + 1


def pauses_in(samples):
    levels, limit, first, last = spoken(samples)
    found, began = [], None
    for index in range(first, last + 1):
        quiet = index < last and levels[index] <= limit
        if quiet and began is None:
            began = index
        if not quiet and began is not None:
            found.append((began, index))
            began = None
    return found


def without_long_pauses(samples, longest):
    most = int((longest - 0.05) * RATE / WINDOW)
    result, at = array.array("f"), 0
    for began, ended in pauses_in(samples):
        if ended - began > most:
            result.extend(samples[at:(began + most // 2) * WINDOW])
            at = (ended - (most - most // 2)) * WINDOW
    result.extend(samples[at:])
    return result


def with_pauses(samples, extra):
    holes = [(ended - began, (began + ended) // 2 * WINDOW) for began, ended in pauses_in(samples) if ended - began >= 9]
    places = sorted(sorted(holes, reverse=True)[:len(extra)], key=lambda one: one[1])
    result, at = array.array("f"), 0
    for (_, place), seconds in zip(places, extra):
        result.extend(samples[at:place])
        result.extend(array.array("f", bytes(4 * int(seconds * RATE))))
        at = place
    result.extend(samples[at:])
    return result, len(places)


def trimmed(samples):
    _, _, first, last = spoken(samples)
    return samples[max(0, first * WINDOW - RATE // 10):last * WINDOW + RATE * 3 // 20]


def loudness(samples, wanted):
    levels, limit, _, _ = spoken(samples)
    power = [10 ** (one / 10) for one in levels if one > limit]
    gain = 10 ** ((wanted - 10 * math.log10(sum(power) / len(power))) / 20)
    peak = max(abs(one) for one in samples) * gain
    if peak > 0.98:
        gain *= 0.98 / peak
    return array.array("f", (one * gain for one in samples))


def say(name, voice, text, rate=None):
    folder = state["folder"]
    pace = ["-r", rate] if rate else []
    must("say", "/usr/bin/say", "-v", voice, *pace, "-o", folder / f"{name}.aiff", text)
    must("afconvert", "/usr/bin/afconvert", "-f", "WAVE", "-d", f"LEI16@{RATE}", "-c", "1", folder / f"{name}.aiff", folder / f"{name}.wav")
    with wave.open(str(folder / f"{name}.wav")) as sound:
        if (sound.getframerate(), sound.getnchannels(), sound.getsampwidth()) != (RATE, 1, 2):
            raise RuntimeError(f"{name}: wrong sound format")
        whole = array.array("h", sound.readframes(sound.getnframes()))
    if not whole or max(map(abs, whole)) < 300:
        raise RuntimeError(f"{name}: the voice {voice} is silent")
    return array.array("f", (one / 32768 for one in whole))


def store(name, samples):
    path = state["folder"] / f"{name}.f32"
    path.write_bytes(samples.tobytes())
    return path


def room_noise(seconds=10):
    dice, held, result = random.Random(7), 0.0, array.array("f")
    for _ in range(seconds * RATE):
        held = 0.9 * held + dice.uniform(-1, 1)
        result.append(held)
    gain = 10 ** ((ROOM - level(result)) / 20)
    return array.array("f", (one * gain for one in result))


def heard_words(text, wanted):
    have = set(re.findall(r"[a-z]+", text.lower()))
    return [one for one in wanted if one in have]


def prepare(work, env):
    if not on_githubs_mac():
        raise RuntimeError("Only for GitHub's Macs.")
    work = pathlib.Path(work)
    folder = work / "speech"
    folder.mkdir(parents=True)
    state.update(folder=folder, log=folder / "speech.jsonl", hands=folder / "mic")
    must("compile", "/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "5", HERE / "mic.swift", "-o", state["hands"], limit=300)
    if DRIVER not in out(state["hands"], "devices")[1]:
        package = folder / PACKAGE
        must("download", "/usr/bin/curl", "-fsS", "-m", "120", "--retry", "3", "-o", package, f"https://existential.audio/downloads/{PACKAGE}", limit=500)
        if must("sum", "/usr/bin/shasum", "-a", "256", package).split()[0] != SUM:
            raise RuntimeError("The sound driver is another file than the one checked.")
        must("install", "/usr/bin/sudo", "-n", "/usr/sbin/installer", "-pkg", package, "-target", "/")
        if out("/usr/bin/sudo", "-n", "/bin/launchctl", "kickstart", "-k", "system/com.apple.audio.coreaudiod")[0] != 0:
            must("sound restart", "/usr/bin/sudo", "-n", "/usr/bin/killall", "coreaudiod")
        for _ in range(30):
            time.sleep(1)
            if DRIVER in out(state["hands"], "devices")[1]:
                break
    note(step="device", said=must("device", state["hands"], "prepare", DRIVER), devices=must("devices", state["hands"], "devices").splitlines())
    there = must("voices", "/usr/bin/say", "-v", "?")
    usable = [one for one in VOICES if re.search(rf"^{one}\s", there, re.M)]
    if len(usable) < 3:
        raise RuntimeError(f"Fewer than three voices: {usable}")
    turn = int(os.environ.get("REMARKS_RUN") or 0)
    state["voice"] = os.environ.get("REMARKS_VOICE") or usable[turn % len(usable)]
    state["clip_voice"] = next(one for one in usable if one != state["voice"])
    if state["voice"] not in usable:
        raise RuntimeError(f"No voice {state['voice']}, there are {usable}")
    hello = loudness(say("hello", state["voice"], HELLO), NORMAL)
    state["made"]["hello"] = finished("hello", hello, {"kind": "hello"})
    noise = store("noise", room_noise())
    state["lines"] = queue.Queue()
    state["helper"] = subprocess.Popen([str(state["hands"]), "play", DRIVER, str(noise)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    threading.Thread(target=read_lines, args=(state["helper"].stdout, state["lines"]), daemon=True).start()
    answer("PLAYER READY", 15)
    listener = subprocess.Popen([str(state["hands"]), "listen", DRIVER, "8"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    time.sleep(1.5)
    play({"id": "hello"})
    said = listener.communicate(timeout=30)[0].strip()
    peak = re.search(r"LEVEL 0 ([0-9.e-]+)", said)
    note(step="microphone hears the voice", said=said)
    if not peak or float(peak[1]) < 0.02:
        raise RuntimeError(f"The voice doesn't reach the microphone: {said}")
    tool = work / "app/build/Recall.app/Contents/MacOS/recall"
    began = time.time()
    own = dict(env, RECALL_DATA_DIR=str(folder / "model-data"), RECALL_KEYCHAIN_SERVICE="crashtest.speech.model")
    for attempt in range(3):
        code, text = out(tool, "transcribe", folder / "hello.wav", env=own, limit=600)
        found = heard_words(text, ["morning", "test", "microphone"])
        if code == 0 and len(found) >= 2:
            break
        time.sleep(20)
    note(step="speech model", seconds=round(time.time() - began, 1), attempts=attempt + 1, code=code, heard=found, said=text[-300:])
    if code != 0 or len(found) < 2:
        raise RuntimeError("The speech model isn't there or doesn't understand the test sentence.")
    return env


def finished(name, samples, about):
    _, _, first, last = spoken(samples)
    return {"path": store(name, samples), "first": first * WINDOW / RATE, "last": last * WINDOW / RATE, "seconds": len(samples) / RATE, **about}


def pace(text, samples):
    _, _, first, last = spoken(samples)
    return len(text.split()) / ((last - first) * WINDOW / RATE) * 60


def make(remark):
    name, text, voice = f"remark-{remark['id']}", remark["text"], state["voice"]
    wanted = remark.get("rate")
    fast = bool(wanted) or remark.get("kind") == "fast"
    wanted = wanted or (260 if fast else None)
    samples, asked = say(name, voice, text, wanted), wanted
    if fast:
        for _ in range(3):
            real = pace(text, samples)
            if abs(real - wanted) <= 0.05 * wanted:
                break
            asked = round(asked * wanted / real)
            samples = say(name, voice, text, asked)
    longest = remark.get("longest_pause")
    extra = [] if fast or longest else [WAIT_ONES.get(remark["id"], PAUSE)] * text.count(",")
    samples, pauses = with_pauses(trimmed(samples), extra)
    if longest:
        samples = without_long_pauses(samples, longest)
    quiet = remark["id"] in QUIET_ONES
    samples = loudness(samples, QUIET if quiet else NORMAL)
    if remark.get("kind") in ("video", "after_video"):
        _, _, first, last = spoken(samples)
        whole = loudness(say(f"{name}-clip", state["clip_voice"], CLIP), NORMAL)
        if remark["kind"] == "after_video":
            clip = whole[:spoken(whole)[3] * WINDOW]
            before = len(clip) / RATE + remark["pause"] - first * WINDOW / RATE
            clip.extend(array.array("f", bytes(4 * max(0, int(before * RATE) + len(samples) - len(clip)))))
        else:
            before = VIDEO_BEFORE
            length = int((VIDEO_BEFORE + VIDEO_AFTER) * RATE) + last * WINDOW
            clip = array.array("f", (whole[at % len(whole)] for at in range(length)))
        with wave.open(str(state["folder"] / f"{name}-clip-out.wav"), "wb") as sound:
            sound.setparams((1, 2, RATE, 0, "NONE", ""))
            sound.writeframes(array.array("h", (int(max(-1, min(1, one)) * 32767) for one in clip)).tobytes())
        inside = "" if os.environ.get("REMARKS_VIDEO") == "headphones" else "in the room"
        gain = 10 ** (-BELOW / 20) if inside else 0.0
        voice_from = int(before * RATE)
        mixed = array.array("f", (one * gain for one in clip))
        for at, one in enumerate(samples[:len(mixed) - voice_from]):
            mixed[voice_from + at] += one
        made = finished(name, mixed, {"video": inside or "headphones", "clip_voice": state["clip_voice"], "clip_text": CLIP, "pause": remark.get("pause")})
        made["first"], made["last"] = before + first * WINDOW / RATE, before + last * WINDOW / RATE
    else:
        made = finished(name, samples, {})
    said = made["last"] - made["first"]
    made.update(voice=voice, words_a_minute=round(len(text.split()) / said * 60), asked_rate=asked, quiet=quiet, longer_pauses=pauses, longest_pause=max((ended - began for began, ended in pauses_in(samples)), default=0) * WINDOW / RATE, after=remark.get("after_previous"), lead=made["first"] + 0.5)
    state["made"][remark["id"]] = made
    note(step="made", id=remark["id"], **{key: value for key, value in made.items() if key != "path"})
    return made


def save(remark, path):
    """Writes the exact sound of one remark, with the video's voice but without the room's noise, as a WAV file."""
    samples = array.array("f", state["made"][remark["id"]]["path"].read_bytes())
    with wave.open(str(path), "wb") as sound:
        sound.setparams((1, 2, RATE, 0, "NONE", ""))
        sound.writeframes(array.array("h", (int(max(-1, min(1, one)) * 32767) for one in samples)).tobytes())


def lead(remark):
    """Seconds between the call of play and the first word, at least."""
    return state["made"][remark["id"]]["lead"]


def read_lines(pipe, lines):
    for line in pipe:
        lines.put(line.strip())
    lines.put("HELPER ENDED")


def answer(start, limit):
    until = time.time() + limit
    while True:
        try:
            line = state["lines"].get(timeout=max(0.01, until - time.time()))
        except queue.Empty:
            raise RuntimeError(f"No '{start}' in {limit:.0f} s")
        if line.startswith(start):
            return line
        if line.startswith("STREAMS STILL ON"):
            note(step="warning", said=line)
            continue
        if line.startswith("ENDED"):
            continue
        raise RuntimeError(line)


def play(remark, at=None):
    """Says one sentence and returns the Unix times of its first and last sound. `at`: when the first word should begin."""
    made = state["made"][remark["id"]]
    settle()
    if made.get("after") is not None:
        if state["last_end"] is None:
            raise RuntimeError("The sentence before it wasn't said.")
        at = state["last_end"] + made["after"]
    earliest = time.time() + 0.15 + made["first"]
    if made.get("after") is not None and at < earliest:
        raise RuntimeError(f"Too late by {earliest - at:.2f} s for {made['after']} s after the sentence before.")
    at = max(at or 0, earliest)
    state["last_end"] = None
    beside = None
    if made.get("video"):
        beside = threading.Timer(max(0, at - made["first"] - time.time()), lambda: subprocess.Popen(["/usr/bin/afplay", str(state["folder"] / f"remark-{remark['id']}-clip-out.wav")], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    state["helper"].stdin.write(f"play {remark['id']} {at - made['first']:.4f} {made['path']}\n")
    state["helper"].stdin.flush()
    began = float(answer(f"BEGINS {remark['id']} ", 5).split()[2])
    if beside:
        beside.start()
    start, end = began + made["first"], began + made["last"]
    state["pending"] = (remark["id"], began + made["seconds"], start, end)
    time.sleep(max(0, end - time.time()))
    state["last_end"] = end
    return start, end


def settle():
    """Waits until the sound before is over, and says whether all of it reached the device."""
    pending = state.pop("pending", None)
    if not pending:
        return True
    name, over, start, end = pending
    until, whole = time.time() + max(0, over - time.time()) + 12, None
    while time.time() < until and whole is None:
        try:
            line = state["lines"].get(timeout=max(0.01, until - time.time()))
        except queue.Empty:
            break
        if line.startswith((f"ENDED {name} ", f"STUCK {name} ")):
            words = line.split()
            whole = words[0] == "ENDED" and float(words[2]) <= 0.05 and int(words[3]) <= 3
            note(step="said", id=name, start=round(start, 3), end=round(end, 3), whole=whole, lost_seconds=float(words[2]), lost_blocks=int(words[3]))
    if whole is None:
        note(step="said", id=name, start=round(start, 3), end=round(end, 3), whole=False, why="no answer from the player")
    state["whole"] = {**state.get("whole", {}), name: bool(whole)}
    return bool(whole)


def was_whole(remark):
    """False: the test lost a part of the sound itself, so this isn't a remark that counts."""
    settle()
    return state.get("whole", {}).get(str(remark["id"]), state.get("whole", {}).get(remark["id"], False))


def close():
    helper = state.get("helper")
    if not helper:
        return
    try:
        settle()
        helper.stdin.close()
        helper.wait(10)
    except (OSError, subprocess.TimeoutExpired):
        helper.kill()
    state["helper"] = None
