#!/usr/bin/env python3
"""Charts of a game's frame times, one series per run, so an A/B is seen whole and not as a median.

    frame-chart.py [--window START END | --frames FIRST LAST] [--run-window LABEL START END]... [--title TEXT] [--cap MS] [--limit FPS] [--csv FILE] [--color-by-arm] [--memory CSV] [--hist] --out FILE.png LABEL=RUN...

RUN is a run folder holding frames.txt or the frames.txt itself: the runtime's per-frame CSV,
"device, format, fps, frame_timing(us)", one line a frame. The figure has three parts:
  frame time over time   a panel per run, on one scale: each frame's time (ms) against the run's own clock (the sum
                         of its frame times), with the 60 and 30 fps lines; a frame over the cap is a triangle at the
                         top, and the panel's title says how many and the largest
  percentile curve       frame time (log) against percentile from p50 to p99.9 (a logit axis), where stutters show
  histogram (--hist)     each run's share of its frames in each 1 ms of frame time, from 0 to the lesser of the cap
                         and 60 ms, with the 60 and 30 fps lines: where the frames sit (held at a vsync step, or loose
                         between them); the frames past the axis are counted in the legend and on stdout
  memory (--memory CSV)  a panel per measure the CSV holds for any run, VRAM, GTT and RSS in MiB, each run's line
                         against its clock over the whole run, the window shaded; the CSV's header is
                         "run,t,vram_mib,gtt_mib,rss_mib", t in seconds of the run's clock (from its first frame,
                         negative before it), an empty cell for a value not read, each run a LABEL given
  usage (--memory CSV)   with the header "run,t,vram_mib,gtt_mib,rss_mib,cpu_pct,sys_cpu_pct,dev_busy_pct", also a
                         panel each for the CPU of the game's process (100 is one core), the CPU of the whole machine
                         and the GPU busy (amdgpu's gpu_busy_percent), in %, each saying which way is better, and
                         each run's mean of them over the window in the table and the CSV (cpu_pct, sys_cpu_pct,
                         dev_busy_pct): the samples whose time lies in --window, else in the kept frames' span
  table                  frames, seconds, mean fps, p50, p90, p99, p99.9, max, frames over 50 and 100 ms; with
                         --limit FPS (the game's own cap) also the slowest second's fps (each whole second of the
                         window from its start: the frames that start in it over their own time, 0 for a second where
                         none starts). The CSV adds over_budget, the % of frames over the cap's budget, 1000/FPS ms
                         rounded up to the tenth (33.4 at 30, 16.7 at 60): at a cap it counts the pacing's jitter too,
                         so it is kept for the record and not shown
--window START END keeps the frames whose start lies in [START, END) seconds of each run's clock, and --run-window
LABEL START END those of run LABEL alone, in place of --window (each run of an anchored row of game-ab.tsv has its
own); --frames FIRST LAST
keeps frames FIRST to LAST, both included, counted from 1 (the file's first frame line): a window marked by the
lines frames.txt had at its two ends (game-profile.sh's window.txt). --cap sets the time axis' top (default: 2.5 times the largest p99 of the runs, at least 50 ms). The table also goes to stdout, and to
FILE as CSV with --csv. --color-by-arm colours each run by its LABEL's part before its last "-" (base-1 and base-2 one
colour, new-1 another: an A/B of many rounds reads by arm), so the palette's 8 colours bound the arms, not the runs.
Percentiles are linear between ranks (numpy's default). A line that is not a frame, a
missing frames.txt, an empty window or frames past a run's end are errors that name the file, the line or the window.
read_frames(), select() and stats() are what tools/game-ab-report.py's charts and tools/perf-history.py count with:
one count of a run's numbers. Gate test: tools/test-frame-chart.sh.
"""
import argparse
import csv
import math
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # chart_style beside it, under python3 -I too
from chart_style import GRID, INK, MUTED, SERIES, SURFACE, clean, setup  # noqa: E402
HEADER = ['device', 'format', 'fps', 'frame_timing(us)']
MEM_HEADER = ['run', 't', 'vram_mib', 'gtt_mib', 'rss_mib']
USE_COLS = ['cpu_pct', 'sys_cpu_pct', 'dev_busy_pct']
FULL_HEADER = MEM_HEADER + USE_COLS  # a --memory CSV with the usage too; MEM_HEADER alone is still read
MEM_NAMES = {'vram_mib': 'VRAM, the game\'s video memory', 'gtt_mib': 'GTT, the system memory the GPU maps for the game',
             'rss_mib': 'RSS, the system memory of the game\'s process'}
