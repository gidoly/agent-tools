#!/usr/bin/env python3
"""frame-blame.py RUN: what each thread did in each frame of a profiled run's window, and what the slow frames hold
that the others do not. RUN is a perf run of tools/game-profile.sh, analyzed (game-profile.sh analyze RUN runs this
last): its frames.txt (Mesa's overlay layer, a line a present), flushes.txt (tools/frame-stamps.py: when each block of
frames.txt landed, on CLOCK_MONOTONIC), window.txt, perf-script.txt.zst (fgx.py's samples), switches.txt.zst (perf's
switch events, -k CLOCK_MONOTONIC), map/ and prog.txt.

How the frames meet the samples. The layer writes frames.txt a block at a time, inside the present of the frame whose
line did not fit (or, flushed a line at a time, of the frame it just wrote): each write is a frame's end on perf's
clock. Every write gives the run clock's zero; each is seen a little after it landed, never before, so the earliest
zero of them is taken, and the spread of the others is said (it bounds how far a frame's edge may be off). Each
frame i is then [zero + its start, zero + its end) on perf's clock.

What a thread did in a frame, from its switch events: running (on a CPU), waiting for a CPU (switched out preempted:
it wanted to run) or blocked (switched out of its own accord: it waited on something). Threads go by their name (the
runtime names its threads: GPU, main, Vulkan recorder, guest...), the game's guest threads summed. A blocked stretch is
named by the thread's last sample before it (within 10 ms): its three innermost runtime functions, where it went to
wait; the stretches are counted too (a round trip to another thread a frame is one each).
What ran: each sample's category (fgx.py's) and its innermost runtime function.

A slow frame is one of 1.5 times the window's median frame time or more. Writes to RUN/blame/: frames.csv (a row a
frame: its start on the run's clock, ms, slow, and per thread group running, waiting for a CPU and blocked ms and the
function it ran most), blocked.csv (every thread group's every blocked stretch name, the report's table uncut: ms and
stretches a frame over the window, in the slow frames and in the others), report.md (its first line printed: the
groups whose running and blocked time grow most in the slow frames; then the alignment, the groups slow against the
others, where they blocked, what ran, the slowest frames) and blame.png (frame times with the slow ones marked; per
main thread group its running and waiting ms each frame).
A ScarletNX run folder (tools/README.md) with no frames.txt gives the frames from its game.log and log-stamps.txt
instead (runlog.py: each 5 s window of the runtime's perf lines cut into equal frames), and window.txt is optional
there (every frame, without it). The report and stdout name the frame source.
Exit 1, saying why, when a file is missing or holds no window, or no write of frames.txt can be placed; 2 on a bad
argument."""
import bisect
import re
import collections
import csv
import os
import statistics
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fgx  # noqa: E402
import runlog  # noqa: E402

SLOW = 1.5  # a slow frame: this many times the window's median frame time, or more
BEFORE_NS = 10_000_000  # a blocked stretch is named by a sample at most this long before it
MAIN = ("GPU", "GPU renderer", "main", "Vulkan recorder", "guest")  # the groups the chart draws, when the run has them
BLOCKS = (65536, 32768, 16384, 8192, 4096, 2048, 1024, 512)


def fail(msg):
    print(f"frame-blame.py: {msg}", file=sys.stderr)
    sys.exit(1)


def read_frames(path):
    out = []
    with open(path, errors="replace") as f:
        head = f.readline()
        if "frame_timing" not in head:
            fail(f"{path}: its first line is not the overlay layer's header: {head.strip()!r}")
        for n, line in enumerate(f, 2):
            if not line.endswith("\n"):
                break
            p = [x.strip() for x in line.split(",")]
            if len(p) < 4 or not p[3].isdigit():
                fail(f"{path} line {n} is not a frame: {line.strip()!r}")
            out.append(int(p[3]))
    if not out:
        fail(f"{path} holds no frame")
    return out


