#!/usr/bin/env python3
"""timeline.py: who runs and who waits, frame by frame, in a slice of a profiled run.

  timeline.py RUN OUT.png [--at S] [--ms MS] [--palette FILE] [--threads A,B,...] [--guests N] [--title TEXT]

One row a thread. Its stretches come from perf's switch events (RUN/switches.txt.zst), exact to the microsecond:
running, waiting for a CPU (switched out preempted: it wanted to run) and blocked (switched out of its own accord: it
waits on a lock, an event or I/O). A running stretch is cut between the samples inside it (RUN/perf-script.txt.zst),
each piece coloured by the function its sample goes to, by thread-occupancy.py's rule (the function nearest the leaf
among the thread's heaviest in RUN/fgx/all.folded), so with --palette the colours are that chart's. A running stretch
with no sample inside is hatched: at perf's rate (game-profile.sh's PROFILE_PERF_FREQ) a short stretch can hold none.
The functions that wait by spinning (SPINS below) are marked as such in the legend. Dashed lines are the frames the
game presented (RUN/frames.txt from RUN/window.txt's first frame on). A ScarletNX run folder (tools/README.md) with
no frames.txt gives them from game.log and log-stamps.txt (runlog.py: each 5 s window of the runtime's perf lines cut
in equal frames), and --at counts from its first perf line. The output names the frame source.

Writes OUT.png and OUT.tsv (every piece drawn: thread, tid, start and end ms, state, function, colour).

RUN       a perf run of game-profile.sh, analyzed: switches.txt.zst, perf-script.txt.zst, window.txt, frames.txt and
          fgx/all.folded
--at      seconds after the window's start where the slice begins (default 10)
--ms      the slice's length in ms (default 90)
--threads the runtime's thread groups drawn first, in order (default: main,GPU renderer,GPU draw prep,Vulkan
          recorder,GPU); each is the busiest thread of that name in the slice
--guests  how many other threads follow, the busiest in the slice (default 4)
--palette thread-occupancy.py's OUT.palette.json; without it the slice's functions get colours of their own

Exit 1 when a file is missing or the slice holds no switch event; 2 on a bad argument."""
import argparse
import collections
import csv
import importlib.util
import io
import json
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fgx  # noqa: E402
import runlog  # noqa: E402

DEFAULT_THREADS = ["main", "GPU renderer", "GPU draw prep", "Vulkan recorder", "GPU"]
# the runtime's functions that wait by spinning, and what each waits for
SPINS = {
    "vk_prep_join_wait": "waits for the draw prep thread's half",
    "render_split_join": "waits for the draw prep thread's half",
    "prep_thread": "waits for work from the renderer",
    "plat_spin_hint": "spins (a wait)",
}
STATE_COLOUR = {"cpu": "#f2c94c", "blocked": "#e9ecef"}
HERE = os.path.dirname(os.path.abspath(__file__))


def fail(code, msg):
    print(f"timeline: {msg}", file=sys.stderr)
    sys.exit(code)