# a usage panel: (its title, its axis, which way is better and why, its column in the table)
USE_NAMES = {'cpu_pct': ('CPU of the game\'s process, 100 is one core busy', '% of a core',
                         'lower is better at the same frames', 'CPU game %'),
             'sys_cpu_pct': ('CPU of the whole machine, all its cores', '% of all cores',
                             'lower is better: less load beside the game', 'CPU machine %'),
             'dev_busy_pct': ('GPU busy, the whole GPU (amdgpu gpu_busy_percent)', '% of the time',
                              'higher is better: the GPU kept fed', 'GPU busy %')}
PCTS = [50, 90, 99, 99.9]


def fail(msg):
    print('frame-chart: ' + msg, file=sys.stderr)
    sys.exit(2)


class FrameError(Exception):
    """a run that cannot be read or counted, with the file, the line or the window in its text"""


def read_frames(path):
    """(the frames.txt read, frame times in ms in order) of a run folder or a frames.txt"""
    if os.path.isdir(path):
        path = os.path.join(path, 'frames.txt')
    if not os.path.isfile(path):
        raise FrameError('%s: no such file (a run folder needs frames.txt)' % path)
    out = []
    with open(path) as f:
        for n, line in enumerate(f, 1):
            cells = [c.strip() for c in line.split(',')]
            if n == 1:
                if cells != HEADER:
                    raise FrameError('%s line 1 is "%s", not the header "%s"' % (path, line.strip(), ', '.join(HEADER)))
                continue
            if line.strip() == '':
                continue
            try:
                us = int(cells[3])
                if len(cells) != 4 or us <= 0:
                    raise ValueError
            except (ValueError, IndexError):
                raise FrameError('%s line %d is not a frame (4 fields, a positive frame_timing in us): "%s"' % (path, n, line.strip()))
            out.append(us / 1000.0)
    if not out:
        raise FrameError('%s holds no frames' % path)
    return path, np.array(out)


def select(path, ms, window=None, frames=None):
    """(each kept frame's start in s of the run's clock, its time in ms, the seconds the window spans or None): the
    frames that start in window [START, END) of the run's clock, or frames FIRST to LAST counted from 1, or all"""
    t = np.concatenate(([0.0], np.cumsum(ms)[:-1])) / 1000.0  # each frame's start, s
    span = None
    if window:
        keep = (t >= window[0]) & (t < window[1])
        if not keep.any():
            raise FrameError('%s: no frame starts in the window %g-%g s (the run lasts %.1f s)' % (path, window[0], window[1], ms.sum() / 1000.0))
        t, ms = t[keep], ms[keep]
        span = (window[0], min(window[1], t[-1] + ms[-1] / 1000.0))
    if frames:
        if frames[1] > len(ms):
            raise FrameError('%s: --frames %d %d asks past its last frame, %d' % (path, frames[0], frames[1], len(ms)))
        t, ms = t[frames[0] - 1:frames[1]], ms[frames[0] - 1:frames[1]]
    return t, ms, span


