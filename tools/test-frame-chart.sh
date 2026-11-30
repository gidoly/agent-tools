#!/bin/bash
# Gate test for frame-chart.py: synthetic frames.txt files with known times, the table's numbers, the cap's numbers
# (--limit), the memory panels (--memory), the functions other tools import, the PNG, and every refusal naming what it
# refused.
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(if [ -n "${TEST_TMP:-}" ]; then mkdir -p "$TEST_TMP" && mktemp -d "$TEST_TMP/t.XXXXXX"; else mktemp -d; fi) || exit 1
[ -n "${KEEP_T:-}" ] || trap 'rm -r -- "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
fc() { python3 "$HERE/frame-chart.py" "$@" > "$T/out" 2> "$T/err"; }
frames() { # frames FILE MS... : a frames.txt with one frame per time in ms
    f=$1; shift
    echo 'device, format, fps, frame_timing(us)' > "$f"
    for ms in "$@"; do echo "0, 0, 0.0, $((ms * 1000))"; done >> "$f"
}

mkdir -p "$T/a" "$T/b"
frames "$T/a/frames.txt" $(printf '20 %.0s' $(seq 1 99)) 200     # 99 frames of 20 ms and one of 200 ms: 2.18 s
frames "$T/b/frames.txt" $(printf '10 %.0s' $(seq 1 100))        # 100 frames of 10 ms: 1 s
fc --out "$T/c.png" --csv "$T/c.csv" base="$T/a" new="$T/b/frames.txt"; rc=$?
check "two runs chart, exit 0" '[ $rc = 0 ] && grep -q "^chart: $T/c.png" "$T/out"'
check "the PNG is a PNG" '[ "$(head -c 8 "$T/c.png" | od -An -tx1 | tr -d " \n")" = 89504e470d0a1a0a ]'
check "base: 100 frames, 2.2 s, 45.9 fps, p50 20.0, max 200.0, one frame over 50 and 100 ms" \
    'grep -E "^base +100 +2.2 +45.9 +20.0 +20.0 +" "$T/out" >/dev/null && grep -E "^base .* 200.0 +1 +1$" "$T/out" >/dev/null'
check "new: 100 frames, 1.0 s, 100.0 fps, every percentile 10.0, none over 50" \
    'grep -E "^new +100 +1.0 +100.0 +10.0 +10.0 +10.0 +10.0 +10.0 +0 +0$" "$T/out" >/dev/null'