def anchors(path, frames):
    """[(frame index k, T ns)]: frame k (1-based) ended at T; and how the layer wrote ("block of B bytes" or "a line
    at a time"), and the writes left out"""
    recs = []
    with open(path) as f:
        for n, line in enumerate(f, 1):
            p = line.split()
            if len(p) < 3 or not all(x.isdigit() for x in p[:3]):
                fail(f"{path} line {n} is not MONO_NS SIZE LINES: {line.strip()!r}")
            recs.append((int(p[0]), int(p[1]), int(p[2])))
    n = len(frames)
    mid = [r for r in recs if r[1] > 0 and r[2] >= 2 and r[2] - 1 < n]  # the last write, at the end, holds every frame
    if not mid:
        fail(f"{path}: no write of frames.txt made while frames were drawn ({len(recs)} writes, {n} frames): no frame can be placed")
    how, left = "a line at a time", []
    for b in BLOCKS:
        whole = [r for r in mid if r[1] % b == 0]
        if len(whole) * 10 >= len(mid) * 9:
            how, left, mid = f"a block of {b} bytes at a time", [r for r in mid if r[1] % b], whole
            break
    # a block lands in the present of the frame whose line did not fit, the one after the last whole line (the
    # header is a line too); a line at a time, in the present of the frame it wrote
    ks = [(r[2] if how.startswith("a block") else r[2] - 1, r[0]) for r in mid]
    return [(k, t) for k, t in ks if 1 <= k <= n], how, left


def read_window(path, ends):
    """(first, last) frame indices (1-based) of the window: by the clock seconds window.txt marks (frames that start
    in [FROM, TO)) or by the frame counts it marks (frames A+1 to B)"""
    rows = [line.split() for line in open(path) if line.startswith("present")]
    if len(rows) < 2:
        fail(f"{path} marks no window (its two 'present' lines)")
    def field(r, k):
        return r[r.index(k) + 1] if k in r[:-1] else None
    a, b = field(rows[0], "clock"), field(rows[1], "clock")
    if a is not None and b is not None:
        lo, hi = float(a) * 1e6, float(b) * 1e6
        idx = [i for i in range(1, len(ends)) if lo <= ends[i - 1] < hi]
        if not idx:
            fail(f"{path}: no frame starts between {a} and {b} s of the run's clock ({ends[-1] / 1e6:.1f} s in all)")
        return idx[0], idx[-1], f"{a} to {b} s of the run's clock"
    a, b = field(rows[0], "frames"), field(rows[1], "frames")
    if a is None or b is None:
        fail(f"{path} marks neither clock seconds nor frames at its ends")
    a, b = int(a) + 1, min(int(b), len(ends) - 1)
    if b < a:
        fail(f"{path}: the window holds no frame (frames {a} to {b})")
    return a, b, f"frames {a} to {b} of frames.txt"


def zlines(path):
    if path.endswith(".zst"):
        p = subprocess.Popen(["zstdcat", path], stdout=subprocess.PIPE, text=True, errors="replace")
        yield from p.stdout
        if p.wait():
            fail(f"zstdcat {path} failed")
    else:
        with open(path, errors="replace") as f:
            yield from f


def ns(t):
    s, _, f = t.partition(".")
    return int(s) * 1_000_000_000 + int((f + "000000000")[:9])


TASK = re.compile(r"PERF_RECORD_(FORK|EXIT)\((\d+):(\d+)\)")
COMM = re.compile(r"PERF_RECORD_COMM(?: exec)?: (.*):(\d+)/(\d+)\s*$")


def read_switches(path):
    """tid -> [(ns, state after it)] and tid -> name. A switch: 'run' after IN, 'cpu' after OUT preempt (it wanted a
    CPU), 'blocked' after OUT; a thread made (FORK) is 'new', waiting for a CPU until it first runs, and one that ended
    (EXIT) is 'gone'. perf writes switches whether its events are on or not, so a thread's state when the window opens is the
    one its last event before it left; its name is its last COMM's (a thread names itself after it starts)."""
    out, names = collections.defaultdict(list), {}
    for line in zlines(path):
        p = line.split()
        if len(p) < 3:
            continue
        if p[2] == "PERF_RECORD_SWITCH" and len(p) >= 4:
            tid, t = int(p[0].split("/")[-1]), ns(p[1].rstrip(":"))
            out[tid].append((t, "run" if p[3] == "IN" else "cpu" if p[4:5] == ["preempt"] else "blocked"))
            continue
        m = TASK.search(line)
        if m and ":" in p[1]:
            out[int(m.group(3))].append((ns(p[1].rstrip(":")), "new" if m.group(1) == "FORK" else "gone"))
            continue
        m = COMM.search(line)
        if m:
            names[int(m.group(3))] = m.group(1)
    for v in out.values():
        v.sort(key=lambda e: e[0])
    return out, names