def read_memory(path, labels):
    """({label: {'t': array, 'vram_mib': array, ...}}, the measures some run has a value of, in the header's order) of
    a --memory CSV, MEM_HEADER or FULL_HEADER; NaN where a cell is empty. A run that is no LABEL, another header or a
    cell that is no number is a FrameError naming it"""
    if not os.path.isfile(path):
        raise FrameError('--memory %s: no such file' % path)
    rows, header = {}, MEM_HEADER
    with open(path) as f:
        for n, line in enumerate(f, 1):
            cells = [c.strip() for c in line.rstrip('\n').split(',')]
            if n == 1:
                if cells not in (MEM_HEADER, FULL_HEADER):
                    raise FrameError('%s line 1 is "%s", not the header "%s" nor "%s"' % (
                        path, line.strip(), ','.join(MEM_HEADER), ','.join(FULL_HEADER)))
                header = cells
                continue
            if line.strip() == '':
                continue
            if len(cells) != len(header):
                raise FrameError('%s line %d has %d cells, not %d: "%s"' % (path, n, len(cells), len(header), line.strip()))
            if cells[0] not in labels:
                raise FrameError('%s line %d is of run "%s", which is none of the runs given (%s)' % (
                    path, n, cells[0], ', '.join(labels)))
            if not cells[1]:
                raise FrameError('%s line %d has no time: "%s"' % (path, n, line.strip()))
            try:
                vals = [float(cells[1])] + [float(c) if c else float('nan') for c in cells[2:]]
            except ValueError:
                raise FrameError('%s line %d holds a cell that is no number: "%s"' % (path, n, line.strip()))
            if any(v in (float('inf'), float('-inf')) or (i == 0 and v != v) for i, v in enumerate(vals)):
                raise FrameError('%s line %d holds a cell that is no finite number: "%s"' % (path, n, line.strip()))
            rows.setdefault(cells[0], []).append(vals)
    out = {}
    for label, vals in rows.items():
        a = np.array(sorted(vals))
        out[label] = {k: a[:, i] for i, k in enumerate(header[1:])}
    present = [k for k in header[2:] if any((~np.isnan(s[k])).any() for s in out.values())]
    return out, present


def use_means(mem, label, cols, span):
    """{col: the mean of a run's samples whose time lies in span [start, end), NaN when none has a value there}"""
    s = mem.get(label)
    out = {}
    for k in cols:
        if s is None:
            out[k] = float('nan')
            continue
        v = s[k][(s['t'] >= span[0]) & (s['t'] < span[1]) & ~np.isnan(s[k])]
        out[k] = float(v.mean()) if len(v) else float('nan')
    return out


def budget_ms(limit):
    """a frame's time at the cap, rounded up to the tenth of a ms: a frame on its slot is not over it"""
    return math.ceil(10000.0 / limit) / 10.0


def per_second(t, ms, span):
    """the fps of each whole second from span's start to its end: the frames that start in it over their own time, 0
    for a second where none starts (a longer frame covers it)"""
    start, end = span
    n = int(math.floor(end - start + 1e-9))
    k = np.floor(t - start + 1e-9).astype(int)
    inside = (k >= 0) & (k < n)
    count = np.bincount(k[inside], minlength=n)
    secs = np.bincount(k[inside], weights=ms[inside], minlength=n) / 1000.0
    return [c / s if c else 0.0 for c, s in zip(count, secs)]


def stats(t, ms, span=None, limit=None):
    """a run's numbers over the frames kept: frames, seconds, mean fps, the percentiles, max, frames over 50 and 100
    ms; with limit (the game's cap, fps) the slowest whole second's fps and the % of frames over the cap's budget"""
    secs = ms.sum() / 1000.0
    row = {'frames': len(ms), 'seconds': secs, 'fps': len(ms) / secs if secs else 0.0}
    for p in PCTS:
        row['p%g' % p] = float(np.percentile(ms, p))
    row['max'] = float(ms.max())
    row['over50'] = int((ms > 50).sum())
    row['over100'] = int((ms > 100).sum())
    if limit:
        fps = per_second(t, ms, span or (t[0], t[-1] + ms[-1] / 1000.0))
        row['worst1s'] = min(fps) if fps else float('nan')
        row['over_budget'] = float((ms > budget_ms(limit)).sum()) * 100.0 / len(ms)
    return row


