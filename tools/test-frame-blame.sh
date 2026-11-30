#!/bin/bash
# Gate test of tools/frame-blame.py, tools/frame-stamps.py and tools/stall-sampler.py, with no game and no perf: a run made up to the
# microsecond (100 frames of 10 ms, frame 50 of 40 ms; a GPU thread that runs 5 ms a frame and 35 in the slow one; a
# main thread blocked in a queue's wait; a guest thread), the overlay layer's writes stamped late by known amounts,
# and every refusal naming what it lacks. frame-stamps.py runs for real on a file a writer fills a block at a time.
# Scratch in TEST_TMP when set, else mktemp's folder.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(if [ -n "${TEST_TMP:-}" ]; then mkdir -p "$TEST_TMP" && mktemp -d "$TEST_TMP/t.XXXXXX"; else mktemp -d; fi) || exit 1
trap '[ -n "${KEEP:-}" ] && echo "kept $T" || rm -rf "$T"' EXIT
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; printf '%s\n' "rc=$rc" "$out" | tail -8 | sed 's/^/     | /'; fail=1; fi; }
has() { grep -qF -- "$1" <<<"$2"; }

# ---- the made-up run: frames on a clock whose zero is 1000 s of CLOCK_MONOTONIC ----
R=$T/run
mkdir -p "$R/map"
python3 -I - "$R" <<'EOF'
import os, sys
R = sys.argv[1]
Z = 1_000_000_000_000  # the run clock's zero, ns
fr = [10_000] * 100
fr[49] = 40_000  # frame 50
ends = [0]
for us in fr:
    ends.append(ends[-1] + us)
with open(f"{R}/frames.txt", "w") as f:
    f.write("device, format, fps, frame_timing(us)\n")
    for us in fr:
        f.write(f"0, 0, 60.00, {us}\n")
# block writes: each lands in frame L's present (L newlines then, the header one of them), seen late by 0.3, 0, 0.5 ms
with open(f"{R}/flushes.txt", "w") as f:
    f.write(f"{Z - 5_000_000} 0 0 {Z}\n")
    for lines, size, late in ((21, 1024, 300_000), (41, 2048, 0), (61, 3072, 500_000)):
        f.write(f"{Z + ends[lines] * 1000 + late} {size} {lines} 0\n")
    f.write(f"{Z + ends[100] * 1000 + 9_000_000} 3500 101 0\n")  # the last write, at the end: every frame whole
# the window: frames that start in [0.1, 0.9) s
with open(f"{R}/window.txt", "w") as f:
    f.write("present 0 console 0 vram 0 time 0 frames 0 clock 0.1 mono 0\npresent 0 console 0 vram 0 time 0 frames 0 clock 0.9 mono 0\n")
with open(f"{R}/prog.txt", "w") as f:
    f.write("/x/scarletnx\nScarletNX test/branch 0123456\ncode /x/game_code.so\n")
with open(f"{R}/map/symtab.tsv", "w") as f:
    f.write("0000000000001000\t0000000000000100\tmain\tnx/runtime/main.c\n"
            "0000000000003000\t0000000000000200\tgpu_thread\tnx/gpu/gpu.c\n"
            "0000000000004000\t0000000000000100\ttex_check\tnx/gpu/vk/texture.c\n"
            "0000000000005000\t0000000000000100\tplat_wait_word\tnx/runtime/platform/sync.c\n"
            "0000000000005100\t0000000000000100\tgq_read_wait\tnx/gpu/gpu_queue.c\n")
with open(f"{R}/map/srcmap.tsv", "w") as f:
    f.write("gpu_thread\tnx/gpu/gpu.c\nmain\tnx/runtime/main.c\ntex_check\tnx/gpu/vk/texture.c\n"
            "plat_wait_word\tnx/runtime/platform/sync.c\ngq_read_wait\tnx/gpu/gpu_queue.c\n")
for n in ("tasks-start.txt", "tasks-end.txt"):
    with open(f"{R}/{n}", "w") as f:
        f.write("# 0\n10\tscarletnx\t0\t0\n11\tGPU\t0\t0\n12\tmain\t0\t0\n13\tguest\t0\t0\n")
def t(ns):
    return f"{ns // 1_000_000_000}.{ns % 1_000_000_000 // 1000:06d}"
