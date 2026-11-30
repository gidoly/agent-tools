#!/bin/bash
# Gate test of tools/thread-occupancy.py on two made-up runs (frame-blame's report table and fgx's folded stacks, no
# perf, no game): each bar's split by the thread's heaviest functions (its loop never named, a callee outside the
# heaviest folded into its caller), the game's code shown by what it is, a thread only one run has, the table and the
# palette, and every refusal naming what it refused.
set -u
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(if [ -n "${TEST_TMP:-}" ]; then mkdir -p "$TEST_TMP" && mktemp -d "$TEST_TMP/t.XXXXXX"; else mktemp -d; fi) || exit 1
trap '[ -n "${KEEP:-}" ] && echo "kept $T" || rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$out" | sed 's/^/     | /' | head -8; fails=$((fails + 1)); fi; }
has() { grep -qF -- "$1" <<<"$2"; }
O() { out=$(python3 -I "$TOOLS/thread-occupancy.py" "$@" 2>&1); rc=$?; }

report() { # DIR, then "thread running-others" pairs
    local d=$1; shift
    mkdir -p "$d/blame" "$d/fgx"
    {
        printf '# frame-blame\n\n## Each thread group, slow frames against the others (ms a frame)\n\n'
        printf '| thread | running, slow | running, others | waiting for a CPU, slow |\n|---|---|---|---|\n'
        while [ $# -gt 1 ]; do printf '| %s | 1.0 | %s | 0.0 |\n' "$1" "$2"; shift 2; done
        printf '\n## Where they blocked\n\n| x | y |\n'
    } >"$d/blame/report.md"
}
# the renderer: a loop in every sample (never named), fa 500 samples, fb 300, mid 105 over 14 leaves of 14 down to 1:
# the heaviest 12 are fa, fb, mid and leaf01..leaf09, so leaf10..leaf14 (15 samples) fold into mid; 905 samples in
# 9.05 ms, 0.01 ms a sample
A=$T/a
report "$A" "GPU renderer" 9.05 main 2.0 GPU 1.0
{
    echo "GPU renderer;loop;fa 500"
    echo "GPU renderer;loop;fb 300"
    for i in $(seq 1 14); do printf 'GPU renderer;loop;mid;leaf%02d %d\n' "$i" $((15 - i)); done
    echo "main;[somegame_code.so] 100"
    echo "main;[libfoo.so] 100"
    echo "GPU;gpu_work 1"
} >"$A/fgx/all.folded"
sed -i "1a Frame source: the game log's perf: lines (6 placed on CLOCK_MONOTONIC by log-stamps.txt). Running..." "$A/blame/report.md"
B=$T/b
report "$B" "GPU renderer" 4.0 main 1.0
printf 'GPU renderer;loop;fa 3\nGPU renderer;loop;fb 1\nmain;[somegame_code.so] 1\n' >"$B/fgx/all.folded"

O "$T/c.png" "A=$A" "B with = in it=$B"
row() { grep -qxF "$(printf '%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4")" "$T/c.tsv"; }
check "two runs: exit 0, the chart, its table and its palette written and said" '[ $rc = 0 ] && head -c 4 "$T/c.png" | grep -q PNG && [ -s "$T/c.tsv" ] && [ -s "$T/c.palette.json" ] && has "table $T/c.tsv, palette $T/c.palette.json" "$out"'
check "a bar is its running ms split by samples: fa 500 of 905 samples of 9.05 ms is 5.0" 'row A "GPU renderer" fa 5.000 && row A "GPU renderer" fb 3.000 && row A "GPU renderer" leaf01 0.140 && row A "GPU renderer" leaf09 0.060'
check "a callee outside the thread's 12 heaviest folds into its caller (leaf10..14: 15 samples in mid)" 'row A "GPU renderer" mid 0.150 && ! grep -q leaf10 "$T/c.tsv"'
check "the thread's loop, inside every sample, is never the one named" '! grep -qP "\tloop\t" "$T/c.tsv"'
check "the game's code goes by what it is, never by its file (a title ID)" 'row A main "[game code]" 1.000 && row A main "[libfoo.so]" 1.000 && ! grep -q _code.so "$T/c.tsv" "$T/c.palette.json"'
check "each run's frame source said, from its report" 'has "A: frame source: the game log'"'"'s perf: lines" "$out" && has "B with = in it: frame source: not said" "$out"'
check "a label may hold =: the run is what follows the last one" 'row "B with = in it" "GPU renderer" fa 3.000 && row "B with = in it" "GPU renderer" fb 1.000'
check "a default thread no run has is said, not refused" 'has "'"'"'GPU draw prep'"'"' (a default thread) is in no run: no bar" "$out"'
check "a thread only one run has is drawn there and said" 'has "'"'"'GPU'"'"' only in A: no bar in the others" "$out" && row A GPU gpu_work 1.000'
check "one colour a function in every panel, other grey" 'python3 -I -c "import json,sys; p=json.load(open(sys.argv[1])); sys.exit(not (p[\"other\"]==\"#d1d1d1\" and len(set(p.values()))==len(p) and \"fa\" in p and \"[game code]\" in p))" "$T/c.palette.json"'
O "$T/n.png" "A=$A" --names 2
check "--names 2: two functions get a colour, the rest is other" '[ $rc = 0 ] && [ "$(python3 -I -c "import json,sys; print(len(json.load(open(sys.argv[1]))))" "$T/n.palette.json")" = 3 ]'
O "$T/t.png" "A=$A" --threads "main,GPU renderer" --title "A title"
check "--threads picks and orders the bars" '[ $rc = 0 ] && ! grep -qP "\tGPU\t" "$T/t.tsv" && grep -qP "\tmain\t" "$T/t.tsv"'

# refusals
O "$T/c.svg" "A=$A"
check "an OUT that is not .png is refused" '[ $rc = 2 ] && has "OUT $T/c.svg is not a .png" "$out"'
O "$T/c.png" "$A"
check "a run without LABEL= is refused" '[ $rc = 2 ] && has "is not LABEL=RUN" "$out"'
O "$T/c.png" "A=$T/none"
check "a run that is no folder is refused" '[ $rc = 1 ] && has "run $T/none (of A) is not a folder" "$out"'
mkdir -p "$T/e"
O "$T/c.png" "E=$T/e"
check "a run with no frame-blame report says which file and what makes it" '[ $rc = 1 ] && has "$T/e/blame/report.md is missing: run frame-blame.py $T/e first" "$out"'
report "$T/e" main 1.0
O "$T/c.png" "E=$T/e"
check "a run with no folded stacks says which file and what makes it" '[ $rc = 1 ] && has "$T/e/fgx/all.folded is missing: run fgx.py report" "$out"'
printf '# nothing\n' >"$T/e/blame/report.md"
O "$T/c.png" "E=$T/e"
check "a report with no thread table is refused" '[ $rc = 1 ] && has "has no '"'"'## Each thread group'"'"' table" "$out"'
O "$T/c.png" "A=$A" --threads "GPU renderer,nope"
check "a thread in no run is refused, with the ones there are" '[ $rc = 2 ] && has "'"'"'nope'"'"' is in no run" "$out" && has "A has: GPU, GPU renderer, main" "$out"'
for n in 0 19 x; do
    O "$T/c.png" "A=$A" --names $n
    check "--names $n is refused, the range said" '[ $rc = 2 ] && has "--names $n is not a whole number from 1 to 18" "$out"'
done
O --help
check "--help says what it does and how" '[ $rc = 0 ] && has "LABEL=RUN" "$out" && has "--palette" "$out"'

[ $fails = 0 ] && echo "test-thread-occupancy: all ok" || { echo "test-thread-occupancy: $fails FAILED"; exit 1; }
