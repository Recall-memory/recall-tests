#!/usr/bin/python3
"""Ten made-up sentences into the microphone with Safari closed, then with Safari in front, Call Mode off and on.
Only for a throwaway GitHub Mac. Usage: safari.py ZIP"""
import functools, http.server, json, os, pathlib, re, shutil, subprocess, sys, threading, time

HERE = pathlib.Path(__file__).resolve().parent
for folder in ("BothDisplays", "Remarks"):
    sys.path.insert(0, str(HERE.parent / folder))
import run as kit
import speech

OUT = pathlib.Path(os.environ["RUNNER_TEMP"]) / "safari-speech"
APART = 6.0
PLAN = [{"id": one["id"], "text": one["text"], "important": one["important"], "kind": "fast" if one["kind"] == "fast" else "plain", "rate": one.get("rate")} for one in json.loads((HERE.parent / "Remarks/remarks.json").read_text())["remarks"]]
PARTS = [("Safari closed", False, False), ("Safari closed, Call Mode on", False, True), ("Safari in front, Call Mode off", True, False), ("Safari in front, Call Mode on", True, True)]
results, fetched = {}, []


def words(text):
    return re.findall(r"[a-z0-9]+(?:'[a-z]+)?", text.lower())


def missing(important, text):
    have, place, lost = words(text), 0, []
    for item in important:
        found = [(at, at + len(words(way))) for way in item.split("|") for at in range(place, len(have) - len(words(way)) + 1) if have[at:at + len(words(way))] == words(way)]
        if found:
            place = min(found)[1]
        else:
            lost.append(item)
    return lost


def rows(recall, stream):
    text = kit.run(kit.APP / "recall", "transcript", "list", "--since", "60m", "--json", env=recall.env)[1]
    if "[" not in text:
        return []
    try:
        found = json.JSONDecoder().raw_decode(text[text.index("["):])[0]
    except ValueError:
        return []
    return [(kit.seconds(row["start"]), kit.seconds(row["end"]), row["text"]) for row in found if isinstance(row, dict) and row.get("stream") == stream]


def sound_line(recall):
    return next((line.replace("\n", " ") for line in recall.state().get("sources") or [] if line.startswith("Audio")), "no line about sound")


def in_front():
    name = kit.run("/usr/bin/lsappinfo", "front")[1].split()
    return kit.run("/usr/bin/lsappinfo", "info", "-only", "name", name[0])[1] if name else "nobody"


def serve():
    folder = kit.WORK / "safari-page"
    folder.mkdir()
    (folder / "index.html").write_text("<!doctype html><title>Garden Shop</title><h1>Garden Shop</h1><p>Two watering cans and a basil plant.</p>")

    class Handler(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *_):
            if self.path.startswith("/index.html"):
                fetched.append(time.time())

    handler = functools.partial(Handler, directory=str(folder))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{server.server_port}/index.html"


def close_safari():
    kit.run("/usr/bin/pkill", "-x", "Safari")
    time.sleep(2)


def type_address(address):
    """As a person does it: a new window, the address typed, Return."""
    began = time.time()
    kit.run("/usr/bin/open", "-a", "Safari")
    time.sleep(6)
    if "Safari" not in in_front():
        return False
    kit.run(kit.WORK / "helper", "type", address.removeprefix("http://"))
    kit.run(kit.WORK / "helper", "keys", "return")
    time.sleep(4)
    return any(at > began for at in fetched) and "Safari" in in_front()


def show_safari(address):
    for _ in range(6):
        kit.run("/usr/bin/open", "-a", "Safari", address)
        time.sleep(3)
        if "Safari" in in_front():
            return True
    return False


def hello(recall):
    limit = time.time() + 180
    while "mic recording" not in sound_line(recall) and time.time() < limit:
        time.sleep(0.5)
    for _ in range(4):
        start, end = speech.play({"id": "hello"})
        while time.time() < end + 45:
            time.sleep(1)
            text = " ".join(one[2] for one in rows(recall, "mic") if one[0] >= start - 3)
            if len(speech.heard_words(text, ["morning", "test", "microphone"])) >= 2:
                kit.say("HELLO", round(time.time() - end, 1), "s after its end:", text)
                return
    raise RuntimeError("the test sentence never arrived, so nothing after it would count")


