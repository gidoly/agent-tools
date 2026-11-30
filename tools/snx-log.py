#!/usr/bin/env python3
"""snx-log.py [--from S] [--to S] LOG...: the numbers of ScarletNX game logs of an A/B comparison, a row a run, then
a row a build. A log's build is its file name's last part: ab-3-NOGEN.log is run 3 of NOGEN (PREFIX-N-LABEL.log),
another name is its own build.

Each run, from the lines that --stats=1 and --draw_timing=1 write, over the window: the median fps of the
"perf: F frames a second over T s" lines whose window ends in (FROM, TO] seconds (their T summed is the run's clock;
every other line takes the clock of the perf line before it), the frames over 50 ms from FROM ("vulkan: a N ms
frame"), the median ms a present that the renderer thread ran its records in ("... the renderer thread ran N records
a present (K KB) in X ms"), and the median ns a draw of each phase of "vulkan: draw phases on the renderer thread"
(resolve, setup to the binds, binds and record, join), the lines "resolved there" and "with the result made ahead"
apart. FATAL lines and crashes are counted. The 1-minute load average comes from LOG with .load in place of .log (the
output of uptime before the run), when it is there.

Each build: the median of its runs' medians and their spread (max - min), and the order of the runs by their number
(A B B A is the order that cancels a drift of the machine). Exit 2 on a bad argument, 1 when a log is missing or has
no perf line in the window."""
import os
import re
import statistics
import sys

PERF = re.compile(r"^perf: ([\d.]+) frames a second over ([\d.]+) s")
SLOW = re.compile(r"^vulkan: a (\d+) ms frame")
RENDERER = re.compile(r"the renderer thread ran ([\d.]+) records a present \(([\d.]+) KB\) in ([\d.]+) ms")
PHASES = re.compile(r"^vulkan: draw phases on the renderer thread over the last \d+ presents, (resolved there|with the "
                    r"result made ahead): (\d+) draws, ns a draw: resolve (\d+), setup to the binds (\d+), binds and "
                    r"record (\d+), join (\d+)")
NAME = re.compile(r"^[^-]+-(\d+)-(.+)\.log$")
LOAD = re.compile(r"load average: ([\d.]+)")
KIND = {"resolved there": "here", "with the result made ahead": "ahead"}


def fail(code, msg):
    print(f"snx-log.py: {msg}", file=sys.stderr)
    sys.exit(code)


def med(xs):
    return statistics.median(xs) if xs else None


def run(path, lo, hi):
    r = {"fps": [], "slow": [], "rec_ms": [], "here": [], "ahead": [], "fatal": 0, "load": None}
    t = 0.0
    with open(path, errors="replace") as f:
        for line in f:
            m = PERF.match(line)
            if m:
                t += float(m.group(2))
                if lo < t <= hi:
                    r["fps"].append(float(m.group(1)))
                continue
            if line.startswith("FATAL") or "*** Crash" in line:
                r["fatal"] += 1
            m = SLOW.match(line)
            if m and t >= lo and int(m.group(1)) > 50:
                r["slow"].append(int(m.group(1)))
            if not lo < t <= hi:
                continue
            m = RENDERER.search(line)
            if m:
                r["rec_ms"].append(float(m.group(3)))
            m = PHASES.match(line)
            if m:
                r[KIND[m.group(1)]].append(tuple(int(x) for x in m.group(3, 4, 5, 6)))
    load = path[:-4] + ".load" if path.endswith(".log") else None
    if load and os.path.isfile(load):
        m = LOAD.search(open(load).read())
        r["load"] = float(m.group(1)) if m else None
    return r


def phases(rows):
    """the median of each phase over the lines, as resolve/setup/binds/join ns"""
    return "/".join(f"{med([x[i] for x in rows]):.0f}" for i in range(4)) if rows else "-"


def fmt(v, spec):
    return "-" if v is None else format(v, spec)


def main():
    a = sys.argv[1:]
    lo, hi, logs = 0.0, float("inf"), []
    i = 0
    while i < len(a):
        if a[i] in ("--from", "--to"):
            if i + 1 >= len(a):
                fail(2, f"{a[i]} needs a number of seconds")
            try:
                v = float(a[i + 1])
            except ValueError:
                fail(2, f"{a[i]} {a[i + 1]} is not a number of seconds")
            if v != v or v < 0:
                fail(2, f"{a[i]} {a[i + 1]} is not a number of seconds from 0")
            lo, hi = (v, hi) if a[i] == "--from" else (lo, v)
            i += 2
        elif a[i] in ("-h", "--help"):
            print(__doc__)
            return
        elif a[i].startswith("--"):
            fail(2, f"unknown option {a[i]} (--from, --to)")
        else:
            logs.append(a[i])
            i += 1
    if not logs:
        fail(2, "no LOG given\n" + __doc__.split("\n\n")[0])
    if lo >= hi:
        fail(2, f"--from {lo:g} is not before --to {hi:g}")
    runs = []
    for p in logs:
        if not os.path.isfile(p):
            fail(1, f"{p}: no such log")
        r = run(p, lo, hi)
        if not r["fps"]:
            fail(1, f"{p}: no perf line ends in the window ({lo:g}, {hi:g}] s: was the run that long, with --stats=1?")
        m = NAME.match(os.path.basename(p))
        r["n"], r["build"] = (int(m.group(1)), m.group(2)) if m else (None, os.path.basename(p))
        r["path"] = p
        runs.append(r)
    print("run\tbuild\tload1\tfatal\tfps\tslow\tworst ms\trenderer ms\tdraws here r/s/b/j ns\tdraws ahead r/s/b/j ns")
    for r in runs:
        print(f"{os.path.basename(r['path'])}\t{r['build']}\t{fmt(r['load'], '.2f')}\t{r['fatal']}\t"
              f"{med(r['fps']):.1f}\t{len(r['slow'])}\t{max(r['slow']) if r['slow'] else '-'}\t"
              f"{fmt(med(r['rec_ms']), '.3f')}\t{phases(r['here'])}\t{phases(r['ahead'])}")
    builds = {}
    for r in runs:
        builds.setdefault(r["build"], []).append(r)
    print()
    print("build\truns\tfps median\tfps spread\trenderer ms median\trenderer ms spread")
    for b, rs in builds.items():
        fps = [med(r["fps"]) for r in rs]
        rec = [med(r["rec_ms"]) for r in rs if r["rec_ms"]]
        print(f"{b}\t{len(rs)}\t{med(fps):.1f}\t{max(fps) - min(fps):.1f}\t{fmt(med(rec), '.3f')}\t"
              f"{fmt(max(rec) - min(rec) if rec else None, '.3f')}")
    numbered = sorted((r["n"], r["build"]) for r in runs if r["n"] is not None)
    if numbered:
        letter = {}
        for _, b in numbered:
            letter.setdefault(b, chr(ord("A") + len(letter)))
        print(f"\norder: {' '.join(letter[b] for _, b in numbered)} ("
              + ", ".join(f"{v} {k}" for k, v in letter.items()) + ")")


if __name__ == "__main__":
    main()
