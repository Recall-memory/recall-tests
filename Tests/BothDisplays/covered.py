#!/usr/bin/python3
"""Covers a second display with a window of an app on the Never Recorded list and looks at every saved picture of both displays.
Only made-up pages on a throwaway cloud Mac. Usage: covered.py ZIP ordinary|every CASE ...
Nothing is printed before every picture has been looked at. STOPPED means the run can't be used, for whatever reason. The log never says which."""
import math, re, sys, time

import run as kit

MODE, NAMES = sys.argv[2], sys.argv[3:]
LEFT_OUT = "test.example.coverpage"
WORDS = ("Quillbramble", "Pattern")
BEFORE, COVERED, BACK = 30, 90, 30
CASES = {
    "full": ("full", False),
    "most": ("share:95", False),
    "part": ("share:80", False),
    "most-and-small": ("share:95", True),
    "dock": ("dock", False),
}


lines = []


class Stop(Exception):
    pass


def keep(*words):
    line = " ".join(str(word) for word in words)
    if "Visual record" in line:
        line = f"  recording: {'yes' if 'Visual record: recording' in line else 'no'}"
    lines.append(line)


kit.say = keep


def need(found):
    if not found:
        raise Stop()
    return found


def show(app, display, color, how):
    log = kit.WORK / f"{app}-{time.time():.2f}.log"
    child = kit.spawn(log, kit.WORK / f"{app}-page.app/Contents/MacOS/Page", "page", display, color, how)
    for _ in range(100):
        words = log.read_text().split()
        if "UP" in words and len(words) > words.index("UP") + 2:
            at = words.index("UP")
            return child, float(words[at + 1]), int(words[at + 2])
        need(child.poll() is None)
        time.sleep(0.2)
    raise Stop()


def is_covered():
    file = kit.WORK / "look.png"
    kit.run("/usr/sbin/screencapture", "-x", "-D", 2, file)
    code, answer = kit.run(kit.READER, "debug", "picture-squares", file)
    file.unlink(missing_ok=True)
    squares = re.fullmatch(r"SQUARES (\d+)", answer)
    return code == 0 and squares is not None and int(squares[1]) >= 100


def one_turn(recall, case, turn, display, dock, page):
    how, with_small = CASES[case]
    how = f"dock:{dock}" if how == "dock" else how
    kit.end(page)
    left = time.time()
    cover, covered, share = show("cover", display, "green", how)
    small = show("small", display, "blue", "small")[0] if with_small else None
    time.sleep(COVERED / 2)
    seen = is_covered()
    filming = "Visual record: recording" in recall.video()
    time.sleep(COVERED / 2)
    need(cover.poll() is None and (small is None or small.poll() is None))
    gone = time.time()
    kit.end(cover)
    kit.end(small)
    page, back, _ = show("second", display, "magenta", "window")
    time.sleep(BACK)
    until = time.time()
    size = "full screen" if how == "full" else f"{share}% of the display"
    kit.say(f"  {case}, turn {turn}: {size}, recording while covered: {'yes' if filming else 'no'}")
    return page, dict(case=case, turn=turn, left=left, covered=covered, gone=gone, back=back, until=until, seen=seen)


def read(recall, since, until):
    env = recall.env
    code, text = kit.run(kit.READER, "debug", "picture-colors", since - 5, until + 5, *WORDS, env=env, limit=1500)
    need(code == 0 and "ALL READ" in text)
    pictures, words, movies = [], {}, []
    for line in text.splitlines():
        part = line.split()
        if part[0] == "SEEN":
            pictures.append(dict(display=int(part[1]), local=part[2] == "local", at=float(part[3]), red=float(part[4]), magenta=float(part[5]), blue=float(part[6]), tiles=int(part[7])))
        elif part[0] == "WORD":
            words[part[1]] = int(part[2])
        elif part[0] == "MOVIE":
            movies.append((int(part[3]), int(part[4])))
    need(pictures and movies and all(shown >= rows for rows, shown in movies))
    need(not any(one["tiles"] for one in pictures))
    need(words.get(WORDS[0]) == 0)
    need(MODE == "ordinary" or all(one["local"] for one in pictures))
    return sorted(pictures, key=lambda one: one["at"]), words


def nothing_to_see(since, until):
    begin = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since))
    end = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(until + 1))
    predicate = 'subsystem == "io.github.harsha0912.recall" AND category == "visual"'
    text = kit.run("/usr/bin/log", "show", "--style", "compact", "--start", begin, "--end", end, "--predicate", predicate, limit=120)[1]
    return sum(int(count) for count in re.findall(r"(\d+) nothing to see", text))


def holes(times, since, until):
    edges = [since, *[at for at in times if since < at < until], until]
    return [(before, after - before) for before, after in zip(edges, edges[1:])]


def longest(times, since, until):
    return max(hole for _, hole in holes(times, since, until))


def moment_of(at, turns, since):
    events = [(since, "the start")]
    for turn in turns:
        title = f"{turn['case']}, turn {turn['turn']}"
        events += [(turn["left"], f"{title}: the allowed page was closed"), (turn["covered"], f"{title}: the window opened"), (turn["gone"], f"{title}: the window was closed"), (turn["back"], f"{title}: the allowed page opened")]
    earlier = [event for event in events if event[0] <= at] or events[:1]
    began, words = max(earlier)
    return f"{at - began:.1f} s after {words}"