sw, sm = [], []
for i in range(1, 101):
    a = Z + ends[i - 1] * 1000  # frame i's start, ns
    run = 35_000_000 if i == 50 else 5_000_000
    # GPU (11): in at the frame's start, runs, a sample 1 ms in (tex_check), out (blocked) after run
    sw.append(f"11 {t(a)}: PERF_RECORD_SWITCH IN")
    sm.append(f"scarletnx 10/11 {t(a + 1_000_000)}: 1000 cycles:u:\n\t    555500004010 tex_check (/x/scarletnx)\n\t    555500003010 gpu_thread (/x/scarletnx)\n")
    if i == 50:  # in the slow frame it waits 2 ms for a CPU midway
        sw.append(f"11 {t(a + 10_000_000)}: PERF_RECORD_SWITCH OUT preempt")
        sw.append(f"11 {t(a + 12_000_000)}: PERF_RECORD_SWITCH IN")
        run += 2_000_000
    sw.append(f"11 {t(a + run)}: PERF_RECORD_SWITCH OUT")
    # main (12): runs 1 ms, its sample in plat_wait_word under gq_read_wait, then blocked the rest of the frame
    sw.append(f"12 {t(a + 100_000)}: PERF_RECORD_SWITCH IN")
    sm.append(f"scarletnx 10/12 {t(a + 500_000)}: 1000 cycles:u:\n\t    555500005010 plat_wait_word (/x/scarletnx)\n\t    555500005110 gq_read_wait (/x/scarletnx)\n\t    555500001010 main (/x/scarletnx)\n")
    sw.append(f"12 {t(a + 1_100_000)}: PERF_RECORD_SWITCH OUT")
    # guest (13): game code, 2 ms a frame, 12 in the slow one
    sw.append(f"13 {t(a + 2_000_000)}: PERF_RECORD_SWITCH IN")
    sm.append(f"guest 10/13 {t(a + 3_000_000)}: 1000 cycles:u:\n\t    7f0000001000 fn_71001000 (/x/game_code.so)\n\t    555500001010 main (/x/scarletnx)\n")
    sw.append(f"13 {t(a + (14_000_000 if i == 50 else 4_000_000))}: PERF_RECORD_SWITCH OUT")
open(f"{R}/switches.txt", "w").write("\n".join(sw) + "\n")
open(f"{R}/perf-script.txt", "w").write("\n".join(sm) + "\n")
EOF
zstd -q --rm "$R/switches.txt" "$R/perf-script.txt"
B() { out=$(python3 -I "$TOOLS/frame-blame.py" "$@" 2>&1); rc=$?; }
cp -a "$R" "$T/keep"

B "$R"
check "the slow frame found, each main group's running ms slow and not, the one grown most, on the first line" '[ $rc = 0 ] && [ "$(head -1 <<<"$out")" = "1 slow frames of 77 (>= 15.0 ms, 1.5x the median 10.0 ms; 0.1 to 0.9 s of the run'"'"'s clock): ms a frame running, slow against the others: GPU 35.0/5.0, main 1.0/1.0, guest 12.0/2.0; grown most: GPU, +30.0 ms" ]'
check "frames.csv: frame 50 at 0.49 s, 40 ms, slow, the GPU thread 35 ms running, 2 waiting for a CPU, 3 blocked" 'grep -q "^50,0.490,40.000,1,GPU,\?" "$R/blame/frames.csv" || awk -F, -v OFS=, '"'"'NR == 1 { for (i = 1; i <= NF; i++) c[$i] = i } $1 == 50 { print $2, $3, $4, $c["GPU run_ms"], $c["GPU cpu_wait_ms"], $c["GPU blocked_ms"], $c["GPU ran"] }'"'"' "$R/blame/frames.csv" | grep -qx "0.490,40.000,1,35.00,2.00,3.00,tex_check"'
check "frames.csv: a frame not slow, the GPU thread 5 ms running and 5 blocked" 'awk -F, -v OFS=, '"'"'NR == 1 { for (i = 1; i <= NF; i++) c[$i] = i } $1 == 30 { print $4, $c["GPU run_ms"], $c["GPU blocked_ms"] }'"'"' "$R/blame/frames.csv" | grep -qx "0,5.00,5.00"'
check "the window: the 77 frames that start from 0.1 s to before 0.9 s (frame 50 is 40 ms), 11 to 87" '[ "$(sed -n "2p" "$R/blame/frames.csv" | cut -d, -f1)" = 11 ] && [ "$(tail -1 "$R/blame/frames.csv" | cut -d, -f1)" = 87 ]'
check "the zero is the earliest write's, and the spread of the late ones is said" 'grep -q "by 3 writes of frames.txt, the layer writing a block of 1024 bytes at a time: the writes put the run'"'"'s zero within 0.30 ms of each other at the median, 0.50 ms at most" "$R/blame/report.md"'
check "main blocked in the queue's wait, named by its last sample before, once a frame" 'grep -q "| main | \`plat_wait_word < gq_read_wait < main\` | 39.0 | 9.0 | 1.0 | 1.0 |" "$R/blame/report.md"'
check "blocked.csv: every row the report cuts, over the whole window too: main 39 ms in the slow frame, 9 in the others, 9.388 over all 77" 'b=$(tr -d "\r" <"$R/blame/blocked.csv") && grep -qx "main,plat_wait_word < gq_read_wait < main,9.388,1.000,39.000,1.000,8.999,1.000" <<<"$b" && grep -qx "GPU,tex_check < gpu_thread,4.935,0.987,0.000,0.000,5.000,1.000" <<<"$b" && head -1 <<<"$b" | grep -qx "group,blocked_in,ms_a_frame,times_a_frame,ms_a_slow_frame,times_a_slow_frame,ms_a_frame_others,times_a_frame_others"'
check "what ran: the GPU thread in tex_check, the guest thread in game code" 'grep -q "| GPU | \`tex_check (runtime: Vulkan renderer)\` | 100.0 | 100.0 |" "$R/blame/report.md" && grep -q "| guest | \`game code (game code)\` |" "$R/blame/report.md"'
check "the slowest frame first in its table, each main group's run/CPU wait/blocked" 'grep -A3 "^## The slowest frames" "$R/blame/report.md" | tail -1 >/dev/null; grep -q "^| 0.49 | 40.0 | 35/2/3 \`tex_check\` | 1/0/39 \`plat_wait_word\` |" "$R/blame/report.md"'
check "the sampling rate is the run's own (a sample a frame a thread here), not a fixed 199 Hz" 'grep -q "user mode, 1.0 samples a frame in the busiest thread, " "$R/blame/report.md" && ! grep -q "199 Hz" "$R/blame/report.md"'
check "blame.png is a PNG" '[ "$(head -c 8 "$R/blame/blame.png" | od -An -tx1 | tr -d " \n")" = 89504e470d0a1a0a ]'

