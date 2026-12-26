#!/usr/bin/python3
"""Runs `recall capture --interval` and `recall audio record` while the Mac is paused, resumed, set to leave an app out and locked.

Only a made-up page, a throwaway folder and a throwaway cloud Mac. The screen is locked last and stays locked.
With the argument `without` it expects a version in which the commands don't stop yet.
"""
import calendar, json, os, pathlib, plistlib, re, signal, subprocess, sys, time

if os.environ.get("GITHUB_ACTIONS") != "true" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for a throwaway cloud Mac.")

ROOT = pathlib.Path.cwd()
WORK = pathlib.Path(os.environ["RUNNER_TEMP"]) / "recording-commands"
RECALL, HELPER = ROOT / ".build/debug/recall", WORK / "helper"
WITHOUT = sys.argv[1:] == ["without"]
PHASE = 10
PAGE = "test.example.harbor"
SWIFT = r'''
import AVFoundation
import AppKit
import ApplicationServices

setbuf(stdout, nil)
var size = MemoryLayout<Int32>.size, isVirtual: Int32 = 0
sysctlbyname("kern.hv_vmm_present", &isVirtual, &size, nil, 0)

func isLocked() -> Bool {
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
}

final class Page: NSObject, NSApplicationDelegate {
    var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: 24)
        field.frame = NSRect(x: 20, y: 20, width: 560, height: 260)
        let window = NSWindow(contentRect: NSRect(x: 80, y: 200, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Harbor page"
        window.contentView?.addSubview(field)
        window.makeKeyAndOrderFront(nil)
        self.window = window
        var count = 0
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            count += 1
            field.stringValue = "The copper lantern stands on the harbor. Somebody painted wagon number \(count) green. This page is made up."
            NSApp.activate(ignoringOtherApps: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1500) { exit(0) }
    }
}

switch CommandLine.arguments.dropFirst().first ?? "page" {
case "access":
    print("ACCESS accessibility \(AXIsProcessTrusted()) microphone \(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized) locked \(isLocked())")
case "locked":
    print(isLocked() ? "LOCKED" : "OPEN")
case "lock":
    guard isVirtual == 1, ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { exit(3) }
    typealias Lock = @convention(c) () -> Int32
    if let library = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW), let found = dlsym(library, "SACLockScreenImmediate") {
        print("LOCK answered \(unsafeBitCast(found, to: Lock.self)())")
    } else { print("LOCK not found") }
    sleep(3)
    if !isLocked() {
        for down in [true, false] {
            let key = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: down)
            key?.flags = [.maskCommand, .maskControl]
            key?.post(tap: .cghidEventTap)
        }
        print("LOCK sent by keys")
    }
default:
    let app = NSApplication.shared, page = Page()
    app.setActivationPolicy(.regular)
    app.delegate = page
    withExtendedLifetime(page) { app.run() }
}
'''
checks, children, started = [], [], time.time()


def say(*parts):
    print(*parts, flush=True)


def out(*args, limit=60, **more):
    try:
        done = subprocess.run(list(map(str, args)), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit, **more)
        return done.returncode, (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return -1, "TIMED OUT"


def tidy():
    for child in children:
        if child.poll() is None:
            child.kill()
            child.wait()
    children.clear()


def finish():
    tidy()
    say("TOOK", round(time.time() - started), "s")
    say(f"CHECKS: {len(checks)} ran, {sum(not each for each in checks)} failed")
    sys.exit(0 if all(checks) else 1)


def must(good, text):
    if not good:
        say("STOPPED:", text)
        checks.append(False)
        finish()


def check(good, name, *detail, new=False):
    """`new`: only a version whose commands stop does this."""
    right = bool(good) != (new and WITHOUT)
    checks.append(right)
    say("ok    " if right else "FAILED", name, "| as expected without the change:" if new and WITHOUT else "|", "yes" if good else "no", *detail)


def note(good, name, *detail):
    say("noted ", name, "|", "yes" if good else "no", *detail)


def until(limit, test, wait=0.5):
    end = time.time() + limit
    while time.time() < end:
        if test():
            return True
        time.sleep(wait)
    return bool(test())


def is_locked():
    return out(HELPER, "locked")[1] == "LOCKED"


def utc(at):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(at))


