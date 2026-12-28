import json, os, pathlib, queue, subprocess, sys, threading, time

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import speech

FOLDER, DRIVE = pathlib.Path(sys.argv[1]), sys.argv[2]
RECALL = "/Applications/Recall.app/Contents/MacOS/recall"
TICKET = "Please write a ticket. The export button on the invoice page does nothing when I click it."
SECOND = "One more thing. The blue banner covers the search field on a small window."
PAGE = "The purple harbor lantern is number 4417. It hangs beside the boats and shines at night."
MEANING = "light next to the ships"
began = time.time()


def tell(kind, text):
    print(f"AI {kind} {time.time() - began:.0f} s: {text}", flush=True)


def keep(name, text):
    print(f"FULL {name} {time.time() - began:.0f} s: {text}", flush=True)


class Chat:
    def __init__(self, name):
        self.name, self.number, self.lines = name, 0, queue.Queue()
        self.errors = open(FOLDER / f"chat-{name}.txt", "w")
        self.child = subprocess.Popen([RECALL, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.errors, text=True)
        threading.Thread(target=self.read, daemon=True).start()
        self.send("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "stand-in", "version": "1"}})
        self.child.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
        self.child.stdin.flush()

    def read(self):
        for line in self.child.stdout:
            self.lines.put(line)
        self.lines.put(None)

    def send(self, method, params):
        self.number += 1
        self.child.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.number, "method": method, "params": params}) + "\n")
        self.child.stdin.flush()
        until = time.time() + 60
        while True:
            line = self.lines.get(timeout=max(0.1, until - time.time()))
            if line is None:
                raise EOFError("the connection ended")
            reply = json.loads(line)
            if reply.get("id") == self.number:
                return reply

    def call(self, tool, **words):
        try:
            reply = self.send("tools/call", {"name": tool, "arguments": words})
        except (queue.Empty, EOFError, OSError) as error:
            return f"NO ANSWER {type(error).__name__} {error}"
        if "error" in reply:
            return "ERROR " + json.dumps(reply["error"])
        return "".join(part.get("text", "") for part in reply["result"].get("content", []))

    def close(self):
        try:
            self.child.stdin.close()
            self.child.wait(10)
        except (OSError, subprocess.TimeoutExpired):
            self.child.kill()


def fresh(tool, **words):
    try:
        chat = Chat(f"{tool}-{time.time():.0f}")
    except (queue.Empty, EOFError, OSError) as error:
        return f"NO CONNECTION {type(error).__name__}"
    text = chat.call(tool, **words)
    chat.close()
    return text


def until(name, limit, every, look, good):
    start, last = time.time(), None
    while time.time() - start < limit:
        text = look()
        if text != last:
            keep(name, text[:1500])
            last = text
        if good(text):
            return time.time() - start, text
        time.sleep(every)
    return None, last or ""


def picture(name):
    subprocess.run(["/usr/sbin/screencapture", "-x", str(FOLDER / "pics" / f"{name}.png")], stdin=subprocess.DEVNULL)


def password_question():
    text = subprocess.run(["/usr/bin/pgrep", "-lx", "SecurityAgent"], stdin=subprocess.DEVNULL, capture_output=True, text=True).stdout
    return bool(text.strip())


def heard(name, sentence, words, limit):
    start, end = speech.play({"id": name})
    whole = speech.was_whole({"id": name})
    tell("NOTE", f"said sentence {name}, reached the microphone whole: {whole}")
    took, text = until(f"transcript {name}", limit, 8, lambda: fresh("get_transcript", since="30m"), lambda text: sum(word in text.lower() for word in words) >= len(words) - 1)
    first = "heard" if took is not None else "MISSING"
    keep(f"sentence {name}", text[:3000])
    if took is None:
        tell("MISS" if whole else "NOTE", f"sentence {name} isn't in the AI app's transcript {limit} s after it was said")
    else:
        tell("GOOD", f"sentence {name} is in the AI app's transcript {time.time() - end:.0f} s after its end")
    return took