# a line at a time: each write lands in the present of the frame it wrote, the same zero
R2=$T/lines; cp -a "$T/keep" "$R2"
python3 -I - "$R2" <<'EOF'
import sys
R = sys.argv[1]
Z = 1_000_000_000_000
ends = [0]
for i in range(100):
    ends.append(ends[-1] + (40_000 if i == 49 else 10_000))
with open(f"{R}/flushes.txt", "w") as f:
    for lines in range(2, 101, 7):
        f.write(f"{Z + ends[lines - 1] * 1000 + 100_000} {38 + 19 * (lines - 1)} {lines} 0\n")
EOF
B "$R2"
check "a layer that writes a line at a time: the frame it wrote, the same answer" '[ $rc = 0 ] && has "GPU 35.0/5.0, main 1.0/1.0, guest 12.0/2.0" "$out" && grep -q "the layer writing a line at a time: the writes put the run'"'"'s zero within 0.00 ms" "$R2/blame/report.md"'

# a freeze: frames 60 to 75 presented (the runtime's redraws) while the GPU thread and main ran nothing
R8=$T/frozen; cp -a "$T/keep" "$R8"
zstdcat "$R8/switches.txt.zst" | python3 -I -c '
import sys
Z, a, b = 1_000_000_000_000, 0.62, 0.78  # frame 60 starts at 0.62 s (frame 50 is 40 ms), frame 75 ends at 0.78 s
for line in sys.stdin:
    tid, t = line.split()[0], float(line.split()[1].rstrip(":")) - Z / 1e9
    if tid in ("11", "12") and a <= t < b:
        continue
    sys.stdout.write(line)' | zstd -q -o "$R8/switches.new" && mv "$R8/switches.new" "$R8/switches.txt.zst"
B "$R8"
check "a freeze: the stretch the GPU thread and main ran nothing in, said on the first line and in its table" '[ $rc = 0 ] && has "; frozen 0.2 s in 1 stretches over 100 ms (16 of the frames presented were redraws while GPU and main ran nothing)" "$out" && grep -q "^| 0.62 | 0.78 | 160 | 16 |$" "$R8/blame/report.md"'

