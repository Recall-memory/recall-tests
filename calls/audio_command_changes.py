#!/usr/bin/python3
"""Changes Recall's switches while `recall audio record` runs and measures what it still saves.

Every made-up app speaks and adds one quiet, steady tone of its own, so a clip shows who is in it.
Only made-up sound, a throwaway folder and a throwaway cloud Mac.
"""
import array, calendar, hashlib, json, math, os, pathlib, plistlib, re, signal, subprocess, sys, time, wave

if os.environ.get("GITHUB_ACTIONS") != "true" or subprocess.run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True).stdout.strip() != "1":
    sys.exit("Only for a throwaway cloud Mac.")

ROOT = pathlib.Path.cwd()
WORK = pathlib.Path(os.environ["RUNNER_TEMP"]) / "audio-command"
RECALL, HELPER = ROOT / ".build/debug/recall", WORK / "helper"
TONES = {"talk": 5000, "tray": 5700}
TEXTS = {
    "talk": ("Samantha", "We put the lantern next to the harbor map before lunch. Somebody left a copper bicycle in the office. The blanket arrived today, but the window is still missing. Please draw a mountain beside the pencil on the second page."),
    "tray": ("Daniel", "The invoice says one violin and one hammer. The curtain hangs beside the mirror near the island. Somebody painted the wagon green, and the ladder leans on the engine. The pillow floats down the river."),
}
SWIFT = r'''
import AVFoundation
import AppKit
import ApplicationServices

setbuf(stdout, nil)
let args = CommandLine.arguments

func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var found: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &found) == .success ? found : nil
}

final class Speaker: NSObject, NSApplicationDelegate {
    let file: URL
    var window: NSWindow?, player: AVAudioPlayer?

    init(_ file: String) { self.file = URL(fileURLWithPath: file) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 420, height: 240), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Made-up app"
        window.orderFront(nil)
        self.window = window
        player = try? AVAudioPlayer(contentsOf: file)
        player?.numberOfLoops = -1
        print("PLAYS \(player?.play() ?? false) \(Bundle.main.bundleIdentifier ?? "none")")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1500) { exit(0) }
    }
}

func power(_ samples: UnsafeBufferPointer<Float>, _ hertz: Double, _ rate: Double) -> Double {
    let turn = 2 * Double.pi * hertz / rate, count = Double(samples.count)
    var real = 0.0, imaginary = 0.0
    for (index, sample) in samples.enumerated() {
        let shape = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / count)
        real += Double(sample) * shape * cos(turn * Double(index))
        imaginary += Double(sample) * shape * sin(turn * Double(index))
    }
    return 20 * log10(max(4 * (real * real + imaginary * imaginary).squareRoot() / count, 1e-9))
}

switch args[1] {
case "speak":
    UserDefaults.standard.set("NO", forKey: "NSTreatUnknownArgumentsAsOpen")
    let app = NSApplication.shared
    let speaker = Speaker(args[2])
    app.setActivationPolicy(.regular)
    app.delegate = speaker
    withExtendedLifetime(speaker) { app.run() }
case "levels":
    let file = try! AVAudioFile(forReading: URL(fileURLWithPath: args[2]))
    let rate = file.processingFormat.sampleRate, piece = Int(rate / 4), step = Int(rate / 8)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try! file.read(into: buffer)
    var index = 0
    while index * step + piece <= Int(buffer.frameLength) {
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0] + index * step, count: piece)
        let loudest = samples.reduce(Float(0)) { max($0, abs($1)) }
        let shown = args.dropFirst(3).map { word -> String in
            let hertz = Double(word)!, level = power(samples, hertz, rate)
            let beside = [-72.0, -56, -40, -24, 24, 40, 56, 72].map { power(samples, hertz + $0, rate) }.sorted()
            return String(format: "%.1f/%.1f", level, level - (beside[3] + beside[4]) / 2)
        }
        print("\(String(format: "%.3f %.5f", Double(index) / 8, loudest)) \(shown.joined(separator: " "))")
        index += 1
    }
case "answer":
    for name in ["UserNotificationCenter", "universalAccessAuthWarn", "CoreServicesUIAgent"] {
        for asking in NSWorkspace.shared.runningApplications where asking.executableURL?.lastPathComponent == name {
            let app = AXUIElementCreateApplication(asking.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 5)
            var queue = value(app, "AXWindows") as? [AXUIElement] ?? [], index = 0
            while index < queue.count, index < 400 {
                let item = queue[index]
                if value(item, "AXRole") as? String == "AXButton", let title = value(item, "AXTitle") as? String, title.hasPrefix("Allow") || title == "OK" {
                    var point = CGPoint.zero, size = CGSize.zero
                    if let place = value(item, "AXPosition") { AXValueGetValue(place as! AXValue, .cgPoint, &point) }
                    if let extent = value(item, "AXSize") { AXValueGetValue(extent as! AXValue, .cgSize, &size) }
                    let middle = CGPoint(x: point.x + size.width / 2, y: point.y + size.height / 2)
                    for kind in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                        CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: middle, mouseButton: .left)?.post(tap: .cghidEventTap)
                        usleep(150_000)
                    }
                    sleep(2)
                    let stays = (value(app, "AXWindows") as? [AXUIElement] ?? []).isEmpty == false
                    if stays { AXUIElementPerformAction(item, "AXPress" as CFString) }
                    print("ANSWERED \(name) \(title)")
                    exit(0)
                }
                queue += value(item, "AXChildren") as? [AXUIElement] ?? []
                index += 1
            }
        }
    }
    print("NOTHING ASKED")
case "access":
    print("ACCESS accessibility \(AXIsProcessTrusted()) screen \(CGPreflightScreenCaptureAccess()) microphone \(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized) input \(AVCaptureDevice.default(for: .audio)?.localizedName ?? "none")")
default: exit(2)
}
'''
checks, started = [], time.time()