check "p99 is linear between ranks (numpy): 20 + 0.01*180 = 21.8" 'grep -E "^base( +[^ ]+){5} +21.8 " "$T/out" >/dev/null'
check "the CSV holds the same rows (p99.9: 20 + 0.901*180 = 182.2)" '[ "$(sed -n 2p "$T/c.csv")" = "base,100,2.2,45.9,20.0,20.0,21.8,182.2,200.0,1,1" ]'
fc --window 0 1 --out "$T/w.png" base="$T/a"; rc=$?
check "--window 0 1 keeps the frames that start in the first second: 50 of 20 ms" '[ $rc = 0 ] && grep -E "^base +50 +1.0 +50.0 " "$T/out" >/dev/null'
fc --window 5 6 --out "$T/w.png" base="$T/a"; rc=$?
check "an empty window is refused, naming it and the run's length" '[ $rc = 2 ] && grep -q "no frame starts in the window 5-6 s (the run lasts 2.2 s)" "$T/err"'
fc --frames 51 100 --out "$T/f.png" base="$T/a"; rc=$?
check "--frames 51 100 keeps the last 50 frames, the 200 ms one included: 1.18 s, 42.4 fps" '[ $rc = 0 ] && grep -E "^base +50 +1.2 +42.4 +20.0 .* 200.0 +1 +1$" "$T/out" >/dev/null'
fc --frames 90 101 --out "$T/f.png" base="$T/a"; rc=$?
check "--frames past the run's last frame is refused, naming both" '[ $rc = 2 ] && grep -q "a/frames.txt: --frames 90 101 asks past its last frame, 100" "$T/err"'
fc --frames 0 5 --out "$T/f.png" base="$T/a"; rc=$?
check "--frames from 0 is refused with its values" '[ $rc = 2 ] && grep -q -- "--frames 0 5: FIRST from 1 and LAST from FIRST on" "$T/err"'
fc --frames 1 5 --window 0 1 --out "$T/f.png" base="$T/a"; rc=$?
check "--frames with --window is refused, both named" '[ $rc = 2 ] && grep -q -- "--window 0 1 and --frames 1 5: give one window" "$T/err"'
cp "$HERE/frame-chart.py" "$HERE/chart_style.py" "$T/"
(cd / && python3 -I "$T/frame-chart.py" --out "$T/i.png" base="$T/a" >/dev/null 2>"$T/err"); rc=$?
check "under python3 -I from another folder it finds chart_style.py beside it" '[ $rc = 0 ] && [ -s "$T/i.png" ]'
fc --out "$T/x.png" base="$T/nothing"; rc=$?
check "a run without frames.txt is refused by its path" '[ $rc = 2 ] && grep -q "$T/nothing: no such file" "$T/err"'
printf 'device, format, fps, frame_timing(us)\n0, 0, 1.0, 20000\n0, 0, 1.0, abc\n' > "$T/bad.txt"
fc --out "$T/x.png" base="$T/bad.txt"; rc=$?
check "a line that is not a frame is refused with its number and text" '[ $rc = 2 ] && grep -q "bad.txt line 3 is not a frame .*\"0, 0, 1.0, abc\"" "$T/err"'
printf 'fps, ms\n1, 2\n' > "$T/hdr.txt"
fc --out "$T/x.png" base="$T/hdr.txt"; rc=$?
check "another header is refused, both named" '[ $rc = 2 ] && grep -q "line 1 is \"fps, ms\", not the header \"device, format, fps, frame_timing(us)\"" "$T/err"'
fc --out "$T/x.png" "$T/a"; rc=$?
check "a run without its label is refused" '[ $rc = 2 ] && grep -q "is not LABEL=RUN" "$T/err"'
fc --out "$T/x.svg" base="$T/a"; rc=$?
check "an --out that is not .png is refused by name" '[ $rc = 2 ] && grep -q -- "--out $T/x.svg: the chart is written as PNG" "$T/err"'
fc --cap 0 --out "$T/x.png" base="$T/a"; rc=$?
check "--cap 0 is refused with its value" '[ $rc = 2 ] && grep -q -- "--cap 0 is not a positive time" "$T/err"'
many=(); for i in 1 2 3 4 5; do many+=("base-$i=$T/a" "new-$i=$T/b"); done
fc --out "$T/m.png" "${many[@]}"; rc=$?
check "10 runs without --color-by-arm are refused, the count and the way out said" '[ $rc = 2 ] && grep -q "10 runs given; a chart holds at most 8 (make two charts, or --color-by-arm)" "$T/err"'
fc --color-by-arm --out "$T/m.png" "${many[@]}"; rc=$?
check "10 runs of 2 arms with --color-by-arm make one chart" '[ $rc = 0 ] && [ -s "$T/m.png" ] && [ "$(grep -c "^base-\|^new-" "$T/out")" = 10 ]'
nine=(); for i in 1 2 3 4 5 6 7 8 9; do nine+=("arm$i-1=$T/a"); done
fc --color-by-arm --out "$T/n.png" "${nine[@]}"; rc=$?
check "9 arms with --color-by-arm are refused, naming them" '[ $rc = 2 ] && grep -q "9 arms given (arm1, arm2, arm3, arm4, arm5, arm6, arm7, arm8, arm9); a chart holds at most 8" "$T/err"'
# --limit: the slowest whole second's fps and the frames over the cap's budget (1000/FPS ms rounded up to the tenth)
fc --limit 60 --csv "$T/l.csv" --out "$T/l.png" base="$T/a" new="$T/b"; rc=$?
check "--limit 60: the CSV gains worst1s and over_budget" '[ $rc = 0 ] && [ "$(head -1 "$T/l.csv")" = "run,frames,seconds,fps,p50,p90,p99,p99.9,max,over50,over100,worst1s,over_budget" ]'
check "base at 60: second 0 holds 50 frames of 20 ms (50.0 fps), second 1 49 of 20 and the 200 ms one (50/1.18 s = 42.4); every frame over 16.7 ms" \
    '[ "$(sed -n 2p "$T/l.csv" | cut -d, -f12,13)" = "42.4,100.0" ]'