# refusals
R3=$T/r3; cp -a "$T/keep" "$R3"; rm "$R3/switches.txt.zst"
B "$R3"
check "no switches.txt.zst: refused, naming it" '[ $rc = 1 ] && has "$R3 has no switches.txt.zst" "$out"'
R4=$T/r4; cp -a "$T/keep" "$R4"; printf '999 0 0 0\n1000 3500 101 0\n' >"$R4/flushes.txt"
B "$R4"
check "no write made while frames were drawn: refused, the counts said" '[ $rc = 1 ] && has "no write of frames.txt made while frames were drawn (2 writes, 100 frames): no frame can be placed" "$out"'
R5=$T/r5; cp -a "$T/keep" "$R5"; sed -i 's/clock 0.1/clock 5/; s/clock 0.9/clock 6/' "$R5/window.txt"
B "$R5"
check "a window past the run: refused, its seconds and the run's said" '[ $rc = 1 ] && has "no frame starts between 5 and 6 s of the run'"'"'s clock (1.0 s in all)" "$out"'
R6=$T/r6; cp -a "$T/keep" "$R6"; zstdcat "$R6/switches.txt.zst" | head -0 | zstd -q -f -o "$R6/switches.txt.zst"
B "$R6"
check "a perf run with no switch events: refused, saying why" '[ $rc = 1 ] && has "holds no switch event: perf recorded without --switch-events" "$out"'
R7=$T/r7; cp -a "$T/keep" "$R7"; sed -i '3s/.*/0, 0, fast, x/' "$R7/frames.txt"
B "$R7"
check "a frames.txt line that is no frame: refused, the line named" '[ $rc = 1 ] && has "frames.txt line 3 is not a frame" "$out"'
B
check "no RUN: the usage, exit 2" '[ $rc = 2 ] && has "frame-blame.py RUN" "$out"'

# ---- frame-stamps.py on a file a writer fills a block at a time (as C's stdio does), then wait on its clock ----
S=$T/stamps
mkdir -p "$S"
python3 -I "$TOOLS/frame-stamps.py" "$S/frames.txt" "$S/flushes.txt" & st=$!
python3 -I - "$S/frames.txt" <<'EOF' &
import os, sys, time
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
buf = b"device, format, fps, frame_timing(us)\n"
for i in range(400):  # 400 frames of 5 ms, a write each 1024 bytes, as a stdio buffer does
    time.sleep(0.005)
    buf += b"0, 0, 200.00, 5000\n"
    if len(buf) >= 1024:
        os.write(fd, buf[:1024]); buf = buf[1024:]
os.write(fd, buf)
time.sleep(1)
EOF
wr=$!
out=$(python3 -I "$TOOLS/frame-stamps.py" wait "$S/frames.txt" "$S/flushes.txt" 1.5 --pid $wr 2>&1); rc=$?
check "wait: ends when the run's clock reaches 1.5 s, saying it with the monotonic time" '[ $rc = 0 ] && [[ $out =~ ^clock\ 1.5\ mono\ [0-9]+$ ]]'
out=$(python3 -I "$TOOLS/frame-stamps.py" wait "$S/frames.txt" "$S/flushes.txt" 60 --pid $wr 2>&1); rc=$?
check "wait: a writer that ends first fails it, its frames and clock said" '[ $rc = 1 ] && has "pid $wr ended before the run'"'"'s clock reached 60 s: 400 frames in $S/frames.txt, the clock at" "$out"'
kill $st; wait $st
check "stamps: one line a write, sizes in 1024-byte blocks while frames were drawn, the newlines counted" '[ "$(awk "\$2 > 0 && \$2 % 1024" "$S/flushes.txt" | wc -l)" -le 1 ] && [ "$(awk "\$2 > 0" "$S/flushes.txt" | wc -l)" -ge 7 ] && [ "$(tail -1 "$S/flushes.txt" | cut -d" " -f3)" = 401 ]'
out=$(python3 -I "$TOOLS/frame-stamps.py" "$S/a" "$S/b" --pid x 2>&1); rc=$?
check "stamps: a --pid that is no number is refused" '[ $rc = 2 ] && has "--pid x is not a process number" "$out"'
# ---- a ScarletNX run folder: no overlay layer, the frames from the game log's perf lines (runlog.py) ----
S=$T/snx
cp -a "$T/keep" "$S" && rm -f "$S/frames.txt" "$S/flushes.txt" "$S/window.txt"
python3 -I - "$S" <<'EOF'
import sys
S = sys.argv[1]
Z = 1_000_000_000_000
fr = [10_000] * 100
fr[49] = 40_000
ends = [0]
for us in fr:
    ends.append(ends[-1] + us)
# a perf line at 0, 20, 40, 60, 80 and 100 presents, each seen 0.2 ms after the present, other lines between
log, st, size = [], [], 0
for n in (0, 20, 40, 60, 80, 100):
    for line in ("vulkan: a line between\n", f"perf: 50.0 frames a second over 5.0 s ({n} shown in all)\n"):
        size += len(line.encode())
        log.append(line)
    st.append(f"{Z + ends[n] * 1000 + 200_000} {size} {len(log)} 0\n")