def judge(pictures, words, turns, main, second, since, until):
    changes = [moment for turn in turns for moment in (turn["left"], turn["covered"], turn["gone"], turn["back"])]
    outside = sum(not since <= one["at"] <= until for one in pictures)
    pictures = [one for one in pictures if since <= one["at"] <= until]
    kit.say(f"  {outside} pictures from before the first page was open or after the end: only their colors were checked")
    first = [one for one in pictures if one["display"] == main]
    other = [one for one in pictures if one["display"] == second]
    times = [one["at"] for one in first]
    quiet, near = [], []
    for start, hole in holes(times, since, until):
        is_near = any(start < moment + 10 and start + hole > moment for moment in changes)
        (near if is_near else quiet).append(hole)
    kit.check("main display: no gap over 3 s while nothing opens or closes", quiet and max(quiet) <= 3, f"longest {max(quiet or [math.inf]):.1f} s")
    kit.check("main display: no gap over 5 s around a window that opens or closes", not near or max(near) <= 5, f"longest {max(near or [0]):.1f} s")
    odd = [one for one in first if one["red"] < 15 or one["magenta"] > 1]
    kit.check("main display: every picture shows its own page", first and not odd, f"{len(first)} pictures, {len(odd)} not")
    for one in odd[:12]:
        shows = "the other display's page" if one["magenta"] > 1 else "neither page"
        own = "with" if one["red"] >= 15 else "without"
        kit.say(f"    {moment_of(one['at'], turns, since)}: {shows}, {own} its own")
    for start, hole in holes(times, since, until):
        if hole > 3:
            kit.say(f"    main display: gap of {hole:.2f} s, from {moment_of(start, turns, since)}")
    kit.check("the text check counts: an allowed page's words are saved", words.get(WORDS[1], 0) > 0)
    for turn in turns:
        title = f"{turn['case']}, turn {turn['turn']}"
        kit.check(f"{title}: the same count finds the window on a plain screen picture", turn["seen"])
        shown = [one for one in other if turn["covered"] + 10 <= one["at"] <= turn["gone"]]
        at = [one["at"] for one in shown]
        gap = longest(at, turn["covered"] + 10, turn["gone"])
        kit.say(f"  {title}, covered: {len(shown)} pictures of the second display in {turn['gone'] - turn['covered'] - 10:.0f} s, longest gap {gap:.1f} s, counted as nothing to see: {nothing_to_see(turn['covered'], turn['gone'])}")
        if turn["case"] == "most-and-small":
            kit.check(f"{title}: no gap over 3 s", gap <= 3, f"longest {gap:.1f} s")
            kit.check(f"{title}: every picture shows the small window", shown and all(one["blue"] > 0.5 for one in shown))
        if turn["case"] == "part":
            early = [one["at"] - turn["covered"] for one in other if turn["covered"] <= one["at"] < turn["covered"] + 10]
            kit.say(f"    in the first 10 s: {len(early)} pictures of the second display, the last one after {max(early or [0]):.1f} s")
            kit.check(f"{title}: there are pictures of the desktop beside the window", shown)
        again = [one for one in other if turn["back"] <= one["at"] <= turn["until"] and one["magenta"] >= 15]
        wait = again[0]["at"] - turn["back"] if again else math.inf
        kit.check(f"{title}: the second display is back within 5 s", wait <= 5, f"{wait:.1f} s")
        settled = [one for one in other if turn["back"] + 5 <= one["at"] <= turn["until"] - 1]
        kit.check(f"{title}: its pictures show its own page again", settled and all(one["magenta"] >= 15 and one["red"] <= 1 for one in settled), f"{len(settled)} pictures")


def cover():
    kit.prepare()
    page = kit.WORK / "page"
    height = re.fullmatch(r"DOCK (\d+)", kit.run(page, "dock")[1])
    dock = int(height[1]) if height and int(height[1]) >= 20 else 78
    kit.say("  Dock height", dock)
    kit.run("/usr/bin/defaults", "write", "com.apple.dock", "autohide", "-bool", "true")
    kit.run("/usr/bin/killall", "Dock")
    time.sleep(5)
    main = kit.main_display()
    second = need(kit.add_display(1600, 1000, 5000, 0)[1])
    need(kit.run(page, "desktop", kit.WORK / "gray.png")[1] == "DESKTOP 2")
    recall = kit.Recall(f"covered-{MODE}", left_out=(LEFT_OUT,))
    if MODE == "every":
        recall.save_every_window()
    kit.spawn(kit.WORK / "mouse.log", page, "mouse")
    allowed = show("second", second, "magenta", "window")[0]
    red = show("first", main, "red", "window")[0]
    need(recall.wait_until_filming())
    time.sleep(10)
    since, turns = time.time(), []
    time.sleep(BEFORE)
    for case in NAMES:
        for number in (1, 2):
            allowed, turn = one_turn(recall, case, number, second, dock, allowed)
            turns.append(turn)
    until = time.time()
    need(set(kit.displays()) == {main, second} and red.poll() is None and recall.process.poll() is None)
    need(MODE == "ordinary" or recall.saves_every_window())
    recall.quit()
    pictures, words = read(recall, since, until)
    judge(pictures, words, turns, main, second, since, until)


try:
    need(MODE in ("ordinary", "every") and NAMES and all(name in CASES for name in NAMES))
    kit.say("MODE", MODE)
    cover()
except (Exception, SystemExit):
    print("STOPPED", flush=True)
    code = 3
else:
    kit.say(f"CHECKS: {len(kit.checks)} ran, {kit.checks.count(False)} failed")
    print("\n".join(lines), flush=True)
    code = 0 if kit.checks and all(kit.checks) else 1
finally:
    for child in kit.children:
        kit.end(child)
sys.exit(code)