check "new at 60: one whole second of 100 frames of 10 ms, 100.0 fps, none over 16.7 ms" '[ "$(sed -n 3p "$T/l.csv" | cut -d, -f12,13)" = "100.0,0.0" ]'
check "--limit adds the slowest second to the table on stdout, and not the share over budget (CSV only)" \
    'grep -q "worst 1 s fps$" "$T/out" && grep -E "^new .* 100.0$" "$T/out" >/dev/null && ! grep -q budget "$T/out"'
check "without --limit the CSV keeps its columns" '[ "$(head -1 "$T/c.csv")" = "run,frames,seconds,fps,p50,p90,p99,p99.9,max,over50,over100" ]'
{ echo 'device, format, fps, frame_timing(us)'; for us in 33333 33333 33400 33401 33500 33000; do echo "0, 0, 0.0, $us"; done; } > "$T/j.txt"
fc --limit 30 --csv "$T/j.csv" --out "$T/j.png" base="$T/j.txt"; rc=$?
check "at 30 the budget is 33.4 ms: a frame of 33.400 is on it, 33.401 and 33.5 over (2 of 6, 33.3%)" '[ $rc = 0 ] && [ "$(sed -n 2p "$T/j.csv" | cut -d, -f13)" = "33.3" ]'
check "a run under one whole second has no slowest second, written -" '[ "$(sed -n 2p "$T/j.csv" | cut -d, -f12)" = "-" ]'
frames "$T/s.txt" $(printf '25 %.0s' $(seq 1 40)) 2500 $(printf '25 %.0s' $(seq 1 40))   # 1 s, a 2.5 s stall, 1 s
fc --limit 40 --csv "$T/s.csv" --out "$T/s.png" base="$T/s.txt"; rc=$?
check "a stall: the seconds where no frame starts are 0 fps, so the slowest second is 0.0" '[ $rc = 0 ] && [ "$(sed -n 2p "$T/s.csv" | cut -d, -f12)" = "0.0" ]'
fc --limit 60 --window 0 1.5 --csv "$T/w2.csv" --out "$T/w2.png" base="$T/a"; rc=$?
check "--window 0 1.5: one whole second, the first, 50.0 fps; the window end bounds the seconds" '[ $rc = 0 ] && [ "$(sed -n 2p "$T/w2.csv" | cut -d, -f12)" = "50.0" ]'
fc --limit 60 --window 1 2.5 --csv "$T/w3.csv" --out "$T/w3.png" base="$T/a"; rc=$?
check "--window 1 2.5: the seconds count from START, so second 1-2 holds the 200 ms frame: 42.4" '[ $rc = 0 ] && [ "$(sed -n 2p "$T/w3.csv" | cut -d, -f12)" = "42.4" ]'
fc --limit 0 --out "$T/x.png" base="$T/a"; rc=$?
check "--limit 0 is refused with its value" '[ $rc = 2 ] && grep -q -- "--limit 0 is not a positive frame rate" "$T/err"'
PYTHONDONTWRITEBYTECODE=1 python3 - "$HERE" "$T/a" > "$T/imp" 2>&1 <<'PY'
import importlib.util, sys
s = importlib.util.spec_from_file_location('fc', sys.argv[1] + '/frame-chart.py'); fc = importlib.util.module_from_spec(s); s.loader.exec_module(fc)
p, ms = fc.read_frames(sys.argv[2]); t, ms, span = fc.select(p, ms, (0, 1.5)); r = fc.stats(t, ms, span, 60)
print(r['frames'], round(r['fps'], 1), r['worst1s'], fc.budget_ms(30), fc.budget_ms(60))
try:
    fc.read_frames(sys.argv[2] + '/nothing')