open(f"{S}/game.log", "w").write("".join(log))
open(f"{S}/log-stamps.txt", "w").write("".join(st))
EOF
B "$S"
check "a run folder with no frames.txt: the frames from the game log, the source said on stdout and in the report" '[ $rc = 0 ] && has "Frame source: the game log'"'"'s perf: lines (6 placed on CLOCK_MONOTONIC by log-stamps.txt, about 5 s apart)" "$out" && grep -q "Frame source: the game log" "$S/blame/report.md"'
check "the game log: frames 41 to 60 are equal parts of their window (230 ms over 20), no window.txt: every frame" 'grep -q "^41,0.400,11.500,0," "$S/blame/frames.csv" && [ "$(tail -n +2 "$S/blame/frames.csv" | wc -l)" = 100 ]'
S2=$T/snx2
cp -a "$T/keep" "$S2" && rm -f "$S2/frames.txt" "$S2/flushes.txt" "$S2/window.txt"
B "$S2"
check "a run folder with neither frames.txt nor game.log is refused, naming both" '[ $rc = 1 ] && has "has neither frames.txt (the overlay layer" "$out" && has "nor game.log and log-stamps.txt" "$out"'
printf 'perf: 50.0 frames a second over 5.0 s (10 shown in all)\n' > "$S2/game.log"
echo "1000 60 1 0" > "$S2/log-stamps.txt"
B "$S2"
check "a game log with one perf line placed is refused, saying two are needed" '[ $rc = 1 ] && has "1 perf lines, 1 of them placed by" "$out" && has "two are needed" "$out"'

# ---- stall-sampler.py on a made-up /proc: a thread in D on a ZFS read that takes major faults while no frame comes ----
F=$T/fp
mkdir -p "$F/proc/77/task/11" "$F/proc/77/task/12"
st() { # TID NAME STATE MAJFLT: a stat line, fields as the kernel writes them (majflt the 12th, utime and stime 14 and 15)
    printf '%s (%s) %s 1 1 1 0 -1 0 0 0 %s 0 5 5 0 0 20 0 2 0 1\n' "$1" "$2" "$3" "$4" >"$F/proc/77/task/$1/stat"
}
st 11 GPU S 0; echo futex_do_wait >"$F/proc/77/task/11/wchan"; st 12 guest S 0; echo futex_do_wait >"$F/proc/77/task/12/wchan"
: >"$F/frames.txt"
python3 -I "$TOOLS/stall-sampler.py" 77 "$F/frames.txt" "$F/stalls.txt" --gap 40 --every 5 --proc "$F/proc" & sp=$!
for i in 1 2 3 4 5; do echo x >>"$F/frames.txt"; sleep 0.01; done
st 12 guest D 3; echo __cv_wait_idle >"$F/proc/77/task/12/wchan"
sleep 0.3
st 12 guest D 8
sleep 0.05
echo x >>"$F/frames.txt"
rm -r "$F/proc/77" # the game ends with that frame, before the gap could open another stall
wait $sp; rc=$?
out=$(cat "$F/stalls.txt")
check "stall-sampler: a stall opened after no frame for 40 ms and closed by the next, its threads read" '[ $rc = 0 ] && grep -q "^stall 1 mono [0-9]* [0-9]* ms [0-9.]* looks [0-9]*$" "$F/stalls.txt"'
check "stall-sampler: the thread in D named with its kernel wait and its major faults over the stall" 'grep -qE "^  12 guest: D __cv_wait_idle x [0-9]+(, S futex_do_wait x [0-9]+)?; majflt \+5; cpu \+0 ms$" "$F/stalls.txt"'
check "stall-sampler: a thread only asleep is left out of a stall, and the totals and count close the file" '! grep -q "^  11 " "$F/stalls.txt" && grep -q "^total guest: D __cv_wait_idle x " "$F/stalls.txt" && tail -1 "$F/stalls.txt" | grep -qx "stalls 1"'
out=$(python3 -I "$TOOLS/stall-sampler.py" 77 a b --gap x 2>&1); rc=$?
check "stall-sampler: a --gap that is no number is refused, naming it" '[ $rc = 2 ] && has "--gap x is not a number of milliseconds" "$out"'
out=$(python3 -I "$TOOLS/stall-sampler.py" 77 a b --fast 1 2>&1); rc=$?
check "stall-sampler: an unknown option is refused, naming it" '[ $rc = 2 ] && has "unknown option --fast" "$out"'
[ "$fail" = 0 ] && echo "test-frame-blame: all ok" || { echo "test-frame-blame: FAILED"; exit 1; }
