#!/usr/bin/env python3
"""thread-occupancy.py: what occupies each thread of a profiled run, one panel a run, side by side.

  thread-occupancy.py OUT.png LABEL=RUN [LABEL=RUN...] [--title TEXT] [--threads A,B,...] [--names N]

Each thread's bar is its running ms a frame in the normal frames (frame-blame.py's "running, others", RUN/blame/
report.md), split by what its samples were inside (fgx.py's RUN/fgx/all.folded): each sample goes to the function
nearest its leaf among the thread's heaviest (the 12 with the most samples inside them, the thread's own loops, inside
over 60% of its samples, left out), so a long function's callees fold into it and the bar names the work, not libc's
memcpy alone. The N functions with the most ms over every bar get a colour each, the same in every panel; the rest is
"other". Lower is better.

Writes OUT.png, OUT.tsv (every run, thread and function with its ms a frame: the table under the chart, uncut) and
OUT.palette.json (function -> colour, which timeline.py --palette reads so its colours are these).

--threads   the thread groups drawn, in order (default: GPU renderer,GPU draw prep,main,Vulkan recorder,GPU, the
            runtime's, each said and left out where no run has it); one named here that no run has is refused, one
            that only some runs have is said
--names     how many functions get a colour (default 18, at most 18)
--title     the chart's title (default "What occupies each thread")

Exit 1 when a run lacks a file or its report has no thread table; 2 on a bad argument."""
import argparse
import collections
import csv
import json
import os
import re
import sys

DEFAULT_THREADS = ["GPU renderer", "GPU draw prep", "main", "Vulkan recorder", "GPU"]
TOP_PER_THREAD = 8  # functions a bar names; the rest of it is "other"
HEAVY_KEEP = 12  # a thread's heaviest functions that samples are given to
LOOP_SHARE = 0.6  # a function inside more of a thread's samples than this is its loop, never the one named
OTHER = "#d1d1d1"
# tab20 without its two greys, which "other" would be confused with
COLOURS = ["#1f77b4", "#aec7e8", "#ff7f0e", "#ffbb78", "#2ca02c", "#98df8a", "#d62728", "#ff9896", "#9467bd",
           "#c5b0d5", "#8c564b", "#c49c94", "#e377c2", "#f7b6d2", "#bcbd22", "#dbdb8d", "#17becf", "#9edae5"]


def fail(code, msg):
    print(f"thread-occupancy: {msg}", file=sys.stderr)
    sys.exit(code)


def running_ms(run):
    """{thread group: running ms a normal frame} from frame-blame.py's report"""
    path = os.path.join(run, "blame", "report.md")
    if not os.path.isfile(path):
        fail(1, f"{path} is missing: run frame-blame.py {run} first")
    text = open(path).read()
    head = "## Each thread group"
    if head not in text:
        fail(1, f"{path} has no '{head}' table")
    out = {}
    for line in text.split(head, 1)[1].splitlines()[1:]:
        if line.startswith("## "):
            break
        c = [x.strip() for x in line.strip().strip("|").split("|")]
        if len(c) >= 3 and c[0] not in ("thread", "") and not c[0].startswith("-"):
            try:
                out[c[0]] = float(c[2])
            except ValueError:
                fail(1, f"{path}: thread {c[0]}'s 'running, others' is {c[2]!r}, not a number")
    if not out:
        fail(1, f"{path}: the '{head}' table has no row")
    return out


def frame_source(run):
    """the frame source frame-blame.py's report names: the overlay layer's frames.txt or the game log's perf lines"""
    m = re.search(r"Frame source: (the overlay layer's frames\.txt|the game log's perf: lines)",
                  open(os.path.join(run, "blame", "report.md")).read())
    return m.group(1) if m else "not said (a report of frame-blame.py from before it named one)"


def frame_name(f):
    """a frame as the charts show it: the game's own code by what it is, never by its file's name (a title ID)"""
    return "[game code]" if re.fullmatch(r"\[.*_code\.so\]", f) else f


def folded(run):
    """{thread: [(frames root to leaf, samples)]} from fgx.py's all.folded"""
    path = os.path.join(run, "fgx", "all.folded")
    if not os.path.isfile(path):
        fail(1, f"{path} is missing: run fgx.py report on {run} first")
    out = collections.defaultdict(list)
    for line in open(path):
        stack, _, n = line.rstrip("\n").rpartition(" ")
        if stack and n.isdigit():
            frames = stack.split(";")
            out[frames[0]].append(([frame_name(f) for f in frames[1:]], int(n)))
    return out


def heaviest(rows):
    """a thread's functions that samples are given to: the HEAVY_KEEP with the most samples inside them, its loops
    (inside over LOOP_SHARE of them) left out. rows: [(frames, samples)]"""
    total = sum(n for _, n in rows) or 1
    inside = collections.Counter()
    for frames, n in rows:
        for f in set(frames):
            inside[f] += n
    kept = [f for f, n in sorted(inside.items(), key=lambda x: (-x[1], x[0])) if n / total <= LOOP_SHARE]
    return set(kept[:HEAVY_KEEP])


def owner(frames, known):
    """the function a sample is given to: the one nearest its leaf among known, else its leaf"""
    return next((f for f in reversed(frames) if f in known), frames[-1] if frames else "?")