def say(*parts):
    print(*parts, flush=True)


def out(*args, limit=60, **more):
    try:
        done = subprocess.run(list(map(str, args)), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=limit, **more)
        return (done.stdout + done.stderr).strip()
    except subprocess.TimeoutExpired:
        return "TIMED OUT"


def must(good, text):
    if not good:
        say("STOPPED:", text)
        say(f"CHECKS: {len(checks) + 1} ran, {sum(not each for each in checks) + 1} failed")
        sys.exit(1)


def check(good, name, *detail):
    checks.append(bool(good))
    say("ok    " if good else "FAILED", name, "|", *detail)


def until(limit, test, wait=0.5):
    end = time.time() + limit
    while time.time() < end:
        found = test()
        if found:
            return found
        time.sleep(wait)
    return test()


def without_high_sound(samples, rate=24000, cutoff=3000):
    values = list(map(float, samples))
    for quality in (0.5098, 0.6013, 0.9000, 2.5629):
        turn = 2 * math.pi * cutoff / rate
        bend, middle = math.sin(turn) / (2 * quality), math.cos(turn)
        whole = 1 + bend
        first, second = (1 - middle) / 2 / whole, (1 - middle) / whole
        back, further = -2 * middle / whole, (1 - bend) / whole
        x1 = x2 = y1 = y2 = 0.0
        for index, value in enumerate(values):
            result = first * value + second * x1 + first * x2 - back * y1 - further * y2
            x2, x1, y2, y1 = x1, value, y1, result
            values[index] = result
    return values


def write(path, samples):
    with wave.open(str(path), "wb") as file:
        file.setparams((1, 2, 24000, 0, "NONE", ""))
        file.writeframes(samples.tobytes())


def make_apps():
    WORK.mkdir(parents=True, mode=0o700)
    (WORK / "helper.swift").write_text(SWIFT)
    must(subprocess.run(["xcrun", "swiftc", "-O", "-swift-version", "5", str(WORK / "helper.swift"), "-o", str(HELPER)]).returncode == 0, "the helper didn't build")
    for name, hertz in TONES.items():
        voice, text = TEXTS[name]
        spoken = WORK / f"{name}-voice.wav"
        for choice in (["-v", voice], []):
            out("/usr/bin/say", *choice, "-o", spoken, "--file-format=WAVE", "--data-format=LEI16@24000", text, limit=120)
            if spoken.exists() and spoken.stat().st_size > 100_000:
                break
        must(spoken.exists() and spoken.stat().st_size > 100_000, f"no voice for {name}")
        with wave.open(str(spoken)) as file:
            must(file.getnchannels() == 1 and file.getframerate() == 24000, f"the voice of {name}")
            samples = array.array("h", file.readframes(file.getnframes()))
        voice_only = without_high_sound(samples)
        loudest = max(1, max(abs(each) for each in voice_only))
        for index, each in enumerate(voice_only):
            samples[index] = int(each / loudest * 9500 + 420 * math.sin(2 * math.pi * hertz * index / 24000))
        write(WORK / f"{name}.wav", samples)
        contents = WORK / f"{name}.app/Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "MacOS/speaker").write_bytes(HELPER.read_bytes())
        (contents / "MacOS/speaker").chmod(0o755)
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": f"test.example.sound.{name}", "CFBundleName": f"Made-up {name}", "CFBundleExecutable": "speaker", "CFBundlePackageType": "APPL"}))
        out("/usr/bin/codesign", "-f", "-s", "-", contents.parent)


