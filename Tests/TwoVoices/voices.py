#!/usr/bin/python3
"""One made-up remark over the voice of a made-up video, the same sound for two finished versions of Recall, in turn.
Only for a throwaway GitHub Mac. Usage: voices.py NEW.zip OLD.zip new,old,new,old TIMES"""
import array, json, os, pathlib, re, shutil, subprocess, sys, time, wave

HERE = pathlib.Path(__file__).resolve().parent
for folder in ("BothDisplays", "Remarks"):
    sys.path.insert(0, str(HERE.parent / folder))
import run as kit
import speech

OLD_ZIP, ORDER, TIMES = pathlib.Path(sys.argv[2]).resolve(), sys.argv[3].split(","), int(sys.argv[4])
OUT = pathlib.Path(os.environ["RUNNER_TEMP"]) / "two-voices"
COMMITS = {"new": kit.COMMIT, "old": "c57be40cbdab409ad8bdf4eb1b393b997139aabf"}
NAMES = {"new": "1.0.10", "old": "1.0.5"}
APPS = {"new": kit.APP, "old": kit.WORK / "old/app/build/Recall.app/Contents/MacOS"}
REMARK = next(one for one in json.loads((HERE.parent / "Remarks/remarks.json").read_text())["remarks"] if one["id"] == 7)
results = {"direct": [], "app": []}


def words(text):
    return re.findall(r"[a-z0-9]+", text.lower())


def arrived(text):
    have, place = words(text), 0
    for wanted in REMARK["important"]:
        if wanted not in have[place:]:
            return False
        place = have.index(wanted, place) + 1
    return True


def unpack_old():
    (kit.WORK / "old").mkdir()
    subprocess.run(["/usr/bin/ditto", "-x", "-k", str(OLD_ZIP), str(kit.WORK / "old")], check=True)
    if (kit.WORK / "old/commit.txt").read_text().strip() != COMMITS["old"]:
        raise RuntimeError("the older app is from another commit")
    for which, folder in APPS.items():
        kit.say("VERSION", NAMES[which], COMMITS[which], kit.run(folder / "recall", "--version")[1][:60], "| speech tool", kit.run("/usr/bin/shasum", "-a", "256", folder / "recall")[1][:16])


def sound_files():
    """The same mix as in the scene, with the room's noise, each time a little shifted."""
    made = array.array("f", speech.state["made"][7]["path"].read_bytes())
    noise, files = speech.room_noise(), []
    for turn in range(TIMES):
        ahead = int((0.5 + 0.013 * turn) * speech.RATE)
        whole = array.array("f", bytes(4 * ahead))
        whole.extend(made)
        whole.extend(array.array("f", bytes(4 * speech.RATE * 3)))
        for at in range(len(whole)):
            whole[at] += noise[(at + turn * 9_000) % len(noise)]
        path = OUT / f"scene-{turn}.wav"
        with wave.open(str(path), "wb") as sound:
            sound.setparams((1, 2, speech.RATE, 0, "NONE", ""))
            sound.writeframes(array.array("h", (int(max(-1, min(1, one)) * 32767) for one in whole)).tobytes())
        files.append(path)
    return files


def direct():
    env = dict(os.environ, RECALL_DATA_DIR=str(kit.WORK / "direct-data"), RECALL_MODELS_DIR=str(kit.WORK / "models"), RECALL_KEYCHAIN_SERVICE="crashtest.speech.model")
    for turn, path in enumerate(sound_files()):
        both = {}
        for which in (("new", "old") if turn % 2 == (ORDER[0] == "old") else ("old", "new")):
            done = subprocess.run([str(APPS[which] / "recall"), "transcribe", str(path), "--no-speakers", "--stream", "mic", "--json"], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=300)
            try:
                rows = json.JSONDecoder().raw_decode(done.stdout[done.stdout.index("["):])[0]
                both[which] = " / ".join(row["text"] for row in rows)
            except (ValueError, KeyError, TypeError):
                both[which] = None
                kit.say("DIRECT FAILED", NAMES[which], done.returncode, done.stderr[-200:])
        results["direct"].append(both)
        kit.say("DIRECT", turn, "| the same words in both versions", both.get("new") == both.get("old") and both.get("new") is not None)
        for which, text in sorted(both.items()):
            kit.say("  ", NAMES[which], "remark there" if text and arrived(text) else "REMARK MISSING", "|", text)


def rows(recall):
    text = kit.run(kit.APP / "recall", "transcript", "list", "--since", "60m", "--json", env=recall.env)[1]
    if "[" not in text:
        return []
    try:
        found = json.JSONDecoder().raw_decode(text[text.index("["):])[0]
    except ValueError:
        return []
    return [(kit.seconds(row["start"]), kit.seconds(row["end"]), row["text"]) for row in found if isinstance(row, dict) and row.get("stream") == "mic"]


