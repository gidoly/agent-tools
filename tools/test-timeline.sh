#!/bin/bash
# Gate test of tools/timeline.py on a made-up run (perf's switch events and samples written as perf script prints them,
# the overlay's frames, no perf, no game): each thread's running, waiting-for-a-CPU and blocked stretches to the
# microsecond, a running stretch cut between its samples and coloured by thread-occupancy.py's palette, one with no
# sample hatched, a thread with no event in the slice left out, the game's code shown by what it is, the frames' edges,
# and every refusal naming what it refused.
set -u
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(if [ -n "${TEST_TMP:-}" ]; then mkdir -p "$TEST_TMP" && mktemp -d "$TEST_TMP/t.XXXXXX"; else mktemp -d; fi) || exit 1
trap '[ -n "${KEEP:-}" ] && echo "kept $T" || rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$out" | sed 's/^/     | /' | head -8; fails=$((fails + 1)); fi; }
has() { grep -qF -- "$1" <<<"$2"; }
L() { out=$(python3 -I "$TOOLS/timeline.py" "$@" 2>&1); rc=$?; }

# the window starts at 1000 s on perf's clock, at frames.txt's line 2; frames of 20 ms; the slice is 10 to 40 ms in
R=$T/run
mkdir -p "$R/fgx" "$R/blame"
echo "present 100 console 0 vram 0 time 0 frames 2 clock 10 mono 1000000000000" >"$R/window.txt"
{ echo "device, format, fps, frame_timing(us)"; for _ in $(seq 8); do echo "0, 0, 50.00, 20000"; done; } >"$R/frames.txt"
# the renderer (11): blocked until 12 ms, runs to 22, preempted to 24, runs to 30, blocked after; a guest (21) runs
# 15 to 25 ms; audio (31) went in before the slice and has no event in it
cat >"$R/switches.txt" <<'S'
      1     999.000000: PERF_RECORD_COMM exec: scarletnx:1/1
      1     999.000001: PERF_RECORD_COMM: GPU renderer:1/11
      1     999.000002: PERF_RECORD_COMM: guest:1/21
      1     999.000003: PERF_RECORD_COMM: audio:1/31
     31     999.500000: PERF_RECORD_SWITCH IN
     11    1000.009000: PERF_RECORD_SWITCH OUT
     11    1000.012000: PERF_RECORD_SWITCH IN
     21    1000.015000: PERF_RECORD_SWITCH IN
     11    1000.022000: PERF_RECORD_SWITCH OUT preempt
     11    1000.024000: PERF_RECORD_SWITCH IN
     21    1000.025000: PERF_RECORD_SWITCH OUT
     11    1000.030000: PERF_RECORD_SWITCH OUT
     11    1000.100000: PERF_RECORD_SWITCH IN
S
# samples: the renderer's at 13 ms (fa) and 19 ms (leaf12, outside its heaviest: folded into mid); the guest's at
# 20 ms in the game's code, which perf has no name for
cat >"$R/perf-script.txt" <<'P'
GPU renderer     1/11    1000.013000:          1 cycles:u:
	    56242f25886b fa (/b/scarletnx)
	    56242f258000 loop (/b/scarletnx)

GPU renderer     1/11    1000.019000:          1 cycles:u:
	    56242f25886c leaf12 (/b/scarletnx)
	    56242f25887c mid (/b/scarletnx)
	    56242f258000 loop (/b/scarletnx)

guest     1/21    1000.020000:          1 cycles:u:
	    7e859857b4cd [unknown] (/g/somegame/somegame_code.so)

P
{
    echo "GPU renderer;loop;fa 500"
    echo "GPU renderer;loop;fb 300"
    for i in $(seq 1 14); do printf 'GPU renderer;loop;mid;leaf%02d %d\n' "$i" $((15 - i)); done
    echo "guest;[somegame_code.so] 10"
} >"$R/fgx/all.folded"
zstd -q --rm "$R/switches.txt" "$R/perf-script.txt"
printf '## Each thread group, slow frames against the others (ms a frame)\n\n| thread | running, slow | running, others |\n|---|---|---|\n| GPU renderer | 1.0 | 9.05 |\n| guest | 1.0 | 1.0 |\n' >"$R/blame/report.md"
python3 -I "$TOOLS/thread-occupancy.py" "$T/occ.png" "R=$R" --threads "GPU renderer,guest" >/dev/null 2>&1 ||
    { echo "FAIL thread-occupancy.py made no palette for the test"; exit 1; }