def occupancy():
    spec = importlib.util.spec_from_file_location("thread_occupancy", os.path.join(HERE, "thread-occupancy.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def zcat(path):
    p = subprocess.Popen(["zstd", "-dc", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return io.TextIOWrapper(p.stdout, errors="replace"), p


def window_start(run):
    """(the frames.txt line the window starts at, its start in seconds on perf's clock)"""
    path = os.path.join(run, "window.txt")
    for line in open(path):
        m = re.search(r"frames (\d+) clock \S+ mono (\d+)", line)
        if m:
            return int(m.group(1)), int(m.group(2)) / 1e9
    fail(1, f"{path} has no line with 'frames N clock C mono NS' (a route's perf run writes one)")


def frame_edges(run, first, t0):
    """when each frame after the window's first ended, in seconds on perf's clock"""
    times = []
    for i, line in enumerate(open(os.path.join(run, "frames.txt"))):
        parts = [x.strip() for x in line.split(",")]
        if i and len(parts) >= 4:
            times.append(float(parts[3]) / 1e6)
    edges, t = [], t0
    for dt in times[first:]:
        t += dt
        edges.append(t)
    return edges


def switches(run, lo, hi):
    """thread names from COMM records, and each thread's stretches inside [lo, hi]: [(start, end, state)]"""
    name, state, last, ivs, seen = {}, {}, {}, collections.defaultdict(list), collections.Counter()
    text, proc = zcat(os.path.join(run, "switches.txt.zst"))
    for line in text:
        m = re.match(r"\s*(\d+)\s+([\d.]+): PERF_RECORD_(\w+)(.*)", line)
        if not m:
            continue
        tid, t, kind, rest = int(m.group(1)), float(m.group(2)), m.group(3), m.group(4)
        if kind == "COMM":
            c = re.search(r"(?:exec: )?(.+?):\d+/(\d+)", rest.strip(": "))
            if c:
                name[int(c.group(2))] = fgx.thread_name(c.group(1))
            continue
        if kind != "SWITCH":
            continue
        if t > hi + 0.05:
            break
        if lo <= t <= hi:
            seen[tid] += 1
        prev, since = state.get(tid), last.get(tid, lo)
        now = "run" if " IN" in rest else ("cpu" if "preempt" in rest else "blocked")
        if prev is not None and t >= lo and since <= hi:
            ivs[tid].append((max(since, lo), min(t, hi), prev))
        state[tid], last[tid] = now, t
    proc.kill()
    for tid, st in state.items():
        if last[tid] < hi and (seen[tid] or st != "run"):  # a thread with no event in the slice: no state we saw
            ivs[tid].append((max(last[tid], lo), hi, st))
    return name, ivs, seen


def samples(run, lo, hi, name, occ):
    """{(tid, time): the sample's functions, leaf first}, an unnamed frame named by its library as fgx.py does"""
    out, cur = {}, None
    text, proc = zcat(os.path.join(run, "perf-script.txt.zst"))
    for line in text:
        if not line.startswith((" ", "\t")):
            m = re.match(r"(.+?)\s+\d+/(\d+)\s+([\d.]+):", line)
            cur = None
            if m:
                t = float(m.group(3))
                if lo <= t <= hi:
                    cur = (int(m.group(2)), t)
                    name.setdefault(cur[0], fgx.thread_name(m.group(1).strip()))
                elif t > hi + 0.05:
                    break
            continue
        if cur:
            f = line.split()
            if len(f) >= 2:
                fn = f[1]
                if fn == "[unknown]":
                    m = re.search(r"\(([^()]*)\)\s*$", line)
                    fn = f"[{os.path.basename(m.group(1))}]" if m else fn
                out.setdefault(cur, []).append(occ.frame_name(fn))
    proc.kill()
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog=__doc__.split("\n\n", 1)[1])
    ap.add_argument("run")
    ap.add_argument("out")
    ap.add_argument("--at", default="10")
    ap.add_argument("--ms", default="90")
    ap.add_argument("--title", default="")
    ap.add_argument("--palette", default="")
    ap.add_argument("--threads", default=",".join(DEFAULT_THREADS))
    ap.add_argument("--guests", default="4")
    a = ap.parse_args()
    try:
        at, span = float(a.at), float(a.ms)
    except ValueError:
        fail(2, f"--at {a.at} and --ms {a.ms} must be numbers")
    if at < 0 or not 0 < span <= 2000:
        fail(2, f"--at {a.at} must be 0 or more and --ms {a.ms} from above 0 to 2000")
    if not a.guests.isdigit() or int(a.guests) > 16:
        fail(2, f"--guests {a.guests} is not a whole number from 0 to 16")
    if not a.out.endswith(".png"):
        fail(2, f"OUT {a.out} is not a .png")
    have = lambda n: os.path.isfile(os.path.join(a.run, n))  # noqa: E731
    overlay = have("frames.txt")
    need = ["switches.txt.zst", "perf-script.txt.zst", "fgx/all.folded"]
    missing = [n for n in need if not have(n)]
    if overlay and not have("window.txt"):
        missing.append("window.txt (frames.txt is there)")
    if not overlay and not (have("game.log") and have("log-stamps.txt")):
        missing.append("frames.txt and window.txt, or game.log and log-stamps.txt")
    if missing:
        fail(1, f"{a.run} lacks {', '.join(missing)} (a perf run of game-profile.sh or of snx-profile-run.sh, "
                f"analyzed, has them)")
    palette = {}
    if a.palette:
        try:
            palette = json.load(open(a.palette))
        except (OSError, ValueError) as e:
            fail(1, f"--palette {a.palette}: {e}")
    occ = occupancy()

    if overlay:
        first, w0 = window_start(a.run)
        all_edges, source = frame_edges(a.run, first, w0), "the overlay layer's frames.txt"
    else:
        try:
            zero, fends, _ = runlog.log_frames(a.run)
        except (OSError, ValueError) as e:
            fail(1, str(e))
        w0, all_edges = zero / 1e9, [e / 1e9 for e in fends]
        source = "the game log's perf: lines (each 5 s window cut in equal frames)"
    lo, hi = w0 + at, w0 + at + span / 1000
    edges = [e for e in all_edges if lo <= e <= hi]
    name, ivs, seen = switches(a.run, lo, hi)
    if not seen:
        fail(1, f"no switch event from {at:g} s to {at + span / 1000:g} s into {a.run}'s window")
    stacks = samples(a.run, lo, hi, name, occ)
    folded = occ.folded(a.run)
    known = {t: occ.heaviest(rows) for t, rows in folded.items()}
    pts = collections.defaultdict(list)
    for (tid, t), frames in stacks.items():
        pts[tid].append((t, occ.owner(list(reversed(frames)), known.get(name.get(tid, ""), set()))))
    run_ms = {tid: sum(e - s for s, e, st in v if st == "run") * 1000 for tid, v in ivs.items()}
    rows = []
    for n in [t.strip() for t in a.threads.split(",") if t.strip()]:
        tids = sorted((t for t in ivs if name.get(t) == n), key=lambda t: -run_ms.get(t, 0))
        if tids and run_ms.get(tids[0], 0) > 0.05:
            rows.append((n, tids[0]))
        else:
            print(f"timeline: no thread '{n}' ran in the slice: no row")
    fixed = {n for n, _ in rows}
    others = sorted((t for t in ivs if name.get(t) and name[t] not in fixed and seen[t] and pts.get(t)),
                    key=lambda t: -run_ms.get(t, 0))
    rows += [(name[t], t) for t in others[:int(a.guests)] if run_ms[t] > 1]

    # the pieces drawn, coloured by function
    pieces = []
    for y, (n, tid) in enumerate(rows):
        ps = sorted(pts.get(tid, []))
        for s0, s1, st in ivs[tid]:
            if s1 <= s0:
                continue
            if st != "run":
                pieces.append((y, n, tid, s0, s1, st, ""))
                continue
            inside = [(t, f) for t, f in ps if s0 <= t <= s1]
            if not inside:
                pieces.append((y, n, tid, s0, s1, "run, no sample", ""))
                continue
            cuts = [s0] + [(inside[i][0] + inside[i + 1][0]) / 2 for i in range(len(inside) - 1)] + [s1]
            for i, (_, f) in enumerate(inside):
                pieces.append((y, n, tid, cuts[i], cuts[i + 1], "run", f))
    # a function the palette has no colour for is its "other", as in the occupancy chart; without a palette the
    # slice's busiest functions get the colours
    busy = collections.Counter()
    for _, _, _, s0, s1, st, f in pieces:
        if st == "run":
            busy[f] += s1 - s0
    if palette:
        shown = {f: (f if f in palette else "other") for f in busy}
        colours = dict(palette)
    else:
        order = [f for f, _ in busy.most_common()]
        shown = {f: (f if i < len(occ.COLOURS) else "other") for i, f in enumerate(order)}
        colours = {f: occ.COLOURS[i] for i, f in enumerate(order[:len(occ.COLOURS)])}
    colours.setdefault("other", occ.OTHER)
    used = collections.Counter()
    for f, w in busy.items():
        used[shown[f]] += w
    base = a.out[:-4]
    with open(base + ".tsv", "w", newline="") as fh:
        w = csv.writer(fh, delimiter="\t", lineterminator="\n")
        w.writerow(["thread", "tid", "start ms", "end ms", "state", "function", "colour"])
        for _, n, tid, s0, s1, st, f in pieces:
            c = colours[shown[f]] if st == "run" else ("hatched" if st == "run, no sample" else STATE_COLOUR[st])
            w.writerow([n, tid, f"{(s0 - lo) * 1000:.3f}", f"{(s1 - lo) * 1000:.3f}", st, f, c])

    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    fig, ax = plt.subplots(figsize=(15, 1.8 + 0.55 * len(rows)))
    for y, _, _, s0, s1, st, f in pieces:
        x, w = (s0 - lo) * 1000, (s1 - s0) * 1000
        if st == "run":
            ax.barh(y, w, left=x, color=colours[shown[f]], height=0.7, edgecolor="none")
            if f in SPINS and w > 3:
                ax.text(x + w / 2, y, SPINS[f], ha="center", va="center", fontsize=6)
        elif st == "run, no sample":
            ax.barh(y, w, left=x, color="white", height=0.7, edgecolor="#8a8a8a", hatch="////", linewidth=0.3)
        else:
            ax.barh(y, w, left=x, color=STATE_COLOUR[st], height=0.35 if st == "blocked" else 0.7, edgecolor="none")
    for e in edges:
        ax.axvline((e - lo) * 1000, color="#555", linewidth=0.8, linestyle="--")
    ax.set_yticks(range(len(rows)), [f"{n} ({tid})" for n, tid in rows], fontsize=8)
    ax.invert_yaxis()
    ax.set_xlim(0, span)
    ax.set_xlabel(f"ms from {at:g} s into the measured window; dashed: a frame presented")
    keys = [f for f, _ in used.most_common(16)]
    handles = [plt.Rectangle((0, 0), 1, 1, color=colours[f]) for f in keys]
    labels = [f + (" (spins: a wait)" if f in SPINS else "") for f in keys]
    handles += [plt.Rectangle((0, 0), 1, 1, facecolor="white", edgecolor="#8a8a8a", hatch="////")]
    handles += [plt.Rectangle((0, 0), 1, 1, color=STATE_COLOUR[k]) for k in ("cpu", "blocked")]
    labels += ["runs, no sample inside", "ready, waits for a CPU", "blocked (a lock, an event or I/O)"]
    ax.legend(handles, labels, loc="upper center", bbox_to_anchor=(0.5, -0.2), ncol=5, fontsize=7, frameon=False)
    ax.set_title(a.title or f"Who runs and who waits: {os.path.basename(os.path.normpath(a.run))}", loc="left",
                 fontsize=10)
    ax.spines[["top", "right"]].set_visible(False)
    fig.tight_layout()
    fig.savefig(a.out, dpi=110)
    print(f"chart: {a.out} (table {base}.tsv); rows: {', '.join(n for n, _ in rows)}; frames: {len(edges)}; frame source: {source}")


if __name__ == "__main__":
    main()