def sound_line(recall):
    return next((line.replace("\n", " ") for line in recall.state().get("sources") or [] if line.startswith("Audio")), "no line about sound")


def hello(recall):
    limit = time.time() + 180
    while "mic recording" not in sound_line(recall) and time.time() < limit:
        time.sleep(0.5)
    for _ in range(4):
        start, end = speech.play({"id": "hello"})
        while time.time() < end + 45:
            time.sleep(1)
            if len(speech.heard_words(" ".join(one[2] for one in rows(recall) if one[0] >= start - 3), ["morning", "test", "microphone"])) >= 2:
                kit.say("HELLO", round(time.time() - end, 1), "s after its end")
                return
    raise RuntimeError("the test sentence never arrived")


def whole_app(which, turn, times):
    kit.APP = APPS[which]
    recall = kit.Recall(f"{which}-{turn}", None)
    try:
        hello(recall)
        time.sleep(5)
        scenes = []
        for _ in range(times):
            scene = {"version": NAMES[which], "turn": turn}
            try:
                scene["start"], scene["end"] = speech.play(REMARK)
                scene["whole"] = speech.was_whole(REMARK)
            except Exception as error:
                scene.update(whole=False, error=f"{type(error).__name__} {error}"[:200])
            scenes.append(scene)
            time.sleep(6)
        limit = time.time() + 45
        while time.time() < limit:
            found = rows(recall)
            if found and "start" in scenes[-1] and found[-1][1] >= scenes[-1]["start"] - 1:
                break
            time.sleep(2)
        time.sleep(3)
        found = rows(recall)
        for scene in scenes:
            if "start" in scene:
                own = [one for one in found if one[0] <= scene["end"] + 5 and one[1] >= scene["start"] - 8]
                scene["lines"] = [(round(one[0] - scene["start"], 1), round(one[1] - scene["start"], 1), one[2]) for one in own]
                scene["arrived"] = arrived(" ".join(one[2] for one in own))
            results["app"].append(scene)
            kit.say("SCENE", NAMES[which], "turn", turn, "|", scene.get("error") or ("TEST LOST SOUND" if not scene["whole"] else "remark there" if scene["arrived"] else "REMARK MISSING"), "|", " / ".join(f"{start:+.0f}: {text}" for start, _, text in scene.get("lines", [])))
        kit.say("SOUND", NAMES[which], sound_line(recall))
    finally:
        (OUT / "result.json").write_text(json.dumps(results, indent=1))
        kit.say("RECALL QUIT ON PURPOSE", round(time.time(), 1))
        recall.quit()


def report():
    same = [both for both in results["direct"] if both.get("new") is not None and both.get("old") is not None]
    kit.say("TOTAL DIRECT | both versions wrote the same words in", sum(both["new"] == both["old"] for both in same), "of", len(same), "| remark missing: 1.0.5", sum(not arrived(both["old"]) for both in same), "| 1.0.10", sum(not arrived(both["new"]) for both in same))
    for which in ("old", "new"):
        counted = [scene for scene in results["app"] if scene["version"] == NAMES[which] and scene["whole"] and "arrived" in scene]
        kit.say("TOTAL WHOLE APP", NAMES[which], "| remark missing", sum(not scene["arrived"] for scene in counted), "of", len(counted))


def main():
    if not speech.on_githubs_mac() or sorted(set(ORDER)) != ["new", "old"]:
        raise RuntimeError("Only for GitHub's Macs, and with both versions.")
    OUT.mkdir(parents=True, exist_ok=True)
    kit.prepare()
    unpack_old()
    speech.prepare(kit.WORK, dict(os.environ))
    speech.make(REMARK)
    kit.say("VOICES", speech.state["voice"], "over", speech.state["clip_voice"])
    try:
        direct()
        report()
        for turn, which in enumerate(ORDER):
            whole_app(which, turn, TIMES // ORDER.count(which))
    finally:
        (OUT / "result.json").write_text(json.dumps(results, indent=1))
        report()


if __name__ == "__main__":
    code = 1
    try:
        main()
        code = 0
    except Exception as error:
        kit.say("TROUBLE", type(error).__name__, str(error)[:500])
    finally:
        try:
            speech.close()
        finally:
            for child in kit.children:
                kit.end(child)
        if speech.state.get("log") and speech.state["log"].exists():
            shutil.copy2(speech.state["log"], OUT / "speech.jsonl")
    kit.say("COMPLETE, code", code)
    sys.exit(code)
