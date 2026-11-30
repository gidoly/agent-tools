# The tools

Each tool's entry: its arguments, what it refuses, and its gate test. `--help` on each says the rest.

## Code checks

These read a ScarletNX tree (a checkout, or a revision of it) and run no build.

- `tools/check-messages.py [--rev REV] [--rule vague|no-subject|long] REPO` lists the messages (logs, errors, the CLI's
  and the UI's text) that hide a value ("left as it was", "ignored": exit 1), name nothing, or run long; `--all` lists
  every message. Gate test `tools/test-check-messages.sh`.
- `tools/check-set-globals.py --base REV WORKTREE | FILE.c...` lists the file-scope `static` variables of the .c files
  a worktree changed (or of the files named) that are written and never read: the CI's clang stops every job on one
  (`-Werror,-Wunused-but-set-global`), and a local clang without that warning lets it through. A variable read only
  inside a platform's `#if` and set outside it is named too, with that block. It reads the text, so each line is a
  candidate to read; exit 1 when there is one. Gate test `tools/test-check-set-globals.sh`.
- `tools/check-silent.py [--rev REV] [--rule R] [--area A] [--count] [--strict] REPO` lists where the code goes on in
  silence after something did not hold: a failed call's answer dropped, a `switch` default that takes an unknown value
  as another with no message, a setting's value clamped with no message. Each finding is a place to read, not a
  verdict; the ones judged right go in an exceptions file (`--except`). Gate test `tools/test-check-silent.sh`.
- `tools/doc-index.py [--check] FILE...` puts an `## Index` of a doc's sections under its title (GitHub's anchors; a
  second run changes nothing). Gate test `tools/test-doc-index.sh`.
- `tools/qualify-includes.py [--check] [--build TREE] REPO` rewrites every local `#include` of src/, tests/ and tools/ to
  its path from src/; a name two headers share is taken from TREE's ninja dependencies, else refused. Rerun it after
  rebasing a branch over the include cleanup. Gate test `tools/test-qualify-includes.sh`.

## Git and GitHub

- `tools/patch-dates.py BASE BRANCH...` puts back each commit's last-change date after a rebase (a clean rebase keeps the
  old committer date, a resolved conflict or an amend is a change); `--from OLD` gives someone else's rebased commits
  their original committer and message back, and `--rebased-by "NAME <ADDRESS>"` adds that trailer to the commits whose
  change differs. Gate test `tools/test-patch-dates.sh`.
- `tools/triage.py PLAN` puts triage labels and issue types on existing issues and pull requests (`NUMBER | TYPE or - |
  LABELS` a line), only adding, never twice (`--dry-run`). Gate test `tools/test-triage.sh`.
- `tools/gh-activity.py [--org ORG] [--days N] [--apply DIR | --restore FILE]` lists who in a GitHub org went quiet (no
  commit, issue or pull request in N days, 30 by default), with each one's top permission; `--apply` takes a quiet
  member's or outside collaborator's write back to read and puts them in the team "inactive", owners never (their
  verdict says it is the owner's call), saving what they had for `--restore`. Gate test `tools/test-gh-activity.sh`.

## The machine

- `tools/lock.sh build|measure|gpu|gpu-shared|gpu-measure CMD...` runs CMD under the machine's locks, so builds, timed
  runs and GPU runs share one machine without landing in each other's numbers: builds share a lane (at most
  `LOCK_BUILD_SLOTS` at once, at nice 19 whatever the caller's), a measurement takes the CPUs exclusive (with the CPUs
  split, its own CPUs: `LOCK_MEASURE_CPUS` and `LOCK_BUILD_CPUS`, else from the topology), drains the builds' lane and
  then waits for the load to fall `LOCK_LOAD_WAIT` minutes at most (2 by default) before it gives the locks back and asks
  again, a game takes the GPU exclusive, and tests that
  time nothing share the GPU (`gpu-shared`). `LOCK_PRIORITY` (urgent, high, medium, low) orders who waits;
  `lock.sh status`, `line` and `watch` show who holds and waits. The locks are flock on files under `CLAUDE_LOCK_DIR`
  (`~/.local/state/claude-locks` by default), keyed by the superblock's device as /proc/locks names it (findmnt, from
  util-linux): a run that dies lets go of them as its descriptors close, and TERM, INT and HUP to lock.sh go on to the
  command. No build starts
  while a GPU run labelled `$LOCK_WATCHED...` ("a person watches" by default) holds or waits. Gate test
  `tools/test-lock.sh` (about 13 s, private lock folders).