class Folder:
    """A throwaway folder with its own key name, used by the built command."""

    def __init__(self, name):
        self.path, self.log = WORK / name, WORK / f"{name}-capture.log"
        self.path.mkdir(mode=0o700)
        self.env = dict(os.environ, RECALL_TEST_HOOKS="1", RECALL_DATA_DIR=str(self.path), RECALL_KEYCHAIN_SERVICE=f"stoptest.{name}")
        self.settings(json.dumps({"excludedBundleIDs": [], "visualRecord": {"enabled": False}}))

    def settings(self, text):
        new = self.path / "config.new"
        new.write_text(text)
        new.chmod(0o600)
        os.replace(new, self.path / "config.json")

    def leave_out(self, apps):
        self.settings(json.dumps({"excludedBundleIDs": apps, "visualRecord": {"enabled": False}}))

    def run(self, *words, limit=60):
        return out(RECALL, *words, limit=limit, env=self.env)

    def switch(self, word):
        code, said = self.run(word)
        check(code == 0, f"recall {word} works", said[-120:].replace("\n", " "))

    def start(self, log, *words):
        with open(log, "w") as file:
            child = subprocess.Popen([str(RECALL), *words], env=self.env, stdin=subprocess.DEVNULL, stdout=file, stderr=file)
        children.append(child)
        return child

    def lines(self):
        return self.log.read_text(errors="replace").splitlines()

    def capture(self):
        child = self.start(self.log, "capture", "--interval", "2")
        time.sleep(5)
        must(child.poll() is None, "the capture command ended: " + self.log.read_text(errors="replace")[-400:])
        return child

    def phase(self):
        """Saved lines and saved pages within a few seconds that begin after the change has settled."""
        time.sleep(3)
        begin, before = time.time(), len(self.lines())
        time.sleep(PHASE)
        end = time.time()
        lines = sum(bool(re.match(r"(saved|updated): ", each)) for each in self.lines()[before:])
        time.sleep(1)
        said = self.run("debug", "rows", "--from", utc(begin), "--to", utc(end))[1]
        found = re.search(r"^moments (\d+),", said, re.M)
        must(found, "the saved pages can't be counted: " + said[-300:])
        return lines, int(found.group(1))

    def saves(self, name):
        lines, pages = self.phase()
        check(lines > 0 and pages > 0, f"{name}: it saves", f"{lines} lines, {pages} pages")

    def quiet(self, name, only_note=False):
        lines, pages = self.phase()
        if only_note:
            return note(lines == 0 and pages == 0, f"{name}: it saves nothing", f"{lines} lines, {pages} pages")
        check(lines == 0 and pages == 0, f"{name}: it saves nothing", f"{lines} lines, {pages} pages", new=True)

    def says(self, words, name):
        check(any(words in each for each in self.lines()), f"{name}: it says why", new=True)

    def listen(self, name, seconds):
        log = WORK / f"{self.path.name}-{name}.log"
        return self.start(log, "audio", "record", "--seconds", str(seconds), "--stream", "mic", "--keep-silence"), log

    def ends(self, name, words, step):
        """A recording of a minute that has to end by itself after the step."""
        child, log = self.listen(name, 60)
        time.sleep(8)
        must(child.poll() is None, f"{name}: the recording ended too soon: " + log.read_text(errors="replace")[-400:])
        step()
        self.ended(child, log, name, words)

    def ended(self, child, log, name, words, limit=15):
        began = time.time()
        good = until(limit, lambda: child.poll() is not None)
        check(good, f"{name}: the recording ends by itself", f"{time.time() - began:.0f} s", new=True)
        if not good:
            child.kill()
            child.wait()
        text = log.read_text(errors="replace")
        check(words in text, f"{name}: it says why", text.strip().splitlines()[-1][:160] if text.strip() else "nothing said", new=True)


LOCKED = "the screen is locked or another user is active"