def levels(path):
    rows = []
    for line in out(HELPER, "levels", path, *TONES.values(), limit=300).splitlines():
        words = line.split()
        if len(words) == 2 + len(TONES):
            rows.append((float(words[0]), float(words[1]), dict(zip(TONES, (tuple(map(float, word.split("/"))) for word in words[2:])))))
    return rows


def is_there(level):
    return level[0] > -56 and level[1] > 12


def encoded(name, samples):
    path = WORK / f"{name}.wav"
    write(path, samples)
    out("/usr/bin/afconvert", "-f", "m4af", "-d", "aac@16000", "-b", "24000", path, path.with_suffix(".m4a"))
    return levels(path.with_suffix(".m4a"))


def try_the_measure():
    with wave.open(str(WORK / "talk.wav")) as file:
        talk = array.array("h", file.readframes(file.getnframes()))
    with wave.open(str(WORK / "tray.wav")) as file:
        tray = array.array("h", file.readframes(file.getnframes()))
    found, wrong, turns = 0, 0, 6
    for turn in range(turns):
        mixed = array.array("h", (talk[(index + turn * 17_000) % len(talk)] for index in range(24_000 * 20)))
        for index in range(240_000 + turn * 1_700, 240_000 + turn * 1_700 + 2_400):
            mixed[index] = max(-32768, min(32767, mixed[index] + tray[index % len(tray)]))
        rows = encoded(f"mixed-{turn}", mixed)
        found += any(9.6 <= at <= 10.9 and is_there(each["tray"]) for at, _, each in rows)
        wrong += sum(is_there(each["tray"]) for at, _, each in rows if not 9.6 <= at <= 10.9)
    check(found == turns and wrong == 0, "the measure finds 0.1 s of tray inside talk, and nothing else", found, "of", turns, "| false ones", wrong)
    for name, samples in (("talk", talk), ("tray", tray)):
        rows = encoded(f"only-{name}", samples)
        seen = {other: sum(is_there(each[other]) for _, _, each in rows) for other in TONES}
        good = len(rows) > 20 and seen[name] >= 0.9 * len(rows) and all(seen[other] == 0 for other in TONES if other != name)
        check(good, f"the measure finds only {name} in its own sound", len(rows), "pieces", seen)


class Opened:
    """A made-up app opened the way a person opens it."""

    def __init__(self, name):
        self.name, self.log, self.app = name, WORK / f"{name}.log", WORK / f"{name}.app"
        self.log.write_text("")
        said = out("/usr/bin/open", "-n", "-g", "--stdout", self.log, "--stderr", self.log, self.app, "--args", "speak", str(WORK / f"{name}.wav"))
        self.pid = until(30, self.number)
        must(self.pid, f"{name} didn't open: {said[-200:]}")
        must(until(15, lambda: "PLAYS true" in self.log.read_text()), f"{name} doesn't play")

    def number(self):
        inside = str(self.app / "Contents/MacOS") + "/"
        for row in out("/bin/ps", "-axo", "pid=,comm=").splitlines():
            words = row.split(None, 1)
            if len(words) == 2 and words[1].startswith(inside):
                return int(words[0])
        return None

    def end(self):
        if self.number() == self.pid:
            os.kill(self.pid, signal.SIGKILL)