- `tools/presence.sh status | set present|away [HOURS] | clear` says whether someone is at this machine: `present`,
  `away` or `unknown`, then one line of evidence each with its value, then what follows (`display:` the person's display
  while they are here, else `xvfb`; `long suites:` yes or no). It reads, without root and each under a timeout, the
  desktop session's idle time (input in the last 5 min is present, none for 20 min is away; a Wayland session such as
  KWin's does not give it, and the line says "not available"), its lock and type (`loginctl`), the monitor and outputs
  (`xset` and `xrandr`, or in a Wayland session the DRM connectors in `/sys/class/drm`), and the games and emulators
  running on the person's display; an agent's own app on that display is set apart, since an SDL app resets the idle
  clock every 30 s. The person's word (`set present|away`, for HOURS, by default 2 for present and 12 for away) wins
  over the signals until it ends; it lives in `PRESENCE_STATE_DIR/state` (`~/.local/state/presence` by default). Gate
  test `tools/test-presence.sh` (a fake /proc, /sys and clock: `PRESENCE_PROC`, `PRESENCE_SYS`, `PRESENCE_NOW`).

## Profiling charts

Where a game's CPU time goes, frame by frame, from a profiled run. Take these as a baseline to start from, not as a
rule: pick the threads, the slice of time and the sampling rate that fit the question you have, read each chart with
the table it writes beside it, and when a tool gets in the way, change it (a pull request with its test).

A profiled run is the folder ScarletNX's `game-profile.sh` makes (`route ... perf`, then `analyze`): perf's samples
with DWARF stacks and its switch events on CLOCK_MONOTONIC, the overlay layer's frame times, and what the tools below
derive from them. `game-profile.sh` comes here with the measurement tools; until then each tool's `--help` lists the
files it reads.

### A ScarletNX run folder

The folder `tools/snx-profile-run.sh` writes, for runs with no overlay layer (our A/B runs of the renderer). The
tools read it as they read a run of `game-profile.sh`, and name the frame source they used.

| File | What it holds |
| --- | --- |
| `perf.data` | `perf record -k CLOCK_MONOTONIC --switch-events --call-graph dwarf,16384 -e cycles:u -F HZ -- CMD`, from the game's start (not `-p`, which can lose the mappings of a large process) |
| `game.log` | the game's stdout and stderr: the runtime's log, with `--stats=1` its `perf:` line every 5 s, with `--draw_timing=1` the draw phases |
| `log-stamps.txt` | `frame-stamps.py` on `game.log`: when each write landed on CLOCK_MONOTONIC, which places each `perf:` line on perf's clock |
| `frames.txt`, `flushes.txt`, `window.txt` | optional: the overlay layer's frames, stamped. With them the frames come from the overlay; without them from the `perf:` lines (`runlog.py`), each 5 s window cut in equal frames, so a slow frame shows only as a slow window. `window.txt` is optional with the game log (every frame without it) |
| `prog.txt` | the runtime's path, then `code PATH` of its game module |
| `meta.txt` | the command, date, kernel, CPU, governor, load average, perf's rate, whether the runtime went into the build-id cache, the exit code |
| `perf-script.txt.zst`, `switches.txt.zst`, `map/`, `fgx/`, `blame/`, `analyze.txt` | what the analysis derives: `fgx.py report` with no /proc files (`- -`), then `frame-blame.py`; `analyze.txt` says how each step ended |

- `tools/snx-profile-run.sh RUN [--freq HZ] [--runtime PATH] [--code PATH] [--src DIR] [--buildid-dir DIR] -- CMD...`
  runs one game command under perf into the run folder RUN, puts the runtime into perf's build-id cache (so a later
  copy of another runtime to its path keeps its symbols), and analyzes it. Run it from the game's folder, as the game
  command needs. Exit code: CMD's. Refuses a folder that holds a perf.data, a command with no `--` before it, a bad
  `--freq`, a runtime that is no file. Gate test `tools/test-snx-profile-run.sh` (with `bash`, not a game; it skips
  the recording where perf cannot record).

A way to use them, on two runs to compare (a change against main, one setting on and off):

```sh
# 1. what fills each thread, a panel a run: the thread that runs nearly the whole frame is the one the frame waits on
tools/thread-occupancy.py occ.png "main=RUN_A" "with the change=RUN_B"
# 2. who waits on whom over a few frames, in the same colours
tools/timeline.py RUN_A tl-a.png --at 10 --ms 90 --palette occ.palette.json
tools/timeline.py RUN_B tl-b.png --at 10 --ms 90 --palette occ.palette.json
# 3. the slow frames against the others, and the frame times side by side
tools/frame-blame.py RUN_A
tools/frame-chart.py --out frames.png "main=RUN_A" "with the change=RUN_B"
```

The occupancy is a mean over thousands of frames, and `game-profile.sh`'s default of 199 samples a second (perf's
own default is 4000) is enough for it. A timeline
looks at a few frames, where a short running stretch at 199 Hz often holds no sample and is drawn hatched; record those
runs at about 2000 a second (`PROFILE_PERF_FREQ=1999` in `game-profile.sh`) over a short window (10 s), since the data
grows with the rate.

