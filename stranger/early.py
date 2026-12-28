import os, pathlib, subprocess, sys, time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import aiapp
from aiapp import FOLDER, Chat, fresh, keep, tell, until
from ticket import SHOP, drive, when

HISTORY = pathlib.Path.home() / "Library/Application Support/Recall"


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
    judge(1, "ot recorded" in text or "No recordings" in text or "othing" in text and "record" in text, f"before Recall's first start the chat says: {text[:120]!r}")
    drive("way-ready", 420)
    hidden = "HIDDEN TextEdit" in drive("hide-app", 120)
    secret = pathlib.Path.home() / "Documents/Walrus.txt"
    secret.write_text("The blue walrus ticket is number 5593.\n")
    subprocess.run(["/usr/bin/open", "-a", "TextEdit", str(secret)], stdin=subprocess.DEVNULL)
    time.sleep(14)
    drive("shop", 90)
    time.sleep(8)
    took, text = until("a new chat", 90, 5, lambda: fresh("search", q="garden shop invoices"), lambda text: "2.7.1" in text)
    tell("NOTE", f"a new chat finds the page: {took is not None}, so there is a history")
    took, text = until("2 the same chat", 60, 5, lambda: chat.call("search", q="garden shop invoices"), lambda text: "2.7.1" in text)
    judge(2, took is not None and chat.child.poll() is None, f"the same open chat finds the page: {took is not None}, still the same process: {chat.child.poll() is None}")
    answers = [chat.call("search", q="blue walrus"), chat.call("search", q="5593"), chat.call("get_timeline", since="30m", limit=200), chat.call("get_current_context")]
    for index, answer in enumerate(answers):
        keep(f"3 hidden app, answer {index + 1}", answer[:3000])
    signs = [("ticket is number",), ("ticket is number", "walrus"), ("walrus", "5593"), ("walrus", "5593")]
    shown = [index + 1 for index, answer in enumerate(answers) if any(sign in answer.lower() for sign in signs[index])]
    silent = [index + 1 for index, answer in enumerate(answers) if answer.startswith(("NO ANSWER", "ERROR"))]
    keep("3 RESULT", f"hidden TextEdit through the menu: {hidden}, answers with something from it: {shown}, answers that failed: {silent}")
    tell("NOTE", "3. hidden app: checked, the result is in the sealed file")
    local = drive("find-local", 90)
    judge("3b", "\tgood\tRecall's own search finds" in local, f"Recall itself has the hidden app's page: {'finds' in local and chr(9) + 'good' + chr(9) in local}")
    part = drive("quit-all", 90)
    asked = when(part, "QUIT AT") or time.time()
    while chat.child.poll() is None and time.time() < asked + 40:
        time.sleep(0.2)
    ended = time.time() - asked
    judge(4, chat.child.poll() is not None and ended <= 13, f"after Quit & Close AI Connections from the menu the chat's process ended: {chat.child.poll() is not None}, at most {ended:.0f} s later")
    server.kill()
    tell("COMPLETE", "the early chat part")


main()