L "$R" "$T/tl.png" --at 0.01 --ms 30 --palette "$T/occ.palette.json"
piece() { grep -qxF "$(printf '%s\t' "$@" | sed 's/\t$//')" "$T/tl.tsv"; }
colour() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$T/occ.palette.json" "$1"; }
check "a slice: exit 0, the chart and its table, written and said, two frames" '[ $rc = 0 ] && head -c 4 "$T/tl.png" | grep -q PNG && has "table $T/tl.tsv" "$out" && has "frames: 2" "$out"'
check "the renderer blocked before it ran, to the microsecond" 'piece "GPU renderer" 11 0.000 2.000 blocked "" "#e9ecef"'
check "a running stretch is cut halfway between its samples, each piece its function in the palette's colour" 'piece "GPU renderer" 11 2.000 6.000 run fa "$(colour fa)" && piece "GPU renderer" 11 6.000 12.000 run mid "$(colour mid)"'
check "switched out preempted is waiting for a CPU" 'piece "GPU renderer" 11 12.000 14.000 cpu "" "#f2c94c"'
check "a running stretch with no sample is hatched, never given a function" 'piece "GPU renderer" 11 14.000 20.000 "run, no sample" "" hatched'
check "switched out of its own accord is blocked, to the slice's end" 'piece "GPU renderer" 11 20.000 30.000 blocked "" "#e9ecef"'
check "the game's code goes by what it is, never by its file (a title ID)" 'piece guest 21 5.000 15.000 run "[game code]" "$(colour "[game code]")" && ! grep -q _code.so "$T/tl.tsv"'
check "a thread with no event in the slice is no row" '! grep -q "^audio" "$T/tl.tsv"'
check "the runtime's threads no one ran are said" 'has "no thread '"'"'main'"'"' ran in the slice: no row" "$out"'
L "$R" "$T/own.png" --at 0.01 --ms 30
check "without --palette the slice's functions get colours of their own" '[ $rc = 0 ] && grep -qP "\trun\tfa\t#" "$T/own.tsv"'
L "$R" "$T/g0.png" --at 0.01 --ms 30 --guests 0
check "--guests 0: only the runtime's threads" '[ $rc = 0 ] && ! grep -q "^guest" "$T/g0.tsv" && grep -q "^GPU renderer" "$T/g0.tsv"'

L "$R" "$T/ov.png" --at 0.01 --ms 30
check "the overlay's frames: the source said" '[ $rc = 0 ] && has "frame source: the overlay layer'"'"'s frames.txt" "$out"'
# a ScarletNX run folder: no frames.txt, the frames from the game log; perf lines at 0, 2 and 3 presents, placed at
# 1000.000, 1000.040 and 1000.060 s on perf's clock: frames that end at 20, 40 and 60 ms, two of them in the slice
S=$T/snx
cp -a "$R" "$S" && rm -f "$S/frames.txt" "$S/window.txt"
for n in 0 2 3; do echo "perf: 50.0 frames a second over 5.0 s ($n shown in all)"; done >"$S/game.log"
printf '%s %s 1 0\n' 1000000000000 55 1000040000000 110 1000060000000 165 >"$S/log-stamps.txt"
L "$S" "$T/snx.png" --at 0.01 --ms 30 --palette "$T/occ.palette.json"
check "a run folder with no frames.txt: the frames from the game log, the source said, the same rows" '[ $rc = 0 ] && has "frames: 2; frame source: the game log'"'"'s perf: lines" "$out" && piece "GPU renderer" 11 2.000 6.000 run fa "$(colour fa)"'
# refusals
L "$R" "$T/x.png" --at 50 --ms 30
check "a slice with no switch event is refused, saying where" '[ $rc = 1 ] && has "no switch event from 50 s to 50.03 s" "$out"'
L "$R" "$T/x.svg"
check "an OUT that is not .png is refused" '[ $rc = 2 ] && has "OUT $T/x.svg is not a .png" "$out"'
for bad in "--at x" "--ms 0" "--ms 3000" "--at -1"; do
    L "$R" "$T/x.png" $bad
    check "$bad is refused, the range said" '[ $rc = 2 ] && has "must be" "$out"'
done
L "$R" "$T/x.png" --guests 99
check "--guests 99 is refused, the range said" '[ $rc = 2 ] && has "--guests 99 is not a whole number from 0 to 16" "$out"'
mkdir -p "$T/bare"
L "$T/bare" "$T/x.png"
check "a run that lacks files names each" '[ $rc = 1 ] && has "lacks switches.txt.zst, perf-script.txt.zst, fgx/all.folded, frames.txt and window.txt, or game.log and log-stamps.txt" "$out"'
L "$R" "$T/x.png" --palette "$T/none.json"
check "a palette that cannot be read is refused, saying why" '[ $rc = 1 ] && has "--palette $T/none.json" "$out"'
L --help
check "--help says what it does and how" '[ $rc = 0 ] && has "--palette" "$out" && has "switches.txt.zst" "$out"'

[ $fails = 0 ] && echo "test-timeline: all ok" || { echo "test-timeline: $fails FAILED"; exit 1; }
