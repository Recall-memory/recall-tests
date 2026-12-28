import datetime, json, os, re, subprocess, threading, time

import sys, pathlib
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import aiapp, speech
from aiapp import DRIVE, FOLDER, Chat, keep, picture, tell

SAID = [
    ("export", "I click the export button here, and it says export failed.", ["export", "button", "failed"], "shop-export", 1.2),
    ("color", "This heading should be green. No, sorry, dark blue.", ["heading", "green", "blue"], None, 0),
    ("save", "And when I press save, nothing happens at all.", ["press", "save", "nothing"], "shop-save", 1.0),
]
SHOP = """<!doctype html><meta charset=utf-8><title>Garden Shop invoices</title><style>body{margin:0;font:18px Helvetica}h1{margin:0;padding:20px;height:60px;color:#a33}button{position:absolute;left:0;width:520px;font-size:28px}#a{top:130px;height:180px}#b{top:350px;height:180px}p{position:absolute;left:560px;top:150px;font-size:24px}</style><h1>Garden Shop invoices, version 2.7.1</h1><button id=a onclick="document.getElementById('m').textContent='Export failed. Error 4471: the invoice list is empty.'">Export invoices</button><button id=b>Save draft</button><p id=m>12 invoices are open.</p>"""


def drive(mode, limit=240):
    with open(FOLDER / "driver.txt", "a") as file:
        file.write(f"== {mode}\n")
        file.flush()
        code = subprocess.run([DRIVE, mode], stdin=subprocess.DEVNULL, stdout=file, stderr=file, timeout=limit, env={**os.environ, "WALK_DIR": str(FOLDER), "WALK_VOLUME": "Recall"}).returncode
    part = (FOLDER / "driver.txt").read_text(errors="replace").rsplit(f"== {mode}\n", 1)[1]
    for line in part.splitlines():
        cells = line.split("\t")
        if cells[0] == "EVT" and cells[2] in ("note", "good", "miss"):
            tell(cells[2].upper(), f"{mode}: {cells[3]}")
    return part


def microphone():
    try:
        return json.loads((pathlib.Path.home() / "Library/Application Support/Recall/app-status.json").read_text()).get("microphone")
    except (OSError, ValueError):
        return None


def when(part, name):
    found = re.search(rf"{name} ([0-9.]+)", part)
    return float(found[1]) if found else None


def unix(text):
    return datetime.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


def pages(chat, tool, since, until, **more):
    answers, words = [], {"since": since, "until": until, **more}
    for _ in range(12):
        text = chat.call(tool, **words)
        answers.append(text)
        try:
            page = json.loads(text)
        except ValueError:
            break
        if not page.get("hasMore"):
            break
        if tool == "get_timeline":
            words["until"] = page["nextUntil"]
        else:
            words["since"] = page["nextSince"]
    (FOLDER / f"{tool}.json").write_text(json.dumps(answers, indent=1))
    return "\n".join(answers)


def without_marker(spoken):
    chat = Chat("last-10-minutes")
    speech_page = chat.call("get_transcript", since="10m", micOnly=True)
    (FOLDER / "last-10-minutes-first.json").write_text(speech_page)
    keep("last 10 minutes, speech", speech_page[:3000])
    try:
        page = json.loads(speech_page)
        note = json.dumps({key: value for key, value in page.items() if key != "entries"})
    except ValueError:
        page, note = {}, speech_page
    keep("last 10 minutes, note", note)
    ends = re.findall(r"20\d\d-\d\d-\d\dT[0-9:.]+(?:Z|[+-]\d\d:\d\d)", note)
    tell("GOOD" if ends else "MISS", f"last 10 minutes: the answer names its exact end: {bool(ends)}")
    end = max(ends, key=unix) if ends else datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    since = datetime.datetime.fromtimestamp(unix(end) - 600, datetime.timezone.utc).isoformat(timespec="seconds")
    heard = pages(chat, "get_transcript", since, end, micOnly=True)
    seen = pages(chat, "get_timeline", since, end)
    for kind in ("get_transcript", "get_timeline"):
        os.replace(FOLDER / f"{kind}.json", FOLDER / f"last-10-{kind}.json")
    for name, words, _, _, whole in spoken:
        have = [word for word in words if word in heard.lower()]
        tell("GOOD" if len(have) == len(words) else "MISS" if whole else "NOTE", f"last 10 minutes, remark {name}: {len(have)} of {len(words)} words")
    for name, words in (("the page", "Garden Shop invoices"), ("the version", "2.7.1"), ("the error after the click", "4471")):
        tell("GOOD" if words in seen else "MISS", f"last 10 minutes, screen text, {name}: {words in seen}")
    chat.close()


