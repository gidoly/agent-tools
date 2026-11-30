#!/usr/bin/env python3
"""stall-sampler.py PID FRAMES OUT [--gap MS] [--every MS] [--proc DIR]: what every thread of PID is doing while the
game shows no new frame, from /proc alone (no perf, no root): each thread's state (R running or ready, S asleep, D in
the kernel waiting on a device: a disk read, a page coming in), its kernel wait channel (wchan: futex_do_wait for a
lock or a condition, __cv_wait_idle for a ZFS read, folio_wait_bit_common for a page being read...) and the major page
faults it took (a page read from the disk). FRAMES is the overlay layer's frames.txt, a line a present (game-profile.sh
writes it): when it has not grown for MS (--gap, 50) a stall is open, and every thread is read every --every ms (5)
until it grows again. A frame repeated by the runtime while the game gives none (its window refreshed after 250 ms)
ends a stall too, so a long stall shows as several of about 250 ms in a row.

Each stall is a block of OUT, written when it ends:

    stall N mono START END ms DURATION looks K
      TID NAME: STATE WCHAN x COUNT, ...; majflt +M; cpu +C ms

a thread listed when it ran (R), waited in D, or took a major fault in the stall, the busiest first; then, when PID
ends (or on SIGTERM), a line "total" a (state, wchan) over every stall and the major faults per thread name. Reads
nothing and costs nothing while frames come. Exit 2 on a bad argument; 1 when FRAMES never appears while PID lives."""
import collections
import os
import signal
import sys
import time


def args():
    a = sys.argv[1:]
    opt = {"--gap": 50.0, "--every": 5.0, "--proc": "/proc"}
    pos = []
    i = 0
    while i < len(a):
        if a[i] in opt:
            if i + 1 >= len(a):
                die(f"{a[i]} needs a value")
            v = a[i + 1]
            if a[i] != "--proc":
                try:
                    v = float(v)
                except ValueError:
                    die(f"{a[i]} {v} is not a number of milliseconds")
                if v <= 0:
                    die(f"{a[i]} {v} is not above 0")
            opt[a[i]] = v
            i += 2
        elif a[i].startswith("--"):
            die(f"unknown option {a[i]} (--gap, --every, --proc)")
        else:
            pos.append(a[i])
            i += 1
    if len(pos) != 3 or not pos[0].isdigit():
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    return int(pos[0]), pos[1], pos[2], opt["--gap"] * 1e6, opt["--every"] / 1000, opt["--proc"]


def die(msg):
    print(f"stall-sampler.py: {msg}", file=sys.stderr)
    sys.exit(2)


def read(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return None


def snap(proc, pid):
    """tid -> (name, state, wchan, majflt, cpu ticks)"""
    out = {}
    base = f"{proc}/{pid}/task"
    try:
        tids = os.listdir(base)
    except OSError:
        return None
    for t in tids:
        st = read(f"{base}/{t}/stat")
        if not st:
            continue
        name = st[st.index("(") + 1 : st.rindex(")")]
        f = st[st.rindex(")") + 2 :].split()
        w = (read(f"{base}/{t}/wchan") or "").strip() or "-"
        out[int(t)] = (name, f[0], w if f[0] in "SD" else "", int(f[9]), int(f[11]) + int(f[12]))
    return out


def main():
    pid, frames, out, gap, every, proc = args()
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    signal.signal(signal.SIGINT, lambda *_: stop.append(1))
    o = open(out, "a", buffering=1)
    alive = lambda: os.path.exists(f"{proc}/{pid}")  # noqa: E731
    while not stop and alive() and not os.path.exists(frames):
        time.sleep(0.05)
    if not os.path.exists(frames):
        if not stop:
            print(f"stall-sampler.py: {frames} never appeared while pid {pid} lived", file=sys.stderr)
            sys.exit(1)
        return
    tick = os.sysconf("SC_CLK_TCK")
    size, changed = -1, time.clock_gettime_ns(time.CLOCK_MONOTONIC)
    n = 0
    totals, faults = collections.Counter(), collections.Counter()
    stall = None  # (start, first snapshot, per-tid Counter of (state, wchan), looks)
    latest = {}  # the stall's last look: its end when the game is gone before the stall is closed

    def close(end):
        nonlocal stall
        start, first, seen, looks = stall
        last = snap(proc, pid) or latest
        rows = []
        for tid, c in seen.items():
            name = (last.get(tid) or first.get(tid) or ("?",))[0]
            mf = (last[tid][3] - first[tid][3]) if tid in last and tid in first else 0
            cpu = (last[tid][4] - first[tid][4]) * 1000 / tick if tid in last and tid in first else 0
            busy = sum(v for (s, _), v in c.items() if s in "RD")
            if not busy and not mf:
                continue
            rows.append((busy, mf, cpu, tid, name, c))
            faults[name] += mf
        rows.sort(key=lambda r: (-r[0], -r[1]))
        o.write(f"stall {n} mono {start} {end} ms {(end - start) / 1e6:.1f} looks {looks}\n")
        for busy, mf, cpu, tid, name, c in rows:
            parts = ", ".join(f"{s}{(' ' + w) if w else ''} x {v}" for (s, w), v in c.most_common())
            o.write(f"  {tid} {name}: {parts}; majflt +{mf}; cpu +{cpu:.0f} ms\n")
        stall = None

    while not stop:
        now = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        try:
            s = os.stat(frames).st_size
        except OSError:
            s = size
        if s != size:
            size, changed = s, now
            if stall:
                close(now)
        elif now - changed > gap:
            cur = snap(proc, pid)
            if cur is None:
                break
            latest = cur
            if not stall:
                n += 1
                stall = (changed, cur, collections.defaultdict(collections.Counter), 0)
            seen = stall[2]
            for tid, (name, st, w, _, _) in cur.items():
                seen[tid][(st, w)] += 1
                totals[(name if name != "guest" else "guest", st, w)] += 1
            stall = (stall[0], stall[1], seen, stall[3] + 1)
            time.sleep(every)
            continue
        if not alive():
            break
        time.sleep(0.002)
    if stall:
        close(time.clock_gettime_ns(time.CLOCK_MONOTONIC))
    for (name, st, w), v in sorted(totals.items(), key=lambda x: -x[1]):
        if st in "RD":
            o.write(f"total {name}: {st}{(' ' + w) if w else ''} x {v}\n")
    for name, v in faults.most_common():
        if v:
            o.write(f"total majflt {name} +{v}\n")
    o.write(f"stalls {n}\n")
    o.close()


if __name__ == "__main__":
    main()