except fc.FrameError as e:
    print('FrameError:', e)
PY
check "imported: read_frames, select and stats give the numbers, budget_ms 33.4 and 16.7" '[ "$(head -1 "$T/imp")" = "75 50.0 50.0 33.4 16.7" ]'
check "imported: a missing file raises FrameError naming it, no exit" 'grep -q "^FrameError: $T/a/nothing: no such file" "$T/imp"'
fc --frobnicate --out "$T/x.png" base="$T/a"; rc=$?
check "an unknown option is refused by name" '[ $rc = 2 ] && grep -q -- "--frobnicate" "$T/err"'
# every column the table shows says which way is better (DraVee 2026-11-18: "preciso de legenda se maior ou menor e melhor")
python3 - "$HERE/frame-chart.py" > "$T/out" 2>&1 << 'PY'; rc=$?
import importlib.util, sys
spec = importlib.util.spec_from_file_location('fc', sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
missing = [k for k in m.COLS + m.CAP_COLS if k != 'seconds' and m.BETTER.get(k) not in ('higher', 'lower')]
print('missing', missing); sys.exit(1 if missing else 0)
PY
check "every column of the table but the seconds says higher or lower is better" '[ $rc = 0 ]'
# --memory: a panel per measure some run has (VRAM, GTT, RSS in MiB on the run's clock), each saying lower is better
height() { python3 -c 'import struct, sys; d = open(sys.argv[1], "rb").read(24); print(struct.unpack(">I", d[20:24])[0])' "$1"; }
printf 'run,t,vram_mib,gtt_mib,rss_mib\nbase,-0.5,100,,900\nbase,0.5,4000,,950\nnew,0.5,3000,,800\nnew,0.0,2000,,700\n' > "$T/mem.csv"
fc --window 0 1 --memory "$T/mem.csv" --out "$T/mem.png" base="$T/a" new="$T/b"; rc=$?
check "--memory: a panel for VRAM and one for RSS, none for GTT, which no run has" \
    '[ $rc = 0 ] && grep -qx "memory: VRAM, RSS panels from $T/mem.csv" "$T/out" && grep -q "^chart: $T/mem.png" "$T/out"'
fc --window 0 1 --out "$T/nomem.png" base="$T/a" new="$T/b"
check "--memory: the chart is taller by its two panels" '[ $(( $(height "$T/mem.png") - $(height "$T/nomem.png") )) -gt 300 ]'
printf 'run,t,vram_mib,gtt_mib,rss_mib\nbase,0.5,4000,10,950\n' > "$T/mem1.csv"
fc --memory "$T/mem1.csv" --out "$T/mem1.png" base="$T/a" new="$T/b"; rc=$?
check "--memory: a run with no samples is said, and the chart is drawn" '[ $rc = 0 ] && grep -qx "memory: VRAM, GTT, RSS panels from $T/mem1.csv; no samples of new" "$T/out"'
printf 'run,t,vram_mib,gtt_mib,rss_mib\nold,0.5,4000,10,950\n' > "$T/memx.csv"
fc --memory "$T/memx.csv" --out "$T/x.png" base="$T/a" new="$T/b"; rc=$?
check "--memory: a run that is none of the runs given is refused, both named" \
    '[ $rc = 2 ] && grep -q "memx.csv line 2 is of run \"old\", which is none of the runs given (base, new)" "$T/err"'
printf 't,vram\n0.5,1\n' > "$T/memh.csv"
fc --memory "$T/memh.csv" --out "$T/x.png" base="$T/a"; rc=$?
check "--memory: another header is refused, both named" '[ $rc = 2 ] && grep -q "memh.csv line 1 is \"t,vram\", not the header \"run,t,vram_mib,gtt_mib,rss_mib\"" "$T/err"'
printf 'run,t,vram_mib,gtt_mib,rss_mib\nbase,0.5,lots,,\n' > "$T/memn.csv"
fc --memory "$T/memn.csv" --out "$T/x.png" base="$T/a"; rc=$?
check "--memory: a cell that is no number is refused with its line" '[ $rc = 2 ] && grep -q "memn.csv line 2 holds a cell that is no number: \"base,0.5,lots,,\"" "$T/err"'
printf 'run,t,vram_mib,gtt_mib,rss_mib\nbase,,1,,\n' > "$T/memt.csv"
fc --memory "$T/memt.csv" --out "$T/x.png" base="$T/a"; rc=$?
check "--memory: a sample with no time is refused with its line" '[ $rc = 2 ] && grep -q "memt.csv line 2 has no time" "$T/err"'
printf 'run,t,vram_mib,gtt_mib,rss_mib\nbase,0.5,1\n' > "$T/memc.csv"
fc --memory "$T/memc.csv" --out "$T/x.png" base="$T/a"; rc=$?
check "--memory: a line of 3 cells is refused, the count said" '[ $rc = 2 ] && grep -q "memc.csv line 2 has 3 cells, not 5" "$T/err"'
printf 'run,t,vram_mib,gtt_mib,rss_mib\nbase,nan,1,,\nbase,0.5,inf,,\n' > "$T/memi.csv"
fc --memory "$T/memi.csv" --out "$T/x.png" base="$T/a"; rc=$?
check "--memory: a time of nan is refused with its line" '[ $rc = 2 ] && grep -q "memi.csv line 2 holds a cell that is no finite number: \"base,nan,1,,\"" "$T/err"'
fc --memory "$T/nomem.csv" --out "$T/x.png" base="$T/a"; rc=$?
check "--memory: a file that is not there is refused by its path" '[ $rc = 2 ] && grep -q -- "--memory $T/nomem.csv: no such file" "$T/err"'
PYTHONDONTWRITEBYTECODE=1 python3 - "$HERE" "$T/mem.csv" > "$T/imp" 2>&1 <<'PY'
import importlib.util, sys
s = importlib.util.spec_from_file_location('fc', sys.argv[1] + '/frame-chart.py'); fc = importlib.util.module_from_spec(s); s.loader.exec_module(fc)
m, cols = fc.read_memory(sys.argv[2], ['base', 'new'])
print(' '.join(cols), ' '.join('%g' % x for x in m['new']['t']), ' '.join('%g' % x for x in m['new']['vram_mib']), m['base']['gtt_mib'][0])
PY
check "imported: read_memory sorts each run's samples by time, NaN for an empty cell, the measures some run has" \
    '[ "$(cat "$T/imp")" = "vram_mib rss_mib 0 0.5 2000 3000 nan" ]'
# usage: the CPU of the game and of the machine and the GPU busy, a panel each and each run's mean in the window
printf 'run,t,vram_mib,gtt_mib,rss_mib,cpu_pct,sys_cpu_pct,dev_busy_pct\nbase,0.2,100,,900,150,40,60\nbase,0.6,100,,900,250,60,80\nbase,1.5,100,,900,999,99,1\nnew,0.5,,,800,100,,90\n' > "$T/use.csv"
fc --window 0 1 --memory "$T/use.csv" --csv "$T/use-table.csv" --out "$T/use.png" base="$T/a" new="$T/b"; rc=$?
check "usage: a panel for the game's CPU, the machine's and the GPU busy, beside the memory's" \
    '[ $rc = 0 ] && grep -qx "memory: VRAM, RSS panels from $T/use.csv" "$T/out" && grep -qx "usage: CPU game, CPU machine, GPU busy panels from $T/use.csv" "$T/out"'
check "usage: the chart is taller than the memory's alone by its three panels" '[ $(( $(height "$T/use.png") - $(height "$T/mem.png") )) -gt 400 ]'
check "usage: each run's mean over the window's samples in the CSV, the 1.5 s one outside it left out, - for none" \
    '[ "$(cut -d, -f1,12- "$T/use-table.csv")" = "$(printf "run,cpu_pct,sys_cpu_pct,dev_busy_pct\nbase,200.0,50.0,70.0\nnew,100.0,-,90.0")" ]'
check "usage: the table's columns name each measure" '[ "$(grep "^run " "$T/out" | grep -o "CPU game %  CPU machine %  GPU busy %")" = "CPU game %  CPU machine %  GPU busy %" ]'
fc --window 0 1 --memory "$T/mem.csv" --csv "$T/mem-table.csv" --out "$T/mem2.png" base="$T/a" new="$T/b"
check "usage: a memory CSV of the old header draws no usage panel and adds no column" \
    '! grep -q "^usage:" "$T/out" && [ "$(head -1 "$T/mem-table.csv")" = "run,frames,seconds,fps,p50,p90,p99,p99.9,max,over50,over100" ]'
printf 'run,t,vram_mib,gtt_mib,rss_mib,cpu_pct\nbase,0.5,1,,,5\n' > "$T/usep.csv"
fc --memory "$T/usep.csv" --out "$T/x.png" base="$T/a"; rc=$?
check "usage: a header of part of the usage is refused, both headers named" \
    '[ $rc = 2 ] && grep -q "usep.csv line 1 is \"run,t,vram_mib,gtt_mib,rss_mib,cpu_pct\", not the header \"run,t,vram_mib,gtt_mib,rss_mib\" nor \"run,t,vram_mib,gtt_mib,rss_mib,cpu_pct,sys_cpu_pct,dev_busy_pct\"" "$T/err"'
PYTHONDONTWRITEBYTECODE=1 python3 - "$HERE" <<'PY' > "$T/better" 2>&1
import importlib.util, sys
s = importlib.util.spec_from_file_location('fc', sys.argv[1] + '/frame-chart.py'); fc = importlib.util.module_from_spec(s); s.loader.exec_module(fc)
print(' '.join(fc.BETTER[k] for k in fc.USE_COLS))
PY
check "usage: the table's better row says lower for the CPUs and higher for the GPU busy" '[ "$(cat "$T/better")" = "lower lower higher" ]'
fc --cap 50 --out "$T/nohist.png" base="$T/a" new="$T/b"; rc=$?
fc --cap 50 --hist --out "$T/hist.png" base="$T/a" new="$T/b"; rc2=$?
check "--hist: a histogram panel, the chart taller by it" '[ $rc = 0 ] && [ $rc2 = 0 ] && [ $(( $(height "$T/hist.png") - $(height "$T/nohist.png") )) -gt 200 ]'
check "--hist: the frames past the axis (the cap, 50 ms) counted for each run on stdout" \
    'grep -qx "histogram base: 1 of 100 frames past 50 ms, not drawn" "$T/out" && grep -qx "histogram new: 0 of 100 frames past 50 ms, not drawn" "$T/out"'
fc --hist --out "$T/hist2.png" base="$T/a"; rc=$?
check "--hist: with no --cap the axis ends at the default cap, 2.5 times p99 21.8 (54.5 ms: 54)" \
    '[ $rc = 0 ] && grep -qx "histogram base: 1 of 100 frames past 54 ms, not drawn" "$T/out"'
[ $fails = 0 ] && echo "test-frame-chart: all passed" || { echo "test-frame-chart: $fails failed"; exit 1; }
