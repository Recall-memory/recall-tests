import json, os, pathlib, subprocess, sys, time

if os.environ.get("GITHUB_ACTIONS") != "true" or pathlib.Path.home() != pathlib.Path("/Users/runner"):
    sys.exit("Only for a GitHub Mac")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import aiapp
from aiapp import FOLDER, Chat, fresh, keep, tell, until
from ticket import SHOP, drive, when

HISTORY = pathlib.Path.home() / "Library/Application Support/Recall"


SIGNS = {"old": ("ticket is number", "walrus.txt"), "new": ("parcel is number", "otter.txt")}


def saved():
    try:
        return "com.apple.TextEdit" in json.loads((HISTORY / "config.json").read_text()).get("claudeHiddenBundleIDs", [])
    except (OSError, ValueError):
        return False


def show(name, text):
    file = pathlib.Path.home() / "Documents" / name
    file.write_text(text)
    subprocess.run(["/usr/bin/open", "-a", "TextEdit", str(file)], stdin=subprocess.DEVNULL)
    time.sleep(14)
    drive("shop", 90)
    time.sleep(8)
    return str(file)


def look(chat, stage):
    shown, silent = {"old": [], "new": []}, []
    questions = [("search", {"q": q}) for q in ("blue walrus", "5593", "green otter", "8264")] + [("get_timeline", {"since": "30m", "limit": 200}), ("get_current_context", {})]
    for tool, words in questions:
        label = " ".join([tool, words.get("q", "")]).strip()
        answer = chat.call(tool, **words)
        keep(f"3 {stage}, {label}", answer[:3000])
        plain = answer.lower().replace("*", "")
        for name, signs in SIGNS.items():
            if any(sign in plain for sign in signs):
                shown[name].append(label)
        if answer.startswith(("NO ANSWER", "ERROR")):
            silent.append(label)
    return shown, silent


def judge(number, ok, text):
    tell("GOOD" if ok else "MISS", f"{number}. {text}")


def main():
    (FOLDER / "pics").mkdir(exist_ok=True)
    (FOLDER / "site").mkdir()
    (FOLDER / "site/shop.html").write_text(SHOP)
    server = subprocess.Popen(["/usr/bin/python3", "-I", "-m", "http.server", "8123", "--bind", "127.0.0.1", "--directory", str(FOLDER / "site")], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    tell("NOTE", f"the data folder exists before the chat: {HISTORY.exists()}")
    chat = Chat("early")
    text = chat.call("search", q="garden shop invoices")
    keep("1 before the first start", text)
    if "no history is there yet" not in text:
        tell("NOTE", "wrong version: the first answer isn't the one this test is for, so nothing is tested")
        chat.close()
        server.kill()
        sys.exit(5)
    judge(1, "ot recorded" in text or "No recordings" in text or "othing" in text and "record" in text, f"before Recall's first start the chat says: {text[:120]!r}")
    drive("way-ready", 420)
    os.environ["CHOICE_FILE"] = show("Walrus.txt", "The blue walrus ticket is number 5593.\n")
    took, text = until("a new chat", 90, 5, lambda: fresh("search", q="garden shop invoices"), lambda text: "2.7.1" in text)
    tell("NOTE", f"a new chat finds the page: {took is not None}, so there is a history")
    took, text = until("2 the same chat", 60, 5, lambda: chat.call("search", q="garden shop invoices"), lambda text: "2.7.1" in text)
    judge(2, took is not None and chat.child.poll() is None, f"the same open chat finds the page: {took is not None}, still the same process: {chat.child.poll() is None}")
    before, failed = look(chat, "before")
    part = drive("choose", 180)
    box, rule = "CHOICE BOX" in part, saved()
    show("Otter.txt", "The green otter parcel is number 8264.\n")
    after, silent = look(chat, "after")
    rule = rule and saved()
    own = drive("see-own", 120)
    seen = "OWN 5593 true" in own and "OWN 8264 true" in own
    proof = f"message {box}, saved {rule}, before {before} failed {failed}, after {after} failed {silent}, Recall's own search has both {seen}"
    counts = box and rule and seen and len(before["old"]) >= 4 and not failed and not silent
    keep("3 RESULT", (f"tested, nothing came out {not after['old'] and not after['new']}: " if counts else "not hidden or not seen, so not tested: ") + proof)
    tell("NOTE", "3. hidden app: checked, the result is in the sealed file")
    part = drive("quit-all", 90)
    asked = when(part, "QUIT AT") or time.time()
    while chat.child.poll() is None and time.time() < asked + 40:
        time.sleep(0.2)
    ended = time.time() - asked
    judge(4, chat.child.poll() is not None and ended <= 13, f"after Quit & Close AI Connections from the menu the chat's process ended: {chat.child.poll() is not None}, at most {ended:.0f} s later")
    server.kill()
    tell("COMPLETE", "the early chat part")


main()