def make_page():
    WORK.mkdir(parents=True, mode=0o700)
    (WORK / "helper.swift").write_text(SWIFT)
    code, said = out("/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "5", WORK / "helper.swift", "-o", HELPER, limit=300)
    must(code == 0, "the helper didn't build: " + said[-600:])
    contents = WORK / "Harbor.app/Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "MacOS/Harbor").write_bytes(HELPER.read_bytes())
    (contents / "MacOS/Harbor").chmod(0o755)
    (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": PAGE, "CFBundleName": "Harbor", "CFBundleExecutable": "Harbor", "CFBundlePackageType": "APPL"}))
    out("/usr/bin/codesign", "-f", "-s", "-", WORK / "Harbor.app")


def open_page():
    children.append(subprocess.Popen([str(WORK / "Harbor.app/Contents/MacOS/Harbor")], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    time.sleep(4)
    must(children[-1].poll() is None, "the made-up page didn't open")


def screen():
    say("== recall capture --interval")
    folder = Folder("screen")
    child = folder.capture()
    folder.saves("at first")
    folder.switch("pause")
    folder.quiet("while paused")
    folder.says("Saving nothing for now, because Recall is paused.", "while paused")
    folder.switch("resume")
    folder.saves("after resume")
    folder.leave_out([PAGE])
    folder.quiet("app left out meanwhile")
    folder.leave_out([])
    folder.saves("app allowed again")
    folder.settings('{"excludedBundleIDs":[')
    folder.quiet("broken settings")
    folder.leave_out([])
    folder.saves("settings repaired")
    check(child.poll() is None, "the capture command is still running")
    child.terminate()
    child.wait()
    folder.switch("pause")
    code, said = folder.run("capture", "--once")
    check(code != 0 and "Nothing was recorded, because Recall is paused" in said, "capture --once doesn't start while paused", said[-160:].replace("\n", " "), new=True)
    folder.switch("resume")


def sound():
    say("== recall audio record, microphone")
    folder = Folder("sound")
    child, log = folder.listen("new-folder", 8)
    until(60, lambda: child.poll() is not None)
    text = log.read_text(errors="replace")
    check(child.poll() == 0, "a new folder: it records to the end", text.strip().splitlines()[-1][:160] if text.strip() else "nothing said")
    folder.ends("pause", "Stopped early, because Recall is paused.", lambda: folder.switch("pause"))
    child, log = folder.listen("while-paused", 8)
    until(60, lambda: child.poll() is not None)
    check(child.poll() not in (0, None) and "Nothing was recorded, because Recall is paused" in log.read_text(errors="replace"), "while paused: a new recording doesn't start", new=True)
    folder.switch("resume")
    child, log = folder.listen("after-resume", 8)
    until(60, lambda: child.poll() is not None)
    check(child.poll() == 0, "after resume: it records to the end")

    def microphone_off():
        path = folder.path / "control.json"
        saved = json.loads(path.read_text())
        saved["microphone"] = False
        new = folder.path / "control.new"
        new.write_text(json.dumps(saved))
        new.chmod(0o600)
        os.replace(new, path)

    folder.ends("microphone off", "Stopped early, because the microphone is turned off in Recall.", microphone_off)


def lock():
    say("== both, at the lock. It stays locked afterwards")
    folder = Folder("lock")
    child = folder.capture()
    folder.saves("before the lock")
    recording, log = folder.listen("at-the-lock", 90)
    time.sleep(8)
    must(recording.poll() is None, "the recording ended before the lock: " + log.read_text(errors="replace")[-400:])
    must(not is_locked(), "it was locked already")
    say("   ", out(HELPER, "lock")[1].replace("\n", ", "))
    must(until(30, is_locked), "this Mac can't be locked, so nothing is shown about the lock")
    folder.ended(recording, log, "at the lock", f"Stopped early, because {LOCKED}.")
    folder.quiet("while locked", only_note=WITHOUT)
    folder.says(f"Saving nothing for now, because {LOCKED}.", "while locked")
    check(child.poll() is None, "while locked: the capture command waits, it doesn't end")
    recording, log = folder.listen("start-while-locked", 8)
    until(60, lambda: recording.poll() is not None)
    check(recording.poll() not in (0, None) and f"Nothing was recorded, because {LOCKED}" in log.read_text(errors="replace"), "while locked: a new recording doesn't start", new=True)
    code, said = folder.run("capture", "--once")
    check(code != 0 and f"Nothing was recorded, because {LOCKED}" in said, "while locked: capture --once doesn't start", said[-160:].replace("\n", " "), new=True)
    must(is_locked(), "it wasn't locked the whole time")


def main():
    must(RECALL.is_file(), "the command isn't built")
    say("Commit", out("git", "rev-parse", "HEAD")[1], "| macOS", out("/usr/bin/sw_vers", "-productVersion")[1], "| expects a version without the change" if WITHOUT else "")
    make_page()
    access = out(HELPER, "access")[1]
    say(access)
    must("accessibility true" in access and "microphone true" in access and "locked false" in access, "this Mac doesn't give what the test needs")
    open_page()
    try:
        screen()
        sound()
        lock()
    finally:
        tidy()
    finish()


main()