COLS = ['frames', 'seconds', 'fps'] + ['p%g' % p for p in PCTS] + ['max', 'over50', 'over100']
HEADS = ['frames', 's', 'fps'] + ['p%g ms' % p for p in PCTS] + ['max ms', '>50 ms', '>100 ms']
CAP_COLS, CAP_HEADS = ['worst1s'], ['worst 1 s fps']  # shown with --limit; the CSV adds over_budget
# which way is better, for the table's last row: more frames and fps in the same seconds, shorter frames, fewer slow ones
BETTER = {'frames': 'higher', 'fps': 'higher', 'worst1s': 'higher', 'max': 'lower', 'over50': 'lower', 'over100': 'lower',
          **{'p%g' % p: 'lower' for p in PCTS}, **{k: v[2].split()[0] for k, v in USE_NAMES.items()}}


def cell(k, v):
    if v != v:  # nan: a window under one second has no whole second
        return '-'
    return '%d' % v if k in ('frames', 'over50', 'over100') else '%.1f' % v


def main():
    ap = argparse.ArgumentParser(add_help=True, description=__doc__.split('\n')[0])
    ap.add_argument('--window', nargs=2, type=float, metavar=('START', 'END'))
    ap.add_argument('--frames', nargs=2, type=int, metavar=('FIRST', 'LAST'))
    ap.add_argument('--run-window', nargs=3, action='append', default=[], metavar=('LABEL', 'START', 'END'))
    ap.add_argument('--title', default='')
    ap.add_argument('--cap', type=float)
    ap.add_argument('--limit', type=float)
    ap.add_argument('--csv')
    ap.add_argument('--out', required=True)
    ap.add_argument('--color-by-arm', action='store_true')
    ap.add_argument('--memory', metavar='CSV')
    ap.add_argument('--hist', action='store_true')
    ap.add_argument('runs', nargs='+', metavar='LABEL=RUN')
    a = ap.parse_args()
    arms = []
    for arg in a.runs:
        arm = arg.partition('=')[0].rpartition('-')[0] or arg.partition('=')[0]
        if arm not in arms:
            arms.append(arm)
    if a.color_by_arm and len(arms) > len(SERIES):
        fail('%d arms given (%s); a chart holds at most %d' % (len(arms), ', '.join(arms), len(SERIES)))
    if not a.color_by_arm and len(a.runs) > len(SERIES):
        fail('%d runs given; a chart holds at most %d (make two charts, or --color-by-arm)' % (len(a.runs), len(SERIES)))
    if a.window and not a.window[0] < a.window[1]:
        fail('--window %g %g: START must be below END' % tuple(a.window))
    if a.window and a.frames:
        fail('--window %g %g and --frames %d %d: give one window' % (tuple(a.window) + tuple(a.frames)))
    if a.frames and not 1 <= a.frames[0] <= a.frames[1]:
        fail('--frames %d %d: FIRST from 1 and LAST from FIRST on' % tuple(a.frames))
    labels = [arg.partition('=')[0] for arg in a.runs]
    own = {}
    for label, start, end in a.run_window:
        try:
            w = (float(start), float(end))
        except ValueError:
            fail('--run-window %s %s %s: START and END are not seconds' % (label, start, end))
        if label not in labels:
            fail('--run-window %s %s %s: no run is called %s (%s)' % (label, start, end, label, ', '.join(labels)))
        if not w[0] < w[1]:
            fail('--run-window %s %g %g: START must be below END' % (label, w[0], w[1]))
        if a.frames:
            fail('--run-window %s %g %g and --frames %d %d: give one kind of window' % ((label,) + w + tuple(a.frames)))
        own[label] = w
    if a.cap is not None and a.cap <= 0:
        fail('--cap %g is not a positive time in ms' % a.cap)
    if a.limit is not None and a.limit <= 0:
        fail('--limit %g is not a positive frame rate (the game\'s cap, fps)' % a.limit)
    if not a.out.endswith('.png'):
        fail('--out %s: the chart is written as PNG, name it .png' % a.out)

    runs = []
    for arg in a.runs:
        label, sep, path = arg.partition('=')
        if not sep or not label or not path:
            fail('"%s" is not LABEL=RUN' % arg)
        try:
            path, ms = read_frames(path)
            t, ms, span = select(path, ms, own.get(label, a.window), a.frames)
        except FrameError as e:
            fail(str(e))
        runs.append((label, t, ms, stats(t, ms, span, a.limit)))
    color = [SERIES[arms.index(label.rpartition('-')[0] or label)] if a.color_by_arm else SERIES[i]
             for i, (label, _, _, _) in enumerate(runs)]
    mem, mem_cols, use_cols = {}, [], []
    if a.memory:
        try:
            mem, present = read_memory(a.memory, [r[0] for r in runs])
        except FrameError as e:
            fail(str(e))
        mem_cols = [k for k in present if k in MEM_NAMES]
        use_cols = [k for k in present if k in USE_NAMES]
        lack = [r[0] for r in runs if r[0] not in mem]
        print('memory: %s panels from %s%s' % (', '.join(k.split('_')[0].upper() for k in mem_cols) or 'no', a.memory,
                                               '; no samples of %s' % ', '.join(lack) if lack else ''))
        if use_cols:
            print('usage: %s panels from %s' % (', '.join(USE_NAMES[k][3][:-2] for k in use_cols), a.memory))
        for label, t, ms, row in runs:
            # the window's samples: --window's own, else the kept frames' span on the run's clock
            row.update(use_means(mem, label, use_cols, own.get(label, a.window) or (t[0], t[-1] + ms[-1] / 1000.0)))

    cols, heads = (COLS + CAP_COLS, HEADS + CAP_HEADS) if a.limit else (COLS, HEADS)
    cols, heads = cols + use_cols, heads + [USE_NAMES[k][3] for k in use_cols]
    csv_cols = cols + ['over_budget'] if a.limit else cols
    widths = [max(len(h), 5) for h in heads]
    lw = max(len('run'), max(len(r[0]) for r in runs))
    print('%-*s  %s' % (lw, 'run', '  '.join(h.rjust(w) for h, w in zip(heads, widths))))
    for label, _, _, row in runs:
        print('%-*s  %s' % (lw, label, '  '.join(cell(k, row[k]).rjust(w) for k, w in zip(cols, widths))))
    if a.csv:
        with open(a.csv, 'w', newline='') as f:
            w = csv.writer(f, lineterminator='\n')
            w.writerow(['run'] + csv_cols)
            for label, _, _, row in runs:
                w.writerow([label] + [cell(k, row[k]) for k in csv_cols])

    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt
    import matplotlib.ticker  # noqa: F401 (the percentile axis' formatter)

    cap = a.cap if a.cap is not None else max(50.0, 2.5 * max(r[3]['p99'] for r in runs))
    setup(plt)
    n = len(runs)
    m = len(mem_cols) + len(use_cols)
    h = 1 if a.hist else 0
    fig = plt.figure(figsize=(11, 2.0 + 1.55 * n + 3.0 + 2.8 * h + 2.4 * m + 0.3 * n), dpi=110)
    gs = fig.add_gridspec(n + 2 + h + m, 1, height_ratios=[1.55] * n + [3.0] + [2.8] * h + [2.4] * m + [0.35 + 0.3 * n],
                          hspace=0.55, top=0.95)
    tops = [fig.add_subplot(gs[i]) for i in range(n)]
    for ax in tops[1:]:
        ax.sharex(tops[0])
        ax.sharey(tops[0])
    ax2, ax3 = fig.add_subplot(gs[n]), fig.add_subplot(gs[n + 1 + h + m])
    axh = fig.add_subplot(gs[n + 1]) if h else None
    mems = [fig.add_subplot(gs[n + 1 + h + j]) for j in range(m)]
    for ax in mems[1:]:
        ax.sharex(mems[0])
    for ax in tops + [ax2] + mems + ([axh] if axh else []):
        clean(ax)

    tmax = max(r[1][-1] + r[2][-1] / 1000.0 for r in runs)
    for i, (label, t, ms, row) in enumerate(runs):
        ax, c = tops[i], color[i]
        ax.plot(t, np.minimum(ms, cap), color=c, linewidth=0.8)
        hi = ms > cap
        if hi.any():
            ax.scatter(t[hi], np.full(hi.sum(), cap), marker='^', s=30, color=c, edgecolors=SURFACE, linewidths=1.2,
                       zorder=3, clip_on=False)
        for ref, txt in ((1000 / 60, '60 fps'), (1000 / 30, '30 fps')):
            if ref < cap:
                ax.axhline(ref, color=MUTED, linewidth=0.7, linestyle=(0, (4, 3)))
                if i == 0:
                    ax.text(tmax, ref, ' ' + txt, va='center', ha='left', color=MUTED, fontsize=7.5)
        ax.set_ylim(0, cap)
        ax.set_xlim(t[0] if a.window or a.frames or own else 0, t[-1] + ms[-1] / 1000.0 if label in own else tmax)
        note = '%s   p50 %.1f ms, p99 %.1f ms' % (label, row['p50'], row['p99'])
        if hi.any():
            note += '   %d over %.0f ms (max %.0f), triangles at the top' % (hi.sum(), cap, ms.max())
        ax.set_title(note, loc='left', color=c, fontsize=9, fontweight='bold')
        ax.set_ylabel('ms (lower is better)')
        if i < n - 1:
            ax.tick_params(labelbottom=False)
    tops[-1].set_xlabel('time in the run (s)')
    fig.suptitle('Frame time' + (' - ' + a.title if a.title else ''), x=0.01, ha='left', color=INK, fontsize=12)

    lo, hi_p = 0.5, 0.999
    for i, (label, t, ms, row) in enumerate(runs):
        q = np.linspace(lo, hi_p, 400)
        ax2.plot(q, np.percentile(ms, q * 100), color=color[i], linewidth=2, label=label)
    ax2.set_xscale('logit')
    ticks = [0.5, 0.75, 0.9, 0.95, 0.99, 0.995, 0.999]
    ax2.set_xticks(ticks)
    ax2.set_xticklabels(['p%g' % (x * 100) for x in ticks])
    ax2.minorticks_off()
    ax2.set_xlim(lo, hi_p)
    ax2.set_yscale('log')
    yt = [y for y in (10, 16.7, 33.3, 50, 100, 200, 500, 1000, 2000, 5000) if y <= max(r[3]['p99.9'] for r in runs) * 1.5]
    ax2.set_yticks(yt)
    ax2.set_yticklabels(['%g' % y for y in yt])
    ax2.yaxis.set_minor_formatter(matplotlib.ticker.NullFormatter())
    ax2.set_ylabel('frame time (ms, log)')
    ax2.set_title('Percentiles: how slow the slowest frames are (lower is better)', loc='left', color=INK, fontsize=11)
    ax2.legend(loc='upper left', frameon=False, ncol=min(4, n))

    if axh:
        top = max(20.0, min(cap, 60.0))
        edges = np.arange(0.0, math.floor(top) + 1.0, 1.0)
        for i, (label, t, ms, row) in enumerate(runs):
            share = 100.0 * np.histogram(ms, bins=edges)[0] / len(ms)
            past = int((ms >= edges[-1]).sum())
            axh.step(edges[:-1], share, where='post', color=color[i], linewidth=1.6,
                     label='%s (%d frames past %g ms)' % (label, past, edges[-1]) if past else label)
            print('histogram %s: %d of %d frames past %g ms, not drawn' % (label, past, len(ms), edges[-1]))
        for ref, txt in ((1000 / 60, '60 fps'), (1000 / 30, '30 fps')):
            if ref < edges[-1]:
                axh.axvline(ref, color=MUTED, linewidth=0.7, linestyle=(0, (4, 3)))
                axh.text(ref, 1.0, ' ' + txt, transform=axh.get_xaxis_transform(), va='top', color=MUTED, fontsize=7.5)
        axh.set_xlim(0, edges[-1])
        axh.set_ylim(bottom=0)
        axh.set_xlabel('frame time (ms, lower is better)')
        axh.set_ylabel('% of the frames')
        axh.set_title('Histogram: the share of each run\'s frames in each 1 ms of frame time (more to the left is better)',
                      loc='left', color=INK, fontsize=11)
        axh.legend(loc='upper right', frameon=False, ncol=1, fontsize=8)

    lack = [r[0] for r in runs if r[0] not in mem]
    for j, k in enumerate(mem_cols + use_cols):
        ax = mems[j]
        for i, (label, _, _, _) in enumerate(runs):
            if label in mem:
                ok = ~np.isnan(mem[label][k])
                ax.plot(mem[label]['t'][ok], mem[label][k][ok], color=color[i], linewidth=1.3, label=label)
        for w in sorted(set(own.values()) | ({tuple(a.window)} if a.window else set())):
            ax.axvspan(w[0], w[1], color=GRID, alpha=0.45 if not own else 0.25, zorder=0, linewidth=0)
        shaded = '; the window shaded' if a.window and not own else '; each run\'s window shaded' if own else ''
        noline = '; no line for ' + ', '.join(lack) if lack else ''
        if k in MEM_NAMES:
            ax.set_ylim(bottom=0)
            ax.set_ylabel('MiB (lower is better)')
            ax.set_title('%s, across each run in MiB (lower is better)%s%s' % (MEM_NAMES[k], shaded, noline),
                         loc='left', color=INK, fontsize=10)
        else:
            title, unit, better, _ = USE_NAMES[k]
            if k == 'cpu_pct':
                ax.set_ylim(bottom=0)
            else:  # a share of the whole machine or GPU: 100 is all of it
                top = max([100.0] + [float(np.nanmax(mem[r][k])) for r in mem if (~np.isnan(mem[r][k])).any()])
                ax.set_ylim(0, top)
            ax.set_ylabel(unit)
            ax.set_title('%s, across each run in %s (%s)%s%s' % (title, unit, better, shaded, noline),
                         loc='left', color=INK, fontsize=10)
        if j == 0:
            ax.legend(loc='upper left', frameon=False, ncol=min(4, n), fontsize=8)
        if j < m - 1:
            ax.tick_params(labelbottom=False)
    if mems:
        mems[-1].set_xlabel('time in the run (s), from its first frame')

    ax3.axis('off')
    # DraVee, 2026-11-18: "preciso de legenda se maior ou menor e melhor": a last row says it for each column
    better = ['better'] + [BETTER.get(k, '') for k in cols]
    tab = ax3.table(cellText=[[label] + [cell(k, row[k]) for k in cols] for label, _, _, row in runs] + [better],
                    colLabels=['run'] + heads, loc='center', cellLoc='right', colLoc='right')
    tab.auto_set_font_size(False)
    tab.set_fontsize(8.5)
    tab.auto_set_column_width(list(range(len(heads) + 1)))  # a header wider than its column ran into the next one
    for (r, cidx), c in tab.get_celld().items():
        c.set_edgecolor(GRID)
        c.set_facecolor(SURFACE)
        if r == n + 1:
            c.get_text().set_color(MUTED)
            c.get_text().set_fontstyle('italic')
        elif r > 0 and cidx == 0:
            c.get_text().set_color(color[r - 1])
            c.get_text().set_fontweight('bold')
    if a.window:
        fig.text(0.01, 0.005, 'window %g-%g s of each run' % tuple(a.window), color=MUTED, fontsize=8)
    if a.frames:
        fig.text(0.01, 0.005, 'window: frames %d-%d of each run' % tuple(a.frames), color=MUTED, fontsize=8)
    if own:
        fig.text(0.01, 0.005, 'each run\'s own window: ' + ', '.join('%s %.1f-%.1f s' % (k, w[0], w[1]) for k, w in own.items()),
                 color=MUTED, fontsize=8)
    if a.limit:
        fig.text(0.99, 0.005, 'cap %g fps' % a.limit, color=MUTED, fontsize=8, ha='right')
    fig.savefig(a.out, facecolor=SURFACE, bbox_inches='tight')
    print('chart: %s' % a.out)


if __name__ == '__main__':
    main()
