#!/usr/bin/env python3
"""frame-stamps.py FILE OUT [--pid PID]: when each write to FILE landed, on CLOCK_MONOTONIC, the clock perf's
-k CLOCK_MONOTONIC samples carry, so the frame times Mesa's overlay layer writes (one line a present, durations only)
can be placed among perf's samples and switch events (tools/frame-blame.py).

The layer writes FILE through stdio, a block at a time: each block lands inside the vkQueuePresentKHR of the frame
whose line did not fit in it, the frame after the last whole line the file then holds. So each write is an anchor: at
its time the run had made that many presents. FILE is looked at every millisecond (its size), and need not exist yet;
inotify is not used: its 128 instances a user are most taken on this machine. Each write is one line of OUT,
flushed at once:

    MONO_NS SIZE LINES MTIME_MONO_NS

MONO_NS the CLOCK_MONOTONIC nanoseconds when the new size was seen (a millisecond late at most, past a busy CPU's
delay), SIZE the file's bytes then, LINES the newlines in them (the layer's header line among them), MTIME_MONO_NS
the file's modification time moved to CLOCK_MONOTONIC (the kernel stamps it from a coarse clock, up to a tick
early), so how late a look came can be checked. Runs until SIGTERM or SIGINT, or until the process --pid names has
ended. Exit 2 on a bad argument.

frame-stamps.py wait FILE OUT SECONDS --pid PID: waits until the run's clock (the sum of its frame times from its
first frame, game-ab.sh's) reaches SECONDS, as FILE and the OUT a running frame-stamps.py writes place it on
CLOCK_MONOTONIC, then prints "clock SECONDS mono NS" (NS the CLOCK_MONOTONIC nanoseconds then) and ends 0. Ends 1,
saying why, when PID ends first."""
import os
import signal
import sys
import time


def frame_us(path, n):
    """The durations of FILE's first n frame lines, in microseconds (the layer's fourth column), the header skipped."""
    out = []
    with open(path, errors="replace") as f:
        f.readline()
        for line in f:
            if len(out) == n or not line.endswith("\n"):
                break
            out.append(int(line.split(",")[3]))
    return out


def origin(frames, stamps):
    """CLOCK_MONOTONIC ns of the run clock's zero, from the writes OUT holds, or None before the first: a write seen at
    T with L newlines landed in the present of frame L (the header is one of them), so frame L ended at T. While frame
    L's own line is not whole yet its time is not counted, and that write puts the zero a frame late; the earliest
    zero of all the writes is taken, as each is seen a little after it landed."""
    try:
        recs = [tuple(int(x) for x in line.split()[:3]) for line in open(stamps) if line.strip()]
    except FileNotFoundError:
        return None
    recs = [r for r in recs if r[2] >= 2]
    if not recs:
        return None
    sums = [0]
    for us in frame_us(frames, max(r[2] for r in recs)):
        sums.append(sums[-1] + us)
    return min(t - sums[min(lines, len(sums) - 1)] * 1000 for t, size, lines in recs)


def wait(a):
    if len(a) != 5 or a[3] != "--pid" or not a[4].isdigit():
        print("frame-stamps.py: wait FILE OUT SECONDS --pid PID", file=sys.stderr)
        sys.exit(2)
    frames, stamps, secs, pid = a[0], a[1], a[2], int(a[4])
    try:
        want = float(secs)
    except ValueError:
        print(f"frame-stamps.py: SECONDS={secs} is not a number", file=sys.stderr)
        sys.exit(2)
    seen, o = -1, None
    while True:
        try:
            size = os.stat(stamps).st_size
        except FileNotFoundError:
            size = -1
        if size != seen:  # a new write: the zero again (the files are read only then, not each look)
            seen, o = size, origin(frames, stamps)
        now = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        if o is not None and now >= o + want * 1e9:
            print(f"clock {secs} mono {now}")
            return
        if not os.path.exists(f"/proc/{pid}"):
            n = len(frame_us(frames, 1 << 30)) if os.path.exists(frames) else 0
            print(f"pid {pid} ended before the run's clock reached {secs} s: {n} frames in {frames}, "
                  f"{'no write placed yet' if o is None else 'the clock at %.1f s' % ((now - o) / 1e9)}", file=sys.stderr)
            sys.exit(1)
        time.sleep(0.05 if o is None else min(0.05, max(0.001, (o + want * 1e9 - now) / 1e9)))


def main():
    a = sys.argv[1:]
    if a and a[0] == "wait":
        wait(a[1:])
        return
    pid = None
    if len(a) == 4 and a[2] == "--pid":
        if not a[3].isdigit():
            print(f"frame-stamps.py: --pid {a[3]} is not a process number", file=sys.stderr)
            sys.exit(2)
        pid = int(a[3])
        a = a[:2]
    if len(a) != 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    path, out = a
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    signal.signal(signal.SIGINT, lambda *_: stop.append(1))
    o = open(out, "a", buffering=1)
    seen, lines, last, n = 0, 0, -1, 0

    def look():
        nonlocal seen, lines, last
        try:
            st = os.stat(path)
        except FileNotFoundError:
            return
        if st.st_size == last:
            return
        now = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        real = time.clock_gettime_ns(time.CLOCK_REALTIME)
        with open(path, "rb") as f:
            f.seek(seen)
            more = f.read()
        seen += len(more)
        lines += more.count(b"\n")
        last = seen
        o.write(f"{now} {seen} {lines} {st.st_mtime_ns - (real - now)}\n")

    while not stop:
        look()
        n += 1
        if pid is not None and n % 1000 == 0 and not os.path.exists(f"/proc/{pid}"):
            break
        time.sleep(0.001)
    look()
    o.close()


if __name__ == "__main__":
    main()