- `tools/thread-occupancy.py OUT.png LABEL=RUN... [--threads A,B] [--names N] [--title T]` each thread's running ms a
  frame (frame-blame.py's normal frames), split by the function nearest each sample's leaf among the thread's 12
  heaviest (its loops, inside over 60% of its samples, left out), a panel a run and one colour a function across them;
  the game's code shows as `[game code]`. Writes OUT.tsv (every run, thread and function) and OUT.palette.json. Refuses
  a run that lacks blame/report.md or fgx/all.folded (naming the file and what makes it), a thread named in
  `--threads` that no run has, `--names` outside 1 to 18. Gate test `tools/test-thread-occupancy.sh`.
- `tools/timeline.py RUN OUT.png [--at S] [--ms MS] [--palette FILE] [--threads A,B] [--guests N] [--title T]` a row a
  thread over a slice: running (cut between its samples, each piece coloured by its function as thread-occupancy.py
  gives it; hatched where no sample fell), waiting for a CPU (switched out preempted) and blocked (switched out of its
  own accord), from perf's switch events to the microsecond, with the presented frames dashed. Writes OUT.tsv (every
  piece with its colour). Refuses a run that lacks a file (each named), a slice with no switch event, `--ms` outside
  0 to 2000 or `--guests` over 16. Gate test `tools/test-timeline.sh`.
- `tools/frame-blame.py RUN` what each thread did in each frame of the run's window and what the slow frames (1.5 times
  the median or more) hold that the others do not: running, waiting-for-a-CPU and blocked ms a frame per thread group,
  where each blocked, what ran. Writes RUN/blame/ (report.md, frames.csv, blocked.csv, blame.png). With
  `tools/frame-stamps.py` (when each block of the overlay's frames.txt landed, on CLOCK_MONOTONIC, which places the
  frames on perf's clock) and `tools/stall-sampler.py` (each thread's state and wait channel from /proc while no frame
  comes). Gate test `tools/test-frame-blame.sh`.
- `tools/fgx.py report|srcmap|compile ...` where the samples go: each one's category (game code, the runtime's parts,
  system libraries by their caller), the folded stacks (fgx/all.folded) and a report. Gate test `tools/test-fgx.sh`.
- `tools/snx-log.py [--from S] [--to S] LOG...` the numbers of ScarletNX game logs of an A/B comparison, a row a run and
  a row a build (`PREFIX-N-BUILD.log`): the median fps of the `perf:` lines in the window, the frames over 50 ms, the
  renderer thread's ms a present, the ns a draw of each `draw_timing` phase (resolved there and made ahead apart), the
  1-minute load from LOG's `.load`, FATAL lines and crashes; each build's median and spread, and the runs' order
  (A B B A). Refuses a missing log, a window with no `perf:` line, a bad `--from` or `--to`. Gate test
  `tools/test-snx-log.sh`.
- `tools/frame-chart.py [--window S E | --frames F L] [--limit FPS] [--memory CSV] [--hist] --out FILE.png LABEL=RUN...`
  a game's frame times, a series a run: each frame on one scale, the percentile curve and the table (p50 to p99.9,
  frames over 50 and 100 ms; `--limit` adds the slowest second's fps). Colours from `tools/chart_style.py` (validated,
  colour-blind safe), which the charts here share. Gate test `tools/test-frame-chart.sh`.

## Claude Code

- `tools/statusline.sh` is Claude Code's status line (`"statusLine": {"type": "command", "command": ".../statusline.sh"}`
  in settings.json): one line with the model, the context used and the 5-hour and 7-day quota, then, when they are
  there, the task line an agent keeps (`STATUSLINE_PROGRESS`), the builds running (`STATUSLINE_BUILD_OUT`), the
  machine lock's line (`STATUSLINE_LOCK`, lock.sh beside it by default) and the bots' mode lines (`STATUSLINE_BOT_LINE`,
  files with a colon between two). `STATUSLINE_DETAIL=1` gives two lines instead: the model, the folder, the git branch (`*`
  with tracked changes) and `STATUSLINE_ACCOUNT`, a label written to no file; then a context bar, the session's time and
  cost, the lines added and removed, the 5-hour quota when above 0 (and the 7-day one with `STATUSLINE_WEEK=1`), and the
  rest. `STATUSLINE_COLOR=1` colors them (the
  context green, yellow from 50% and red from 75%). It saves the JSON Claude Code sends (`STATUSLINE_DIR`, `$CLAUDE_CONFIG_DIR/usage`
  by default), the last one and one per session, and a short `usage.json` for bots that report the quota
  (`STATUSLINE_USAGE`, `~/.local/state/claude/usage.json`); a broken input replaces nothing. Gate test
  `tools/test-statusline.sh`.
