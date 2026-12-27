import collections, random, re, statistics, sys

RULE = """THE RULE, written before the run:
  Counted: processor time of the main thread for the first opening in a fresh process, until 1.5 s after it.
  "Costs something" means all three:
    the median difference, round by round, is at least 10%,
    its 95% range lies above zero,
    and it is larger than the difference between A and the same A again.
  "The themes" = A against A without themes. "The sidebar's GeometryReader" = A against A without it.
  Everything else is shown, but doesn't decide."""
LABELS = ["old", "A", "A-again", "no-themes", "no-reader"]
LINE = re.compile(
    r"^(\d+) (\S+) (\S+)-first COST (\w+) (\d) shown ([\d.]+) wall ([\d.]+) rested ([\d.]+) "
    r"instructions (\d+) pageins (\d+) visible (\w+) size (\d+x\d+)$"
)
rounds = int(sys.argv[2])
data = collections.defaultdict(dict)
bad = 0
for line in open(sys.argv[1]):
    found = LINE.match(line.strip())
    if not found:
        continue
    turn, label, first, kind, count, shown, wall, rested, work, pages, up, size = found.groups()
    if up != "true":
        bad += 1
        continue
    if first != kind:
        continue
    data[kind, count, label][int(turn)] = dict(
        shown=float(shown), wall=float(wall), rested=float(rested), work=int(work) / 1e6, pages=int(pages)
    )
print(RULE)
random.seed(7)


def against(kind, count, one, other, what):
    a, b = data[kind, count, one], data[kind, count, other]
    both = sorted(set(a) & set(b))
    if len(both) < 3:
        return None
    parts = [(a[r][what] / b[r][what] - 1) * 100 for r in both if b[r][what]]
    if len(parts) < 3:
        return None
    many = sorted(statistics.median(random.choices(parts, k=len(parts))) for _ in range(4000))
    return statistics.median(parts), many[100], many[3899], len(parts)


short = 0
for kind in ["settings", "search"]:
    for count in ["1", "2"]:
        print(f"\n{kind}, opening {count} (medians, lowest to highest)")
        for label in LABELS:
            got = list(data[kind, count, label].values())
            if len(got) < rounds:
                short += 1
            if not got:
                print(f"  {label:10} nothing")
                continue
            cells = []
            for what, unit in [("shown", "ms"), ("rested", "ms"), ("wall", "ms"), ("work", "M"), ("pages", "")]:
                all_ = [g[what] for g in got]
                cells.append(f"{what} {statistics.median(all_):.0f}{unit} ({min(all_):.0f}-{max(all_):.0f})")
            print(f"  {label:10} n={len(got)} " + "  ".join(cells))
        noise = against(kind, count, "A-again", "A", "rested")
        for one, other in [("A-again", "A"), ("A", "no-themes"), ("A", "no-reader"), ("A", "old"), ("no-themes", "old")]:
            for what in ["rested", "shown", "work"]:
                it = against(kind, count, one, other, what)
                if it is None:
                    continue
                note = ""
                if count == "1" and what == "rested" and other in ("no-themes", "no-reader"):
                    costs = it[0] >= 10 and it[1] > 0 and it[0] > abs(noise[0] if noise else 1e9)
                    note = "   COSTS SOMETHING" if costs else "   no cost by the rule"
                print(f"  {one} against {other}, {what}: {it[0]:+.1f}% (95%: {it[1]:+.1f} to {it[2]:+.1f}), n={it[3]}{note}")
print(f"\nCHECKS: {short} groups too small, {bad} openings without a window")
sys.exit(1 if short or bad else 0)