def read_names(*paths):
    out = {}
    for p in paths:
        if os.path.exists(p):
            for line in open(p):
                if not line.startswith("#"):
                    f = line.rstrip("\n").split("\t")
                    if len(f) >= 2 and f[0].isdigit():
                        out[int(f[0])] = f[1]
    return out


def where(cls, s, depth):
    """The innermost runtime functions of a sample (depth of them, innermost first, the C library's stand-ins
    skipped), "game code" for a sample in the game's code, else its leaf's library"""
    out = []
    if s.frames and (s.frames[0][1] == cls.code or fgx.JIT.match(s.frames[0][1])):
        return "game code"
    for sym, dso, ip, inl in s.frames:
        if dso == cls.prog:
            name = cls.where(sym, ip, inl)[0]
            if name not in fgx.PASS and (not out or out[-1] != name):
                out.append(name)
                if len(out) == depth:
                    break
    if out:
        return " < ".join(out)
    if s.frames:
        sym, dso = s.frames[0][:2]
        return "game code" if dso == cls.code else fgx.tidy(sym, dso)
    return "?"


def main():
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    d = sys.argv[1]
    for f in ("perf-script.txt.zst", "switches.txt.zst", "prog.txt", "map/srcmap.tsv", "map/symtab.tsv"):
        if not os.path.exists(os.path.join(d, f)):
            fail(f"{d} has no {f}")
    if os.path.exists(os.path.join(d, "frames.txt")):  # the overlay layer's frames
        for f in ("flushes.txt", "window.txt"):
            if not os.path.exists(os.path.join(d, f)):
                fail(f"{d} has no {f}")
        frames = read_frames(os.path.join(d, "frames.txt"))
        ends = [0]
        for us in frames:
            ends.append(ends[-1] + us)  # ends[i]: frame i's end on the run's clock, us
        anc, how, left = anchors(os.path.join(d, "flushes.txt"), frames)
        if not anc:
            fail(f"{d}/flushes.txt: no write lands on a frame of frames.txt")
        zeros = sorted(t - ends[k] * 1000 for k, t in anc)
        zero = zeros[0]
        late = [z - zero for z in zeros]
        first, last, wdesc = read_window(os.path.join(d, "window.txt"), ends)
        source = ("Frame source: the overlay layer's frames.txt. "
                  f"Frames placed on perf's clock by {len(anc)} writes of frames.txt, the layer writing {how}"
                  + (f" ({len(left)} writes of another size left out)" if left else "")
                  + f": the writes put the run's zero within {late[len(late) // 2] / 1e6:.2f} ms of each other at the "
                  f"median, {late[-1] / 1e6:.2f} ms at most (each seen a little after it landed; the earliest is taken).")
    else:  # a ScarletNX run folder: the game log's perf lines
        try:
            got = runlog.log_frames(d)
        except (OSError, ValueError) as e:
            fail(str(e))
        if got is None:
            fail(f"{d} has neither frames.txt (the overlay layer's, with flushes.txt) nor game.log and log-stamps.txt "
                 f"(a ScarletNX run folder's, tools/snx-profile-run.sh)")
        zero, fends, how = got
        ends = [0] + [(e - zero) / 1000 for e in fends]
        frames = [ends[i] - ends[i - 1] for i in range(1, len(ends))]
        if os.path.exists(os.path.join(d, "window.txt")):
            first, last, wdesc = read_window(os.path.join(d, "window.txt"), ends)
        else:
            first, last, wdesc = 1, len(frames), f"every frame the game log places, {len(frames)}"
        source = "Frame source: " + how
    pres = [zero + e * 1000 for e in ends]  # pres[i]: frame i's end on perf's clock, ns
    lo, hi = pres[first - 1], pres[last]
    ms = {i: frames[i - 1] / 1000 for i in range(first, last + 1)}
    med = statistics.median(ms.values())
    slow = {i for i, v in ms.items() if v >= SLOW * med}
    prog_lines = open(os.path.join(d, "prog.txt")).read().splitlines()
    prog = os.path.basename(prog_lines[0])
    code = next((os.path.basename(x[5:]) for x in prog_lines if x.startswith("code ")), None)
    cls = fgx.Classifier(prog, fgx.load_srcmap(os.path.join(d, "map/srcmap.tsv")),
                         fgx.load_symtab(os.path.join(d, "map/symtab.tsv")), code)
    samples = [s for s in fgx.parse(os.path.join(d, "perf-script.txt.zst")) if lo <= s.time * 1e9 < hi]
    if not samples:
        fail(f"{d}/perf-script.txt.zst: no sample inside the window ({wdesc}) on perf's clock: was perf recorded with -k CLOCK_MONOTONIC?")
    cls.find_base(samples)
    switches, born = read_switches(os.path.join(d, "switches.txt.zst"))
    names = read_names(os.path.join(d, "tasks-start.txt"), os.path.join(d, "tasks-end.txt"))
    for tid, n in born.items():
        names.setdefault(tid, n)
    for s in samples:
        names.setdefault(s.tid, s.comm)
    role, _ = fgx.roles(samples, prog, code)

    def group(tid):
        n = fgx.thread_name(names.get(tid, "?"))
        return "guest" if role.get(tid) == "game" or n == "guest" else n

    if not switches:
        fail(f"{d}/switches.txt.zst holds no switch event: perf recorded without --switch-events (a run from before 19/11)")
    # samples by frame and thread
    by_tid = collections.defaultdict(list)
    fcat = collections.defaultdict(collections.Counter)  # (frame, group) -> where -> samples
    gcat = {True: collections.defaultdict(collections.Counter), False: collections.defaultdict(collections.Counter)}
    for s in samples:
        t = round(s.time * 1e9)
        i = bisect.bisect_right(pres, t, first - 1, last + 1)  # frame i: pres[i-1] <= t < pres[i]
        if i < first or i > last:
            continue
        g = group(s.tid)
        w = where(cls, s, 1)
        fcat[(i, g)][w] += 1
        gcat[i in slow][g][f"{w} ({cls.sample(s, role.get(s.tid, '?'))})"] += 1
        by_tid[s.tid].append((t, s))
    for v in by_tid.values():
        v.sort(key=lambda x: x[0])
    # each thread's states, cut at the frames' edges
    acc = collections.defaultdict(lambda: [0, 0, 0])  # (frame, group) -> ns running, waiting for a CPU, blocked
    waits = {True: collections.Counter(), False: collections.Counter()}  # (group, where) -> blocked ns
    nwaits = {True: collections.Counter(), False: collections.Counter()}  # (group, where) -> blocked stretches
    for tid, ev in switches.items():
        g = group(tid)
        st = ev[0][1]
        # before its first event a thread made later (FORK) did not exist; one perf found had been running if its
        # first event switched it out, else it was off the CPU
        segs = [] if st == "new" or ev[0][0] <= lo else [(lo, ev[0][0], "blocked" if st == "run" else "run")]
        for (t0, s0), (t1, _) in zip(ev, ev[1:]):
            segs.append((t0, t1, s0))
        segs.append((ev[-1][0], hi, ev[-1][1]))
        segs = [x for x in segs if x[2] != "gone"]
        ts = by_tid.get(tid, [])
        tt = [x[0] for x in ts]
        for a, b, state in segs:
            a, b = max(a, lo), min(b, hi)
            if b <= a:
                continue
            k = {"run": 0, "cpu": 1, "new": 1, "blocked": 2}[state]
            name = None
            if state == "blocked":
                j = bisect.bisect_right(tt, a) - 1
                name = where(cls, ts[j][1], 3) if j >= 0 and a - tt[j] <= BEFORE_NS else "(no sample just before)"
                if a < b:
                    j = bisect.bisect_right(pres, a, first - 1, last + 1)
                    nwaits[j in slow][(g, name)] += 1
            i = bisect.bisect_right(pres, a, first - 1, last + 1)
            while i <= last and a < b:
                e = min(b, pres[i])
                acc[(i, g)][k] += e - a
                if name:
                    waits[i in slow][(g, name)] += e - a
                a, i = e, i + 1
    groups = sorted({g for (_, g) in acc} | {g for (_, g) in fcat})
    out = os.path.join(d, "blame")
    os.makedirs(out, exist_ok=True)
    n_slow, n_norm = len(slow), len(ms) - len(slow)

    def mean(kind, g, sl):
        n = n_slow if sl else n_norm
        return sum(acc[(i, g)][kind] for i in ms if (i in slow) == sl) / 1e6 / n if n else 0.0

    with open(os.path.join(out, "frames.csv"), "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["frame", "start_s", "ms", "slow"] + [f"{g} {k}" for g in groups for k in ("run_ms", "cpu_wait_ms", "blocked_ms", "ran")])
        for i in sorted(ms):
            row = [i, f"{ends[i - 1] / 1e6:.3f}", f"{ms[i]:.3f}", int(i in slow)]
            for g in groups:
                a = acc.get((i, g), [0, 0, 0])
                top = fcat.get((i, g))
                row += [f"{a[0] / 1e6:.2f}", f"{a[1] / 1e6:.2f}", f"{a[2] / 1e6:.2f}", top.most_common(1)[0][0] if top else ""]
            w.writerow(row)
    # the report's blocked table keeps 24 rows, ordered by how much more the slow frames hold: this keeps every row,
    # so two runs compare on where their threads wait over the whole window
    with open(os.path.join(out, "blocked.csv"), "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["group", "blocked_in", "ms_a_frame", "times_a_frame", "ms_a_slow_frame", "times_a_slow_frame",
                    "ms_a_frame_others", "times_a_frame_others"])
        n_all = max(n_slow + n_norm, 1)
        for g, n in sorted(set(waits[True]) | set(waits[False]), key=lambda k: (-(waits[True][k] + waits[False][k]), k)):
            w.writerow([g, n, f"{(waits[True][(g, n)] + waits[False][(g, n)]) / 1e6 / n_all:.3f}",
                        f"{(nwaits[True][(g, n)] + nwaits[False][(g, n)]) / n_all:.3f}",
                        f"{waits[True][(g, n)] / 1e6 / max(n_slow, 1):.3f}", f"{nwaits[True][(g, n)] / max(n_slow, 1):.3f}",
                        f"{waits[False][(g, n)] / 1e6 / max(n_norm, 1):.3f}", f"{nwaits[False][(g, n)] / max(n_norm, 1):.3f}"])
    rows = []
    for g in groups:
        r = [mean(k, g, True) for k in range(3)] + [mean(k, g, False) for k in range(3)]
        rows.append((g, r))
    ran = {g for g, r in rows if r[0] >= 0.05 or r[3] >= 0.05}  # a group that never ran is only a sleeper
    rows = [x for x in rows if x[0] in ran]
    grow = max(rows, key=lambda x: x[1][0] - x[1][3])
    rep = []
    head = (f"{n_slow} slow frames of {len(ms)} (>= {SLOW * med:.1f} ms, {SLOW}x the median {med:.1f} ms; {wdesc}): "
            "ms a frame running, slow against the others: "
            + ", ".join(f"{g} {r[0]:.1f}/{r[3]:.1f}" for g in MAIN for gg, r in rows if gg == g)
            + f"; grown most: {grow[0]}, {grow[1][0] - grow[1][3]:+.1f} ms")
    if not slow:
        head = f"no slow frame of {len(ms)} (none >= {SLOW * med:.1f} ms, {SLOW}x the median {med:.1f} ms; {wdesc})"
    # frames presented while the game made none: the GPU thread and the game's main thread idle in a row of frames (the
    # runtime redraws its stats or showcase layer over the last frame, 30 a second after 250 ms with no frame, and the
    # overlay counts each as a frame, so a freeze reads as one slow frame and then a steady pace)
    frozen = []
    keys = [g for g in ("GPU", "main") if g in groups]
    if keys:
        cur = None
        for i in sorted(ms):
            idle = all(acc.get((i, g), [0, 0, 0])[0] < 1e5 for g in keys)
            if idle:
                cur = [i, i] if cur is None else [cur[0], i]
            elif cur:
                frozen.append(cur)
                cur = None
        if cur:
            frozen.append(cur)
        frozen = [(a, b) for a, b in frozen if ends[b] - ends[a - 1] >= 100_000]
    if frozen:
        lost = sum(ends[b] - ends[a - 1] for a, b in frozen) / 1e6
        head += (f"; frozen {lost:.1f} s in {len(frozen)} stretches over 100 ms ({sum(b - a + 1 for a, b in frozen)} of "
                 f"the frames presented were redraws while {' and '.join(keys)} ran nothing)")
    rep.append(head)
    rep.append("")
    if frozen:
        rep.append("## Frozen: the window presented, the game made no frame")
        rep.append("")
        fgx.table(rep, ("from s", "to s", "ms", "frames presented"),
                  [(f"{ends[a - 1] / 1e6:.2f}", f"{ends[b] / 1e6:.2f}", f"{(ends[b] - ends[a - 1]) / 1e3:.0f}", b - a + 1)
                   for a, b in frozen])
    busy_tid, busy_n = collections.Counter(s.tid for s in samples
                                           if first <= bisect.bisect_right(pres, round(s.time * 1e9), first - 1, last + 1) <= last
                                           ).most_common(1)[0]
    rep.append(f"{source} "
               f"Running, waiting for a CPU and blocked come from perf's switch events; what ran from its samples "
               f"(user mode, {busy_n / (last - first + 1):.1f} samples a frame in the busiest thread, {fgx.thread_name(names.get(busy_tid, '?'))}: "
               f"a group's mix is read over many frames).")
    rep.append("")
    rep.append("## Each thread group, slow frames against the others (ms a frame)")
    rep.append("")
    fgx.table(rep, ("thread", "running, slow", "running, others", "waiting for a CPU, slow", "waiting for a CPU, others",
                    "blocked, slow", "blocked, others"),
              [(g, f"{r[0]:.1f}", f"{r[3]:.1f}", f"{r[1]:.1f}", f"{r[4]:.1f}", f"{r[2]:.1f}", f"{r[5]:.1f}")
               for g, r in sorted(rows, key=lambda x: -(x[1][0] + x[1][3]))[:16]])
    rep.append("Guest is every thread of the game summed: its running ms can pass the frame's.")
    rep.append("")
    rep.append("## Where they blocked (by the three innermost runtime functions of the last sample before)")
    rep.append("")
    keys = sorted(set(waits[True]) | set(waits[False]),
                  key=lambda k: -(waits[True][k] / max(n_slow, 1) - waits[False][k] / max(n_norm, 1)))
    fgx.table(rep, ("thread", "blocked in", "ms a slow frame", "ms a frame, others", "times a slow frame", "times a frame, others"),
              [(g, f"`{n}`", f"{waits[True][(g, n)] / 1e6 / max(n_slow, 1):.1f}", f"{waits[False][(g, n)] / 1e6 / max(n_norm, 1):.1f}",
                f"{nwaits[True][(g, n)] / max(n_slow, 1):.1f}", f"{nwaits[False][(g, n)] / max(n_norm, 1):.1f}")
               for g, n in keys if g in ran and (g in MAIN or waits[True][(g, n)] / max(n_slow, 1) > 1e6)][:24])
    rep.append("A thread that never ran in the window is left out of these tables.")
    rep.append("")
    rep.append("## What ran, by group (share of the group's samples)")
    rep.append("")
    trows = []
    for g in [x for x in MAIN if x in groups] + [x for x in groups if x not in MAIN]:
        a, b = gcat[True][g], gcat[False][g]
        ta, tb = sum(a.values()), sum(b.values())
        if not ta and not tb:
            continue
        for k in sorted(set(a) | set(b), key=lambda k: -(a[k] / max(ta, 1) - b[k] / max(tb, 1)))[:4]:
            trows.append((g, f"`{k}`", fgx.pct(a[k], ta), fgx.pct(b[k], tb)))
    fgx.table(rep, ("thread", "function (category)", "% in slow frames", "% in the others"), trows[:40])
    rep.append("## The slowest frames")
    rep.append("")
    show = [g for g in MAIN if g in groups]
    srows = []
    for i in sorted(ms, key=lambda i: -ms[i])[:12]:
        cells = []
        for g in show:
            a = acc.get((i, g), [0, 0, 0])
            top = fcat.get((i, g))
            cells.append(f"{a[0] / 1e6:.0f}/{a[1] / 1e6:.0f}/{a[2] / 1e6:.0f}" + (f" `{top.most_common(1)[0][0]}`" if top else ""))
        srows.append([f"{ends[i - 1] / 1e6:.2f}", f"{ms[i]:.1f}"] + cells)
    fgx.table(rep, ["at s", "ms"] + [f"{g}: run/CPU wait/blocked ms, ran most" for g in show], srows)
    with open(os.path.join(out, "report.md"), "w") as f:
        f.write("\n".join(rep) + "\n")
    chart(os.path.join(out, "blame.png"), d, ms, slow, med, ends, acc, show)
    print(head)
    print(source.split(". ")[0] + ".")
    print(os.path.join(out, "report.md"))