class History:
    """A throwaway folder with its own key name, used by the built command."""

    def __init__(self, name):
        self.folder = WORK / name
        self.folder.mkdir(mode=0o700)
        self.env = dict(os.environ, RECALL_DATA_DIR=str(self.folder), RECALL_MODELS_DIR=str(WORK / "models"), RECALL_KEYCHAIN_SERVICE=f"soundtest.{name}")
        self.leave_out([])

    def leave_out(self, apps):
        path, new = self.folder / "config.json", self.folder / "config.new"
        new.write_text(json.dumps({"recordPrivateWindows": True, "visualRecord": {"enabled": False}, "excludedBundleIDs": apps, "excludedHosts": []}))
        new.chmod(0o600)
        os.replace(new, path)

    def switches(self):
        try:
            return json.loads((self.folder / "control.json").read_text())
        except (OSError, ValueError):
            return {}

    def run(self, *words, limit=60):
        return out(RECALL, *words, limit=limit, env=self.env)

    def record(self, name, seconds, steps=()):
        """Runs `recall audio record` and, meanwhile, each step at its second. Gives back what it printed, its exit code, its start and end."""
        log, left = WORK / f"record-{name.replace(' ', '-')}.log", list(steps)
        began = time.time()
        with open(log, "w") as file:
            process = subprocess.Popen([str(RECALL), "audio", "record", "--seconds", str(seconds), "--stream", "both", "--keep-silence"], env=self.env, stdin=subprocess.DEVNULL, stdout=file, stderr=file)
            while process.poll() is None:
                if left and time.time() - began >= left[0][0]:
                    left.pop(0)[1]()
                    continue
                said = out(HELPER, "answer", limit=20)
                if said.startswith("ANSWERED"):
                    say("    macOS asked:", said[:300])
                if time.time() - began > seconds + 180:
                    process.kill()
                    process.wait()
                    must(False, f"{name}: the command doesn't end: " + log.read_text()[-500:])
                time.sleep(0.5)
        ended, text = time.time(), log.read_text()
        say(f"  {name}: exit code {process.returncode}, {ended - began:.0f} s")
        for line in text.splitlines():
            say("    >", line[:300])
        must(not left, f"{name}: the command ended before every step was done")
        return text, process.returncode, began, ended

    def clips(self, text):
        """The clips a recording lists, each measured. The command names a clip's start in whole seconds."""
        rows = []
        for number, stream, length, at, file in re.findall(r"^id (\d+)  (\w+)  ([\d.]+) s  \d+ KB  (\S+Z)  (\S+)$", text, re.M):
            path = WORK / f"{self.folder.name}-{number}.m4a"
            said = self.run("audio", "export", number, "--out", path, limit=120)
            must(path.exists() and path.stat().st_size > 0, f"clip {number} can't be exported: {said[-300:]}")
            pieces = levels(path)
            must(len(pieces) >= 8 * float(length) - 6, f"clip {number} can't be measured: {len(pieces)} pieces of {length} s")
            must((self.folder / file).is_file(), f"clip {number} has no file")
            rows.append(dict(number=number, stream=stream, length=float(length), start=calendar.timegm(time.strptime(at, "%Y-%m-%dT%H:%M:%SZ")), file=file, pieces=pieces))
        say("    clips:", ", ".join(f"{row['stream']} {row['length']} s" for row in rows) or "none")
        return rows


def heard(clips, name):
    """When a made-up app is in the clips of the computer's sound."""
    return [clip["start"] + at for clip in clips if clip["stream"] == "system" for at, _, each in clip["pieces"] if is_there(each[name])]


def begin():
    must(RECALL.is_file(), "the command isn't built")
    say("Commit", out("git", "rev-parse", "HEAD"), "| macOS", out("/usr/bin/sw_vers", "-productVersion"))
    say("Program", out(RECALL, "version").splitlines()[0], "| SHA-256", hashlib.sha256(RECALL.read_bytes()).hexdigest())
    make_apps()
    access = out(HELPER, "access")
    say(access)
    must("screen true" in access and "microphone true" in access and "input none" not in access, "this Mac gives no access to sound")
    try_the_measure()


def finish(apps):
    for app in apps:
        app.end()
    say("TOOK", round(time.time() - started), "s")
    say(f"CHECKS: {len(checks)} ran, {sum(not each for each in checks)} failed")
    sys.exit(0 if all(checks) else 1)


WITHOUT = sys.argv[1:] == ["without"]


def new(good, old, name, *detail):
    """What only a version does whose command stops. With `without`, an older one has to show the opposite, `old`."""
    if WITHOUT:
        return check(old, "without the change, the fault shows: " + name, *detail)
    check(good, name, *detail)


def end_of(clips):
    return max((clip["start"] + clip["length"] for clip in clips), default=0)


