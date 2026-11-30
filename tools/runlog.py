"""runlog.py: the frames of a ScarletNX run folder (tools/README.md, "A ScarletNX run folder") that has no overlay
layer's frames.txt, from the game log.

The runtime writes "perf: F frames a second over T s (N shown in all)" every 5 s (src/nx/runtime/main.c), to its
log and to stderr, which the run folder's game.log holds. frame-stamps.py, run on game.log, writes log-stamps.txt:
when each write to the file landed, on CLOCK_MONOTONIC (MONO_NS SIZE LINES MTIME_MONO_NS a line). A perf line's time
is that of the first write whose size holds the line's end, so N presents were made at that time. Between two perf
lines, their frames are equal parts of the time between them: a slow frame shows as a slow 5 s window, never alone."""
import bisect
import os
import re

PERF = re.compile(r"perf: [\d.]+ frames a second over [\d.]+ s \((\d+) shown in all\)")


def stamps(path):
    """[(MONO_NS, SIZE)] of log-stamps.txt, in time order"""
    out = []
    with open(path) as f:
        for n, line in enumerate(f, 1):
            p = line.split()
            if len(p) < 2 or not (p[0].isdigit() and p[1].isdigit()):
                raise ValueError(f"{path} line {n} is not MONO_NS SIZE ...: {line.strip()!r}")
            out.append((int(p[0]), int(p[1])))
    out.sort()
    return out


def log_frames(run):
    """(the first perf line's time, each later frame's end, both CLOCK_MONOTONIC ns, and a sentence that says how), or
    None when the folder has no game.log and log-stamps.txt. ValueError, saying why, when they place no two frames."""
    log, st = os.path.join(run, "game.log"), os.path.join(run, "log-stamps.txt")
    if not (os.path.isfile(log) and os.path.isfile(st)):
        return None
    marks, off = [], 0
    with open(log, "rb") as f:
        for raw in f:
            off += len(raw)
            m = PERF.search(raw.decode(errors="replace"))
            if m:
                marks.append((off, int(m.group(1))))
    seen = stamps(st)
    # the largest size seen by each time: a write's size never falls, but a look can come late
    times, sizes, top = [], [], 0
    for t, size in seen:
        top = max(top, size)
        times.append(t)
        sizes.append(top)
    pts = []
    for end, n in marks:
        i = bisect.bisect_left(sizes, end)
        if i < len(sizes) and (not pts or (n >= pts[-1][0] and times[i] > pts[-1][1])):
            pts.append((n, times[i]))
    if len(pts) < 2:
        raise ValueError(f"{log}: {len(marks)} perf lines, {len(pts)} of them placed by {st}: two are needed to place "
                         f"frames (was the run started with --stats=1, and longer than 10 s?)")
    ends = []
    for (n0, t0), (n1, t1) in zip(pts, pts[1:]):
        k = max(1, n1 - n0)  # a window with no present is one frame as long as the window
        ends += [t0 + (t1 - t0) * j // k for j in range(1, k + 1)]
    how = (f"the game log's perf: lines ({len(pts)} placed on CLOCK_MONOTONIC by log-stamps.txt, about 5 s apart): "
           f"each window's frames are equal parts of it, so a slow frame shows only as a slow window.")
    return pts[0][1], ends, how
