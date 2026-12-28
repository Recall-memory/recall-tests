import json, os, pathlib, subprocess, sys, time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from aiapp import FOLDER, Chat, tell
from ticket import SHOP, drive

HISTORY = pathlib.Path.home() / "Library/Application Support/Recall"
CONFIG = HISTORY / "config.json"
KEY, APP = "claudeHiddenBundleIDs", "com.apple.TextEdit"
FILES = {"old": ("Walrus.txt", "The blue walrus ticket is number 5593.\n", "blue walrus", "5593"), "new": ("Otter.txt", "The green otter parcel is number 8264.\n", "green otter", "8264")}
SIGNS = {"old": ("ticket is number", "walrus.txt"), "new": ("parcel is number", "otter.txt")}
result = open(FOLDER / "result.txt", "w", buffering=1)


def note(text):
    result.write(f"{time.strftime('%H:%M:%S', time.gmtime())} {text}\n")


def version():
    return subprocess.run(["/usr/libexec/PlistBuddy", "-c", "Print CFBundleShortVersionString", "/Applications/Recall.app/Contents/Info.plist"], stdin=subprocess.DEVNULL, capture_output=True, text=True).stdout.strip()


def show(name):
    subprocess.run(["/usr/bin/open", "-a", "TextEdit", str(pathlib.Path.home() / "Documents" / FILES[name][0])], stdin=subprocess.DEVNULL)
    time.sleep(14)
    drive("shop", 90)
    time.sleep(6)


def saved():
    try:
        return APP in json.loads(CONFIG.read_text()).get(KEY, [])
    except (OSError, ValueError):
        return False


def write(on):
    fields = json.loads(CONFIG.read_text()) if CONFIG.exists() else {}
    fields[KEY] = [APP] if on else []
    part = CONFIG.with_name("config.json.part")
    part.write_text(json.dumps(fields, indent=2))
    os.chmod(part, CONFIG.stat().st_mode & 0o777 if CONFIG.exists() else 0o600)
    os.replace(part, CONFIG)


def ask(stage, name, chat, files):
    asked = [(f"search {word}", "search", {"q": word}) for file in files for word in FILES[file][2:]]
    asked += [("timeline", "get_timeline", {"since": "30m", "limit": 200}), ("context", "get_current_context", {})]
    found, failed, apps, loose = {file: [] for file in files}, [], [], []
    for label, tool, words in asked:
        text = chat.call(tool, **words)
        note(f"FULL {stage}, {name} chat, {label}: {text[:4000]}")
        plain = text.lower().replace("*", "")
        if text.startswith(("NO ANSWER", "ERROR", "NO CONNECTION")):
            failed.append(label)
        for file in files:
            if any(sign in plain for sign in SIGNS[file]):
                found[file].append(label)
        if '"app":"textedit"' in plain or "textedit:" in plain:
            apps.append(label)
        if tool != "search" and any(word in plain for word in ("walrus", "otter", "5593", "8264")):
            loose.append(label)
    page = chat.call("search", q="garden shop invoices")
    alive = "garden shop" in page.lower()
    note(f"RESULT {stage}, {name} chat: {found}, the app itself {apps}, single words {loose}, failed {failed}, another page found {alive}")
    return found, failed, alive, apps + loose


def both(stage, kept, files):
    answers = [ask(stage, "open", kept, files)]
    chat = Chat(f"new-{stage}")
    answers.append(ask(stage, "new", chat, files))
    chat.close()
    return answers


def everything(answers):
    return all(alive and not failed and all({f"search {word}" for word in FILES[file][2:]} | {"timeline", "context"} <= set(labels) for file, labels in found.items()) for found, failed, alive, _ in answers)


def nothing(answers):
    return all(alive and not failed and not any(found.values()) and not other for found, failed, alive, other in answers)


def main():
    (FOLDER / "pics").mkdir(exist_ok=True)
    (FOLDER / "site").mkdir()
    (FOLDER / "site/shop.html").write_text(SHOP)
    server = subprocess.Popen(["/usr/bin/python3", "-I", "-m", "http.server", "8123", "--bind", "127.0.0.1", "--directory", str(FOLDER / "site")], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    documents = pathlib.Path.home() / "Documents"
    for name, text, *_ in FILES.values():
        (documents / name).write_text(text)
    os.environ["CHOICE_FILE"] = str(documents / FILES["old"][0])
    note(f"VERSION at the start {version()}")
    drive("way-ready", 420)
    show("old")
    kept = Chat("open")
    for _ in range(12):
        if FILES["old"][3] in kept.call("search", q=FILES["old"][2]) and "2.7.1" in kept.call("search", q="garden shop invoices"):
            break
        time.sleep(5)
    first = both("1 before", kept, ["old"])
    note(f"VERDICT 1 before the choice both chats see the file: {everything(first)}, already saved {saved()}")
    tell("NOTE", "step 1 done")
    part = drive("choose", 180)
    box, rule = "CHOICE BOX" in part, saved()
    note(f"VERDICT 2 message box {box}, saved in the settings {rule}, settings {CONFIG.read_text() if CONFIG.exists() else 'no file'}")
    (FOLDER / "settings-after-choice.json").write_text(CONFIG.read_text() if CONFIG.exists() else "")
    tell("NOTE", "step 2 done")
    show("new")
    own = drive("see-own", 120)
    note(f"VERDICT 3 Recall's own search has old {'OWN 5593 true' in own}, new {'OWN 8264 true' in own}")
    tell("NOTE", "step 3 done")
    second = both("4 after the choice", kept, ["old", "new"])
    if box and rule and saved():
        note(f"VERDICT 4 after the saved choice both chats return nothing of either file: {nothing(second)}")
    else:
        note(f"VERDICT 4 NOT PRESSED, says nothing about hiding: box {box}, saved {rule}")
    tell("NOTE", "step 4 done")
    write(False)
    third = both("5 rule taken out", kept, ["old", "new"])
    note(f"VERDICT 5 without the rule both chats see both files: {everything(third)}, saved {saved()}")
    tell("NOTE", "step 5 done")
    write(True)
    fourth = both("6 rule in the file", kept, ["old", "new"])
    note(f"VERDICT 6 with the rule written into the file both chats return nothing: {nothing(fourth)}, saved {saved()}")
    tell("NOTE", "step 6 done")
    note(f"VERSION at the end {version()}")
    kept.close()
    server.kill()
    tell("COMPLETE", "all steps ran")


try:
    main()
except BaseException as error:
    note(f"STOPPED {type(error).__name__} {error}")
    tell("NOTE", "stopped early")
    sys.exit(3)
