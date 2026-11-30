#!/bin/bash
# Gate test of tools/snx-profile-run.sh with no game: its refusals, then, where perf can record here, a bash loop that
# writes the runtime's "perf:" lines to stderr as a game does, recorded into a run folder. It checks the folder's files,
# the build-id cache (a private one), the perf lines placed on perf's clock, the switch events, the analysis steps,
# frame-blame.py's frame source, and the command's exit code passed on. Without perf, or where it cannot record (a CI
# runner), the recording checks are said to be skipped.
set -u
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(mktemp -d) || exit 1
trap '[ -n "${KEEP:-}" ] && echo "kept $T" || rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; printf '%s\n' "rc=$rc" "$out" | tail -6 | sed 's/^/     | /'; fails=$((fails + 1)); fi; }
has() { grep -qF -- "$1" <<<"$2"; }
P() { out=$("$TOOLS/snx-profile-run.sh" "$@" 2>&1); rc=$?; }

# refusals, before anything is recorded
P
check "no arguments: the usage, exit 2" '[ $rc = 2 ] && has "usage: snx-profile-run.sh RUN" "$out"'
P "$T/r0" true
check "no -- before the command is refused" '[ $rc = 2 ] && has "no -- before the command" "$out"'
P "$T/r0" --
check "no command after -- is refused" '[ $rc = 2 ] && has "no command after --" "$out"'
P "$T/r0" --freq 0 -- true
check "a --freq that is no whole number above 0 is refused, naming it" '[ $rc = 2 ] && has "--freq 0 is not a whole number" "$out"'
P "$T/r0" --runtime "$T/none" -- true
check "a runtime that is no file is refused, naming it" '[ $rc = 2 ] && has "the runtime $T/none is not a file" "$out"'
P "$T/r0" --bad 1 -- true
check "an unknown option is refused, naming it" '[ $rc = 2 ] && has "unknown option --bad" "$out"'
mkdir -p "$T/used" && : >"$T/used/perf.data"
P "$T/used" -- sleep 0
check "a folder that holds a perf.data is refused, exit 1" '[ $rc = 1 ] && has "already holds a perf.data" "$out"'
check "nothing was recorded by the refusals" '[ ! -e "$T/r0" ]'

if ! command -v perf >/dev/null || ! perf record -q -k CLOCK_MONOTONIC --switch-events -e cycles:u -o "$T/probe.data" -- true \
    >/dev/null 2>&1; then
    echo "skip the recording checks: perf cannot record here (not on PATH, or perf_event_paranoid, or no PMU)"
else
    R=$T/run B=$T/bid
    # four perf lines 2 presents apart, each after a busy loop: 6 frames between the first and the last
    P "$R" --freq 999 --buildid-dir "$B" -- bash -c 'for i in 1 2 3 4; do
        echo "perf: 10.0 frames a second over 0.2 s ($((i * 2)) shown in all)" >&2
        n=0; while [ $n -lt 150000 ]; do n=$((n + 1)); done; done'
    check "a recorded run: exit 0, every analysis step ok" '[ $rc = 0 ] && [ "$(grep -c ": ok$" "$R/analyze.txt")" = 5 ]'
    check "meta.txt: the command, kernel, CPU, governor, load average and perf's rate" 'm=1; for k in command: kernel: cpu: governor: load: "at 999 Hz" "exit: 0"; do grep -q "$k" "$R/meta.txt" || m=0; done; [ $m = 1 ]'
    check "prog.txt: the runtime, the command's first word found on PATH" '[ "$(head -1 "$R/prog.txt")" = "$(readlink -f "$(command -v bash)")" ]'
    id=$(perf buildid-list -i "$R/perf.data" 2>/dev/null | awk -v b="$(head -1 "$R/prog.txt")" '$2 == b {print $1}')
    check "the runtime is in the build-id cache given" '[ -n "$id" ] && [ -e "$B/.build-id/${id:0:2}/${id:2}" ]'
    check "game.log holds the command's stderr" '[ "$(grep -c "^perf: 10.0" "$R/game.log")" = 4 ]'
    check "log-stamps.txt places the four perf lines on CLOCK_MONOTONIC, 6 frames between them" \
        '[ "$(python3 -I -c "import sys; sys.path.insert(0, sys.argv[1]); import runlog; z, e, h = runlog.log_frames(sys.argv[2]); print(len(e), h.split(\"(\")[1].split(\" placed\")[0])" "$TOOLS" "$R")" = "6 4" ]'
    check "switches.txt.zst holds switch events and the command's name" 'zstdcat "$R/switches.txt.zst" | grep -q "PERF_RECORD_SWITCH" && zstdcat "$R/switches.txt.zst" | grep -q "PERF_RECORD_COMM exec: bash:"'
    check "perf-script.txt.zst holds the command's samples, with call chains, on perf's clock as fgx.py reads it" \
        '[ "$(python3 -I -c "import sys; sys.path.insert(0, sys.argv[1]); import fgx; s = [x for x in fgx.parse(sys.argv[2]) if x.comm == \"bash\"]; print(len(s) > 10 and any(len(x.frames) > 1 for x in s))" "$TOOLS" "$R/perf-script.txt.zst")" = True ]'
    check "fgx: the report of the samples alone, its presents from the last perf line" 'grep -q "8 presents: .*No /proc files" "$R/fgx/report.md"'
    check "frame-blame: the frames from the game log, the source said" 'grep -q "Frame source: the game log'"'"'s perf: lines (4 placed" "$R/blame/report.md"'
    # a runtime on the cache's own file system: perf would hard-link it, and a later cp into the same path would change
    # the cache entry. The run must cache a copy of its own.
    cp "$(readlink -f "$(command -v sleep)")" "$T/rt-bin"
    P "$T/run4" --runtime "$T/rt-bin" --buildid-dir "$B" -- "$T/rt-bin" 0
    id4=$(perf buildid-list -i "$T/run4/perf.data" 2>/dev/null | awk -v b="$T/rt-bin" '$2 == b {print $1}')
    e4=$(readlink -f "$B/.build-id/${id4:0:2}/${id4:2}" 2>/dev/null)
    check "the build-id cache holds the run's own copy of the runtime, not a link to the file a later build replaces" \
        '[ -n "$id4" ] && [ -e "$e4" ] && [ "$(stat -c %i "$e4")" != "$(stat -c %i "$T/rt-bin")" ]'
    P "$T/run3" --buildid-dir "$B" -- sh -c 'exit 3'
    check "the command's exit code is the script's, and said in meta.txt" '[ $rc = 3 ] && grep -qx "exit: 3" "$T/run3/meta.txt"'
fi
[ $fails = 0 ] && echo "test-snx-profile-run: all ok" || { echo "test-snx-profile-run: $fails FAILED"; exit 1; }
