import collections
import math
import pathlib
import re
import sys

NAMES = {"old": "1.0.10", "new": "1.0.11"}
ENOUGH = 8


def places(lines):
    rows = []
    for line in lines:
        found = re.match(r"\s*(\d+) (.+?)\s+\(in RecallApp\)", line)
        if found:
            rows.append((int(found[1]), re.sub(r"^(@objc |specialized |partial apply for |closure #\d+ in )+", "", found[2])))
    half = [name for count, name in rows if count * 2 >= rows[0][0]] if rows else []
    return [name for name in half if not re.search(r"_main|thunk|assumeIsolated", name)]


def main(folder):
    total = {v: collections.Counter() for v in NAMES}
    seconds, where, starts = {v: [] for v in NAMES}, {v: collections.Counter() for v in NAMES}, {v: [] for v in NAMES}
    for path in sorted(pathlib.Path(folder).rglob("turn-*.log")):
        version = path.stem.split("-")[-1]
        lines = path.read_text(errors="replace").splitlines()
        text = "\n".join(lines)
        used, quits = re.search(r"^USE STEPS (\d+) of (\d+)", text, re.M), re.search(r"^QUITS (\d+) ", text, re.M)
        if not used or used[1] != used[2] or not quits:
            print(f"\n{path.parent.name} {path.stem} {NAMES[version]}: NOT COUNTED, it did not do all its steps")
            continue
        total[version].update(turns=1, steps=int(used[1]), quits=int(quits[1]))
        starts[version] += [float(v) for v in re.findall(r"^FIRST WINDOW \d recall .* window after ([\d.]+) s", text, re.M)]
        samples = {}
        for n, line in enumerate(lines):
            found = re.match(r"\s+SAMPLE hang-(\d+)-(\d+)\.txt", line)
            if found:
                end = next((k for k in range(n + 1, min(n + 40, len(lines))) if re.match(r"(PROBLEM|\s+SAMPLE|\s+SLOW QUIT|DID|QUIT)", lines[k])), n + 40)
                samples.setdefault(found[1], []).append(lines[n + 1:end])
        print(f"\n{path.parent.name} {path.stem} {NAMES[version]}: {used[1]} steps, {quits[1]} quits")
        for n, line in enumerate(lines):
            found = re.match(r"PROBLEM HANG at (\d+) s HANG (\d+) ([\d.]+) s", line)
            if not found:
                if line.startswith("PROBLEM "):
                    total[version]["other problems"] += 1
                    print("  OTHER", line[:200])
                continue
            total[version]["hangs"] += 1
            seconds[version].append(float(found[3]))
            step = lines[n + 1].split(" > ")[-1].split("@")[0].replace("  LAST ", "") if n + 1 < len(lines) else "?"
            stack = samples.get(found[2], [])
            own = places(stack.pop(0)) if stack else ["no stack saved"]
            where[version].update(set(own) or {"only macOS code"})
            print(f"  HANG {found[3]} s after {step}: {' > '.join(own[-3:]) or 'only macOS code'}")
    print("\nTHE RULES WERE SET BEFORE THE RUN")
    print(f"  equal steps for both, at least {ENOUGH} hangs in 1.0.10, clearly more: above expected + 3 x its square root + 1")
    for version, name in NAMES.items():
        t, s = total[version], seconds[version]
        print(f"VERSION {name}: {t['turns']} turns, {t['steps']} steps, {t['quits']} quits, {t['hangs']} hangs, longest {max(s, default=0):.1f} s, together {sum(s):.0f} s, other problems {t['other problems']}")
        print(f"  setup window after {' '.join(f'{v:.1f}' for v in starts[version])} s")
    print("PLACES carrying half of a hang, 1.0.11 / 1.0.10:")
    for place, count in where["new"].most_common(20):
        print(f"  {count} / {where['old'][place]}  {place[:120]}")
    old, new = total["old"], total["new"]
    if not old["steps"] or not new["steps"] or old["hangs"] < ENOUGH:
        print("ANSWER: PROVES NOTHING, too few hangs in 1.0.10 or a version without a full turn")
        return
    for what in ("steps", "quits"):
        expected = old["hangs"] * new[what] / old[what]
        limit = expected + 3 * math.sqrt(expected) + 1
        print(f"ANSWER by {what}: {new['hangs']} hangs, {expected:.1f} expected, limit {limit:.1f}: {'CLEARLY MORE' if new['hangs'] > limit else 'NOT CLEARLY MORE'}")
    fresh = [p for p, c in where["new"].items() if c >= 3 and not where["old"][p]]
    print("PLACES with 3 hangs or more only in 1.0.11:", fresh or "none")


main(sys.argv[1])
