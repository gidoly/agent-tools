#!/bin/bash
# Gate test of tools/snx-log.py on made-up ScarletNX logs of an A/B/B/A comparison (no game): the window, the fps
# median, the slow frames, the renderer thread's ms, the draw phases of the two kinds apart, the load average, the
# builds' medians and spreads, the order, and the refusals.
set -u
A=$(dirname "$(realpath "$0")")
D=$(mktemp -d)
trap 'rm -r "$D"' EXIT
fails=0
check() { # check DESCRIPTION COMMAND...: the command must succeed
    local what=$1; shift
    if "$@"; then echo "ok   $what"; else echo "FAIL $what"; fails=$((fails + 1)); fi
}
# log N LABEL FPS...: a perf line every 5 s with each FPS; after each, a renderer line and two draw phase lines whose
# numbers grow with the line, and a 60 ms frame after the second
log() {
    local n=$1 l=$2 i=0; shift 2
    {
        echo "debug: draw_timing=1 (default 0)"
        for f in "$@"; do
            i=$((i + 1))
            echo "perf: $f frames a second over 5.0 s ($((i * 100)) shown in all)"
            echo "gpu: split: the front end waited on a full ring 0.00 times a present (0.000 ms); the renderer thread ran 900 records a present (400.0 KB) in $i.500 ms"
            echo "vulkan: draw phases on the renderer thread over the last 600 presents, resolved there: 1800 draws, ns a draw: resolve $((i * 100)), setup to the binds 2000, binds and record 800, join 8"
            echo "vulkan: draw phases on the renderer thread over the last 600 presents, with the result made ahead: 900 draws, ns a draw: resolve 50, setup to the binds $((i * 1000)), binds and record 700, join 9"
            [ $i = 2 ] && echo "vulkan: a 60 ms frame: 0 shaders translated (0 ms)"
            [ $i = 1 ] && echo "vulkan: a 45 ms frame: 0 shaders translated (0 ms)"
        done
    } > "$D/ab-$n-$l.log"
}
log 1 MAIN 100 60 62 64
log 2 NEW 100 70 72 74
log 3 NEW 100 71 73 75
log 4 MAIN 100 61 63 65
echo " 20:43:23 up 6 days,  7:41,  2 users,  load average: 3.07, 3.39, 4.81" > "$D/ab-1-MAIN.load"
out=$(python3 -I "$A/snx-log.py" --from 5 "$D"/ab-[1-4]-*.log 2>&1); rc=$?
row() { awk -F'\t' -v k="$1" '$1==k' <<<"$out"; }
check "exit 0 on four logs" [ $rc = 0 ]
# the window (5, inf): the perf lines that end at 10, 15 and 20 s; the first one (5 s) is out
check "fps: the median of the perf lines in the window, the first left out" bash -c '[ "$(cut -f5 <<<"$1")" = 62.0 ]' _ "$(row ab-1-MAIN.log)"
check "slow: only the frame over 50 ms, from --from on" bash -c '[ "$(cut -f6,7 <<<"$1")" = "$(printf "1\t60")" ]' _ "$(row ab-1-MAIN.log)"
check "the renderer thread's ms a present: the median of the lines in the window (2.5, 3.5, 4.5)" \
    bash -c '[ "$(cut -f8 <<<"$1")" = 3.500 ]' _ "$(row ab-1-MAIN.log)"
check "draw phases resolved there and made ahead apart, each phase's median" \
    bash -c '[ "$(cut -f9,10 <<<"$1")" = "$(printf "300/2000/800/8\t50/3000/700/9")" ]' _ "$(row ab-1-MAIN.log)"
check "the load average from the .load beside the log, - with none" \
    bash -c '[ "$(cut -f3 <<<"$1")" = 3.07 ] && [ "$(cut -f3 <<<"$2")" = - ]' _ "$(row ab-1-MAIN.log)" "$(row ab-2-NEW.log)"
check "a build: the median of its runs' medians and their spread" \
    bash -c '[ "$(cut -f1-6 <<<"$1")" = "$(printf "NEW\t2\t72.5\t1.0\t3.500\t0.000")" ]' _ "$(row NEW)"
check "the order of the runs by number, A B B A" grep -qx 'order: A B B A (A MAIN, B NEW)' <<<"$out"
out=$(python3 -I "$A/snx-log.py" --from 5 --to 15 "$D/ab-1-MAIN.log" 2>&1)
check "--to closes the window: 10 and 15 s" bash -c '[ "$(cut -f5 <<<"$1")" = 61.0 ]' _ "$(row ab-1-MAIN.log)"
out=$(python3 -I "$A/snx-log.py" --from 100 "$D/ab-1-MAIN.log" 2>&1); rc=$?
check "a window with no perf line is refused, naming it" bash -c '[ $1 = 1 ] && grep -q "no perf line ends in the window (100, inf\] s" <<<"$2"' _ $rc "$out"
out=$(python3 -I "$A/snx-log.py" "$D/none.log" 2>&1); rc=$?
check "a missing log is refused, naming it" bash -c '[ $1 = 1 ] && grep -q "none.log: no such log" <<<"$2"' _ $rc "$out"
out=$(python3 -I "$A/snx-log.py" --from x "$D/ab-1-MAIN.log" 2>&1); rc=$?
check "--from that is no number is refused, naming it" bash -c '[ $1 = 2 ] && grep -qF -- "--from x is not a number" <<<"$2"' _ $rc "$out"
out=$(python3 -I "$A/snx-log.py" --from 20 --to 10 "$D/ab-1-MAIN.log" 2>&1); rc=$?
check "--from after --to is refused" bash -c '[ $1 = 2 ] && grep -q "is not before --to" <<<"$2"' _ $rc "$out"
out=$(python3 -I "$A/snx-log.py" --bad "$D/ab-1-MAIN.log" 2>&1); rc=$?
check "an unknown option is refused, naming it" bash -c '[ $1 = 2 ] && grep -q "unknown option --bad" <<<"$2"' _ $rc "$out"
[ $fails -eq 0 ] && echo "test-snx-log: all ok" || { echo "test-snx-log: $fails checks fail"; exit 1; }