def main():
    (FOLDER / "pics").mkdir(exist_ok=True)
    (FOLDER / "site").mkdir()
    (FOLDER / "site/shop.html").write_text(SHOP)
    server = subprocess.Popen(["/usr/bin/python3", "-I", "-m", "http.server", "8123", "--bind", "127.0.0.1", "--directory", str(FOLDER / "site")], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    speech.prepare(FOLDER, dict(os.environ))
    for name, text, *_ in SAID:
        speech.make({"id": name, "text": text})
    speech.make({"id": "first", "text": "Good morning. I am trying out the garden shop now."})
    speech.make({"id": "next", "text": "This sentence is about a wooden bridge over the river."})
    drive("way-ready", 420)
    asked = time.time()
    while microphone() != "granted" and time.time() - asked < 30:
        time.sleep(1)
    if microphone() != "granted":
        tell("NOTE", f"DOESN'T COUNT: Recall has no microphone access, it says {microphone()!r}")
        picture("no-microphone-access")
        speech.close()
        server.kill()
        tell("COMPLETE", "the ticket part, stopped before the first word")
        raise SystemExit(3)
    _, first_end = speech.play({"id": "first"})
    drive("marker-on", 200)
    look = lambda: aiapp.fresh("get_transcript", since="30m", micOnly=True)
    took, _ = aiapp.until("first sentence, nobody speaks", 45, 8, look, lambda text: "garden" in text.lower())
    tell("NOTE", f"the first sentence is {'there' if took is not None else 'not there'} {time.time() - first_end:.0f} s after it, before anybody speaks again")
    _, next_end = speech.play({"id": "next"})
    took, text = aiapp.until("first sentence, after the next one", 420, 8, look, lambda text: "garden" in text.lower() and "bridge" in text.lower())
    for name, word, whole in (("first", "garden", speech.was_whole({"id": "first"})), ("next", "bridge", speech.was_whole({"id": "next"}))):
        there = word in (text or "").lower()
        tell("GOOD" if there else "MISS" if whole else "NOTE", f"the {name} sentence is in the transcript: {there}, {time.time() - next_end:.0f} s after the next one, whole {whole}")
    drive("shop")
    start = when(drive("mark-start"), "MARKED")
    time.sleep(2)
    spoken = []
    for name, _, words, action, after in SAID:
        hand = None
        if action:
            hand = threading.Timer(after, lambda action=action: drive(action, 60))
            hand.start()
        began, ended = speech.play({"id": name})
        spoken.append((name, words, began, ended, speech.was_whole({"id": name})))
        if hand:
            hand.join()
        time.sleep(4)
    part = drive("mark-stop")
    stop = when(part, "STOPPED")
    command = re.search(r"\$recall-context from (\S+) to (\S+)", part)
    if not command:
        tell("MISS", "no marker command, so only the way without it is tried")
        time.sleep(35)
        without_marker(spoken)
        server.kill()
        tell("COMPLETE", "the ticket part, without the marker")
        return
    first, last = command[1], command[2]
    tell("NOTE", f"the copied range starts {unix(first) - start:+.1f} s from the first gesture and ends {unix(last) - stop:+.1f} s from the last one")
    for name, _, began, ended, whole in spoken:
        inside = unix(first) <= began and ended <= unix(last)
        tell("GOOD" if inside else "MISS", f"remark {name} lies inside the copied range: {inside}, whole {whole}")
    time.sleep(35)
    without_marker(spoken)
    chat = Chat("ticket")
    heard = pages(chat, "get_transcript", first, last, micOnly=True)
    for name, words, _, _, whole in spoken:
        have = [word for word in words if word in heard.lower()]
        tell("GOOD" if len(have) == len(words) else "MISS" if whole else "NOTE", f"marked range, remark {name}: {len(have)} of {len(words)} words in the transcript")
    seen = pages(chat, "get_timeline", first, last)
    for name, words in (("the page", "Garden Shop invoices"), ("the version", "2.7.1"), ("the error after the click", "4471")):
        tell("GOOD" if words in seen else "MISS", f"screen text, {name}: {words in seen}")
    (FOLDER / "ticket-facts.json").write_text(json.dumps({"command": command[0], "spoken": spoken, "started": start, "stopped": stop}, indent=1))
    tell("NOTE", f"the names of the two buttons are in the screen text: {'Export invoices' in seen}, {'Save draft' in seen}")
    picture("ticket-end")
    chat.close()
    speech.close()
    server.kill()
    tell("COMPLETE", "the ticket part")


main()