def split(rows):
    known = heaviest(rows)
    c = collections.Counter()
    for frames, n in rows:
        c[owner(frames, known)] += n
    return c


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog=__doc__.split("\n\n", 1)[1])
    ap.add_argument("out")
    ap.add_argument("runs", nargs="+", metavar="LABEL=RUN")
    ap.add_argument("--title", default="What occupies each thread")
    ap.add_argument("--threads", default=None)
    ap.add_argument("--names", default="18")
    a = ap.parse_args()
    if not a.out.endswith(".png"):
        fail(2, f"OUT {a.out} is not a .png")
    if not a.names.isdigit() or not 1 <= int(a.names) <= len(COLOURS):
        fail(2, f"--names {a.names} is not a whole number from 1 to {len(COLOURS)}")
    names_n = int(a.names)
    named = a.threads is not None
    threads = [t.strip() for t in a.threads.split(",") if t.strip()] if named else list(DEFAULT_THREADS)
    if not threads:
        fail(2, f"--threads {a.threads!r} names no thread")
    runs = []
    for arg in a.runs:
        label, eq, run = arg.rpartition("=")
        if not eq or not label or not run:
            fail(2, f"{arg!r} is not LABEL=RUN")
        if not os.path.isdir(run):
            fail(1, f"run {run} (of {label}) is not a folder")
        runs.append((label, run))
    data = []
    for label, run in runs:
        ms, rows = running_ms(run), folded(run)
        print(f"thread-occupancy: {label}: frame source: {frame_source(run)}")
        data.append((label, ms, {t: split(rows[t]) for t in rows}))
    for t in threads:
        have = [label for label, ms, lv in data if t in ms and lv.get(t)]
        if not have:
            known = sorted(set(data[0][1]) & set(data[0][2]))
            if named:
                fail(2, f"--threads: '{t}' is in no run's report and folded stacks ({data[0][0]} has: {', '.join(known)})")
            print(f"thread-occupancy: '{t}' (a default thread) is in no run: no bar")
        elif len(have) < len(data):
            print(f"thread-occupancy: '{t}' only in {', '.join(have)}: no bar in the others")
    # each bar's parts in ms, and one colour per function across every panel
    parts, weight = {}, collections.Counter()
    for label, ms, lv in data:
        for t in threads:
            c = lv.get(t)
            if not c or t not in ms:
                continue
            s = sum(c.values())
            parts[(label, t)] = [(f, ms[t] * n / s) for f, n in sorted(c.items(), key=lambda x: (-x[1], x[0]))]
            for f, w in parts[(label, t)][:TOP_PER_THREAD]:
                weight[f] += w
    names = [f for f, _ in sorted(weight.items(), key=lambda x: (-x[1], x[0]))[:names_n]]
    colour = {f: COLOURS[i] for i, f in enumerate(names)}
    colour["other"] = OTHER
    base = a.out[:-4]
    with open(base + ".tsv", "w", newline="") as f:
        w = csv.writer(f, delimiter="\t", lineterminator="\n")
        w.writerow(["run", "thread", "function", "ms a frame"])
        for (label, t), ps in parts.items():
            for fn, ms_ in ps:
                w.writerow([label, t, fn, f"{ms_:.3f}"])
    with open(base + ".palette.json", "w") as f:
        json.dump(colour, f, indent=1)

    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    fig, axes = plt.subplots(len(data), 1, figsize=(12, 2.4 + 1.1 * len(threads) * len(data)), sharex=True,
                             squeeze=False)
    for ax, (label, ms, _) in zip(axes[:, 0], data):
        rows = [t for t in threads if (label, t) in parts]
        for y, t in enumerate(rows):
            x = 0.0
            ps = [(f, w) for f, w in parts[(label, t)] if f in colour and f != "other"][:TOP_PER_THREAD]
            rest = ms[t] - sum(w for _, w in ps)
            for f, w in ps + [("other", rest)]:
                ax.barh(y, w, left=x, color=colour[f], edgecolor="white", linewidth=1.5)
                if w >= 1.2:
                    ax.text(x + w / 2, y, f"{w:.1f}", ha="center", va="center", fontsize=7)
                x += w
            ax.text(x + 0.3, y, f"{ms[t]:.1f} ms", va="center", fontsize=8)
        ax.set_yticks(range(len(rows)), rows)
        ax.invert_yaxis()
        ax.set_title(label, loc="left", fontsize=10)
        ax.grid(axis="x", color="#ddd", linewidth=0.6)
        ax.spines[["top", "right"]].set_visible(False)
    axes[-1, 0].set_xlabel("ms a frame each thread runs (normal frames; lower is better), split by the heaviest of "
                           "its functions each sample is inside")
    handles = [plt.Rectangle((0, 0), 1, 1, color=colour[f]) for f in names + ["other"]]
    fig.legend(handles, names + ["other"], loc="lower center", ncol=4, fontsize=7, frameon=False)
    fig.suptitle(a.title, x=0.02, ha="left", fontsize=12)
    fig.tight_layout(rect=(0, 0.04 + 0.018 * ((len(names) + 4) // 4), 1, 0.96))
    fig.savefig(a.out, dpi=110)
    print(f"chart: {a.out} (table {base}.tsv, palette {base}.palette.json)")


if __name__ == "__main__":
    main()