def chart(path, d, ms, slow, med, ends, acc, show):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    import chart_style as cs
    cs.setup(plt)
    idx = sorted(ms)
    x = [ends[i - 1] / 1e6 for i in idx]
    fig, axes = plt.subplots(1 + len(show), 1, figsize=(13, 2.6 + 2.0 * len(show)), sharex=True,
                             gridspec_kw={"height_ratios": [1.4] + [1] * len(show)})
    axes = list(axes) if len(show) else [axes]
    ax = axes[0]
    y = [ms[i] for i in idx]
    ax.plot(x, y, color=cs.SERIES[0], linewidth=0.7)
    sx = [ends[i - 1] / 1e6 for i in idx if i in slow]
    sy = [ms[i] for i in idx if i in slow]
    ax.scatter(sx, sy, marker="v", color=cs.SERIES[7], s=16, zorder=3, label=f"slow: {len(sx)} frames >= {SLOW * med:.1f} ms")
    ax.axhline(SLOW * med, color=cs.SERIES[7], linewidth=0.6, linestyle="--")
    ax.set_ylabel("frame ms (lower is better)")
    ax.set_title(f"{os.path.basename(os.path.dirname(os.path.abspath(d)))} {os.path.basename(os.path.abspath(d))}: "
                 f"each frame's time, the slow ones marked", loc="left", fontsize=10)
    ax.legend(loc="upper right", frameon=False)
    cs.clean(ax)
    for k, g in enumerate(show, 1):
        ax = axes[k]
        run = [acc.get((i, g), [0, 0, 0])[0] / 1e6 for i in idx]
        cpu = [acc.get((i, g), [0, 0, 0])[1] / 1e6 for i in idx]
        col = cs.SERIES[k % len(cs.SERIES)]
        ax.fill_between(x, 0, run, step="pre", color=col, linewidth=0, label="running")
        ax.fill_between(x, run, [a + b for a, b in zip(run, cpu)], step="pre", color=col, alpha=0.35, linewidth=0,
                        label="waiting for a CPU")
        ax.plot(x, y, color=cs.MUTED, linewidth=0.5, label="the frame's ms")
        ax.set_ylabel(f"{g}: ms a frame")
        ax.set_title(f"{g}{' (every game thread summed)' if g == 'guest' else ''}: ms running and waiting for a CPU in "
                     f"each frame; the rest of the frame it was blocked", loc="left", fontsize=9)
        ax.legend(loc="upper right", frameon=False, ncol=3, fontsize=8)
        cs.clean(ax)
    axes[-1].set_xlabel("the run's clock, s")
    fig.tight_layout()
    fig.savefig(path, dpi=110)


if __name__ == "__main__":
    main()