def one_part(recall, name, with_safari, call, address):
    close_safari()
    if with_safari:
        typed = type_address(address)
        kit.say("ADDRESS", "typed" if typed else "NOT typed, opened by a link instead")
        if not typed and not show_safari(address):
            raise RuntimeError("Safari didn't come to the front")
    kit.say(kit.run(kit.APP / "recall", "call-mode", "on" if call else "off", env=recall.env))
    time.sleep(12)
    kit.say("PART", name, "| in front", in_front(), "|", sound_line(recall))
    player = None
    began, lines, said = time.time(), {}, []
    if call:
        player = kit.spawn(kit.WORK / "player.log", "/usr/bin/afplay", kit.WORK / "speech/other.wav")
    for one in PLAN:
        front = in_front()
        if with_safari and "Safari" not in front:
            show_safari(address)
            front = in_front()
        try:
            start, end = speech.play(one, at=time.time() + APART)
            said.append({"id": one["id"], "start": start, "end": end, "front": front, "whole": speech.was_whole(one)})
        except Exception as error:
            said.append({"id": one["id"], "error": f"{type(error).__name__} {error}"[:200], "whole": False})
        line = re.sub(r"\d+ clips? saved", "clips saved", sound_line(recall))
        lines[line] = lines.get(line, 0) + 1
    time.sleep(12)
    if player:
        kit.end(player)
    limit, found = time.time() + 40, []
    while time.time() < limit:
        found = rows(recall, "mic")
        if found and found[-1][1] >= said[-1].get("start", 0):
            break
        time.sleep(2)
    for one, wanted in zip(said, PLAN):
        if "start" in one:
            one["heard"] = " ".join(text for start, end, text in found if start <= one["end"] + 2 and end >= one["start"] - 1)
            one["missing"] = missing(wanted["important"], one["heard"])
    counted = [one for one in said if one["whole"] and "start" in one and (not with_safari or "Safari" in one["front"])]
    others = [one[2] for one in rows(recall, "system") if one[0] >= began]
    results[name] = {"said": said, "counted": len(counted), "arrived": sum(not one["missing"] for one in counted), "status": lines, "app_sound_lines": len(others)}
    kit.say("RESULT", name, "| arrived", results[name]["arrived"], "of", len(counted), "| not counted", len(said) - len(counted), "| lines of app sound", len(others) if call else "not asked")
    for one in said:
        kit.say("  ", one["id"], "error " + one["error"] if "error" in one else ("all" if not one["missing"] else f"missing {one['missing']}") + f" | {one['heard']!r}")
    for line, times in lines.items():
        kit.say("   STATUS", times, "times:", line)


def main():
    if not speech.on_githubs_mac():
        raise RuntimeError("Only for GitHub's Macs.")
    OUT.mkdir(parents=True, exist_ok=True)
    kit.prepare()
    speech.prepare(kit.WORK, dict(os.environ))
    for one in PLAN:
        speech.make(one)
    speech.must("other voice", "/usr/bin/say", "-v", speech.state["clip_voice"], "-o", kit.WORK / "speech/other.aiff", (speech.CLIP + " ") * 14, limit=300)
    speech.must("other voice", "/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@48000", "-c", "1", kit.WORK / "speech/other.aiff", kit.WORK / "speech/other.wav")
    address = serve()
    close_safari()
    recall = kit.Recall("safari", None)
    try:
        hello(recall)
        for name, with_safari, call in PARTS:
            try:
                one_part(recall, name, with_safari, call, address)
            except Exception as error:
                kit.say("PART FAILED", name, type(error).__name__, str(error)[:300])
    finally:
        (OUT / "result.json").write_text(json.dumps(results, indent=1))
        close_safari()
        kit.say("RECALL QUIT ON PURPOSE", round(time.time(), 1))
        recall.quit()
    if len(results) < len(PARTS) or any(one["counted"] < 9 for one in results.values()):
        kit.say("NOT PROVEN, the test itself lost sentences or a part")
        return False
    for name, with_safari, call in PARTS:
        if with_safari:
            plain = results[next(one for one, open_too, same in PARTS if not open_too and same == call)]
            fewer = plain["arrived"] - results[name]["arrived"]
            kit.say("COMPARED", name, "|", fewer, "fewer than with Safari closed |", "GOOD" if fewer <= 1 else "NOT GOOD", "| lines of app sound", results[name]["app_sound_lines"], "against", plain["app_sound_lines"])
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
        finally:
            for child in kit.children:
                kit.end(child)
        if speech.state.get("log") and speech.state["log"].exists():
            shutil.copy2(speech.state["log"], OUT / "speech.jsonl")
    kit.say("COMPLETE, code", code)
    sys.exit(code)
