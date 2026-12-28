#!/usr/bin/python3
"""Plays the last hour in Replay and judges every picture it shows. Only for a test copy of Recall.
Usage: replay.py APP_NAME COMMAND [WORD ...]   COMMAND must know: apps, list, press, icon-menu.
The last line begins with GOOD, BAD or DOESN'T COUNT. Exit 0, 1 or 2."""
import re, subprocess, sys, time

APP, HAND = sys.argv[1], sys.argv[2:]
WANTED, LONGEST_LOOK, LONGEST_BLANK, FURTHEST, LIMIT = 20, 6, 12, 15 * 60, 17 * 60
PLAY = "recall.search.timeline.play"
CLOCK = r"(\d{1,2}[:.]\d{2}[:.]\d{2})"
FAILED = "load this screen"
BUSY = 11


def say(*words):
    print(*words, flush=True)


def end(code, words):
    say(words)
    sys.exit(code)


def no_count(why):
    end(2, f"DOESN'T COUNT: {why}")


def ask(*words):
    try:
        done = subprocess.run([*HAND, *words], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=90)
    except subprocess.TimeoutExpired:
        no_count(f"no answer to {words[0]} in 90 s")
    return done.returncode, done.stdout + done.stderr


def look():
    code, text = ask("list", APP)
    if code not in (0, 1):
        no_count(f"the window can't be read, exit {code}: {text.strip()[:200]}")
    return text if code == 0 else None


def line_of(text, name):
    return next((line for line in text.splitlines() if line.split(" = ")[0].rstrip().endswith("#" + name)), "")


def do(*words):
    for _ in range(5):
        code, text = ask(*words)
        if code in (0, BUSY):
            return
        if code != 1:
            break
        time.sleep(1)
    no_count(f"{words[0]} {words[-1]} didn't work, exit {code}: {text.strip()[:200]}")


def wait_for(what, found, limit=40):
    began = time.time()
    while time.time() - began < limit:
        text = look()
        if text and found(text):
            return text
        time.sleep(1)
    no_count(f"{what} didn't appear in {limit} s")


code, running = ask("apps")
names = [line.split("  (process")[0].strip() for line in running.splitlines()]
if code or names.count(APP) != 1:
    no_count(f"{APP} must run exactly once, exit {code}: {running.strip()[:200]}")
do("icon-menu", APP, "Replay Last 30 Seconds")
wait_for("Replay", lambda text: line_of(text, PLAY))
do("press", APP, "1h")
wait_for("the last hour", lambda text: " of 60:00" in text and "last hour" in line_of(text, PLAY))
do("press", APP, "#" + PLAY)
say("PLAYING")

began = time.time()
last_look = last_shown = None
only_here, ordinary, failures, stops, slow, blank, unread = [], set(), [], 0, 0.0, 0.0, 0
started = finished = failing = False
while time.time() - began < LIMIT:
    text, now = look(), time.time()
    if text is None:
        unread += 1
        continue
    button = line_of(text, PLAY)
    if not button:
        no_count("Replay closed")
    if '"Pause"' not in button:
        if started:
            finished = True
            break
        if now - began > 15:
            no_count("Replay didn't start")
        time.sleep(0.5)
        continue
    if not started:
        behind = re.search(r"(\d+):(\d\d) behind live", text)
        if behind and int(behind[1]) * 60 + int(behind[2]) > FURTHEST:
            no_count(f"Replay starts {behind[1]} minutes back, more than {FURTHEST // 60}")
        started, last_look, last_shown = True, now, now
    stops += 1
    slow, last_look = max(slow, now - last_look), now
    place = re.search(CLOCK, line_of(text, "recall.search.timeline.time"))
    place = place[1] if place else "?"
    picture = re.search(r"creen frame saved at [^\"]*?" + CLOCK, text)
    if FAILED in text.replace("\u2019", "'"):
        if not failing:
            failures.append(place)
            say("FAILED at", place)
        failing = True
    elif picture:
        failing, last_shown = False, now
        if "Local-only screen frame" not in text:
            ordinary.add(picture[1])
        elif picture[1] not in only_here:
            only_here.append(picture[1])
            say("SHOWN", picture[1], "at", place)
    else:
        blank = max(blank, now - last_shown)
    time.sleep(0.4)

say(f"LOOKS {stops}, unreadable {unread}, longest between two {slow:.1f} s, longest without a picture {blank:.1f} s")
say(f"SAVED TIMES {len(only_here)} only on this Mac, {len(ordinary)} ordinary, FAILED {len(failures)}")
if failures:
    end(1, f"BAD: Recall couldn't load the screen at {', '.join(failures)}")
if not finished:
    no_count(f"Replay didn't reach the end in {LIMIT // 60} minutes")
if slow > LONGEST_LOOK:
    no_count(f"{slow:.1f} s between two looks, more than {LONGEST_LOOK}")
if blank > LONGEST_BLANK:
    no_count(f"no picture for {blank:.1f} s, more than {LONGEST_BLANK}")
if len(only_here) < WANTED:
    no_count(f"only {len(only_here)} different saved times, {WANTED} are needed")
end(0, f"GOOD: {len(only_here)} different saved times, every one showed its picture")