def main():
    (FOLDER / "pics").mkdir(exist_ok=True)
    speech.prepare(FOLDER, dict(os.environ))
    speech.make({"id": "ticket", "text": TICKET})
    speech.make({"id": "second", "text": SECOND})
    tell("NOTE", "the microphone gets the made-up voice")
    early = Chat("before-recall")
    text = early.call("search", q="purple harbor")
    keep("a chat before Recall's first start", text)
    tell("NOTE", f"a chat before Recall's first start says: {text[:120]!r}")
    with open(FOLDER / "driver.txt", "a") as file:
        code = subprocess.run([DRIVE, "way-ready"], stdin=subprocess.DEVNULL, stdout=file, stderr=file, timeout=420, env={**os.environ, "WALK_DIR": str(FOLDER), "WALK_VOLUME": "Recall"}).returncode
    ready = time.time()
    said = (FOLDER / "driver.txt").read_text(errors="replace")
    tell("NOTE", f"setup is done, code {code}, misses {said.count(chr(9) + 'miss' + chr(9))}")
    note = pathlib.Path.home() / "Documents" / "Harbor.txt"
    note.write_text(PAGE + "\n")
    subprocess.run(["/usr/bin/open", "-a", "TextEdit", str(note)], stdin=subprocess.DEVNULL)
    shown = time.time()
    voice = threading.Thread(target=lambda: results.update(ticket=heard("ticket", TICKET, ["export", "button", "invoice"], 480)), daemon=True)
    results = {}
    voice.start()
    took, text = until("screen text", 120, 4, lambda: fresh("search", q="purple harbor"), lambda text: "4417" in text)
    keep("screen text", text[:3000])
    if password_question():
        tell("NOTE", "macOS asks for a password for the key, so this part isn't tested")
        picture("key-question")
    if took is None:
        tell("MISS", "a new chat doesn't find the page within 120 s")
    else:
        tell("GOOD", f"a new chat finds the page {time.time() - shown:.0f} s after it was shown, {time.time() - ready:.0f} s after setup")
    text = early.call("search", q="purple harbor")
    keep("the old chat after setup", text)
    tell("GOOD" if "4417" in text else "MISS", f"the chat from before Recall's first start {'finds it' if '4417' in text else 'says'}: {text[:110]!r}")
    middle = Chat("before-the-models")
    text = middle.call("search", q=MEANING)
    keep("other words, at once", text[:2000])
    tell("NOTE", f"other words for the page, {time.time() - shown:.0f} s after it: {'found' if '4417' in text else 'not found'}")
    voice.join(500)
    if results.get("ticket") is not None:
        heard("second", SECOND, ["blue", "banner", "search", "window"], 180)
    rest = 200 - (time.time() - shown)
    if rest > 0:
        time.sleep(rest)
    took, text = until("other words, a new chat", 150, 10, lambda: fresh("search", q=MEANING), lambda text: "4417" in text)
    tell("GOOD" if took is not None else "NOTE", f"other words in a new chat: {'found' if took is not None else 'not found'} {time.time() - shown:.0f} s after the page")
    text = middle.call("search", q=MEANING)
    keep("other words, the chat from before", text[:2000])
    tell("NOTE", f"the same in the chat from before: {'found' if '4417' in text else 'not found'}, keyword search only: {'eyword search only' in text}")
    text = early.call("get_transcript", since="30m")
    keep("the oldest chat, transcript", text[:2000])
    text = fresh("get_current_context")
    keep("current context", text[:4000])
    subprocess.run(["/bin/bash", "-c", f"'{RECALL}' status > '{FOLDER}/status-ai.txt' 2>&1"], stdin=subprocess.DEVNULL, timeout=60)
    picture("ai-end")
    early.close()
    middle.close()
    speech.close()
    tell("COMPLETE", "the AI part")


if __name__ == "__main__":
    main()