def main():
    begin()
    apps = []
    try:
        apps += [Opened("talk"), Opened("tray")]
        marks = {}

        def at(name, work):
            def step():
                marks[name] = time.time()
                say(f"    step {name}:", str(work())[-200:].replace("\n", " "))
                marks[name + " done"] = time.time()
            return step

        history = History("pause")
        text, code, _, ended = history.record("pause after 35 s", 80, [(35, at("pause", lambda: history.run("pause")))])
        clips = history.clips(text)
        done = marks["pause done"]
        check(history.switches().get("paused") is True, "pause: it is saved")
        before = [each for each in heard(clips, "talk") if each < marks["pause"]]
        check(len(before) >= 80, "pause: talk from before it is in the clips, so the test can tell", len(before), "pieces")
        new("Stopped early, because Recall is paused." in text and ended - done < 20, ended - done > 35, "pause: the command ends early and says why", f"it ended {ended - done:.1f} s after the pause")
        new(bool(clips) and end_of(clips) <= done + 1, end_of(clips) > done + 20, "pause: nothing saved is from after it", f"the last clip ends {end_of(clips) - done:.1f} s after it. A start is printed in whole seconds, so up to 1 s more")
        text, code, _, _ = history.record("start while paused", 10)
        listed = bool(re.search(r"^id \d+", text, re.M))
        new(code != 0 and "Nothing was recorded, because Recall is paused" in text and not listed, code == 0 and listed, "pause: a new recording doesn't start", "exit code", code)
        history.run("resume")
        text, code, _, _ = history.record("after resume", 30)
        clips = history.clips(text)
        check(code == 0 and len(heard(clips, "talk")) >= 80, "after resume: talk is recorded again", len(heard(clips, "talk")), "pieces")

        history = History("leaving-out")
        text, code, _, _ = history.record("tray left out after 25 s", 75, [(25, at("left out", lambda: history.leave_out(["test.example.sound.tray"])))])
        clips = history.clips(text)
        before = [each for each in heard(clips, "tray") if each < marks["left out"]]
        after = [round(each - marks["left out"], 1) for each in heard(clips, "tray") if each > marks["left out"] + 4]
        latest = max((each - marks["left out"] for each in heard(clips, "tray")), default=0)
        check(len(before) >= 60, "left out meanwhile: tray was recorded before, so the test can tell", len(before), "pieces")
        new(not after, len(after) >= 150, "left out meanwhile: tray is in no clip from 4 s later on", len(after), f"pieces, the last tray {latest:.1f} s after it. A start is printed in whole seconds, so up to 1 s more")
        talk = [each for each in heard(clips, "talk") if each > marks["left out"] + 12]
        check(code == 0 and len(talk) >= 150, "left out meanwhile: talk goes on", len(talk), "pieces of about 300")
        history.leave_out([])
        text, code, _, _ = history.record("tray allowed again", 25)
        again = len(heard(history.clips(text), "tray"))
        check(apps[1].number() == apps[1].pid and again >= 60, "left out meanwhile: tray was playing the whole time, it is heard again once allowed", again, "pieces")

        history = History("broken-settings")

        def files():
            return len(list((history.folder / "media/audio").rglob("*.enc")))

        def break_the_file():
            marks["saved before"] = files()
            (history.folder / "config.json").write_text('{"excludedBundleIDs":[')

        text, code, _, ended = history.record("settings broken after 35 s", 80, [(35, at("broken", break_the_file))])
        saved, later = marks["saved before"], files() - marks["saved before"]
        check(saved >= 1, "broken settings: a clip was saved before it, so the test can tell", saved, "clips")
        new(code != 0 and "config.json" in text and ended - marks["broken done"] < 20, code == 0, "broken settings: the command ends and says why", "exit code", code, f"| it ended {ended - marks['broken done']:.1f} s after it")
        new(later == 0, later >= 1, "broken settings: no clip is saved after it", later, "clips")

        history = History("deleting")
        history.run("resume")
        check((history.folder / "control.json").is_file(), "delete meanwhile: the folder has the file that tells the command")
        text, code, _, _ = history.record("delete after 35 s", 90, [(35, at("delete", lambda: history.run("delete", "--last", "60m", "--yes", limit=120)))])
        clips = history.clips(text)
        early = [round(clip["start"] - marks["delete"], 1) for clip in clips if clip["start"] < marks["delete"] - 1]
        (say if WITHOUT else check)(bool(clips) and not early, "delete meanwhile: no saved clip began before it", len(clips), "clips | too early, seconds:", early)
        check(code == 0 and len(heard(clips, "talk")) >= 80, "delete meanwhile: recording goes on", len(heard(clips, "talk")), "pieces")
    finally:
        for app in apps:
            app.end()
    finish(apps)


main()
