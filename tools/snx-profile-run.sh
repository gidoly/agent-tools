#!/bin/bash
# snx-profile-run.sh RUN [--freq HZ] [--runtime PATH] [--code PATH] [--src DIR] [--buildid-dir DIR] -- CMD...
# One ScarletNX game command under perf, into the run folder RUN (tools/README.md, "A ScarletNX run folder"), then its
# analysis, so that fgx.py, frame-blame.py, timeline.py and thread-occupancy.py read it.
#
# Record: perf record -k CLOCK_MONOTONIC --switch-events --call-graph dwarf,16384 -e cycles:u -F HZ (499 by default)
# around CMD from its start, its stdout and stderr in RUN/game.log, and frame-stamps.py on game.log (RUN/log-stamps.txt:
# when each write landed, which places the runtime's "perf:" lines on perf's clock). Before the run: RUN/meta.txt (the
# command, the date, kernel, CPU, governor, load average) and RUN/prog.txt (the runtime and, when there is one, its
# game code); the runtime goes into perf's build-id cache (perf buildid-cache -a, in --buildid-dir when given), so a
# later copy of another runtime to its path does not take its symbols away.
#
# --runtime  the runtime binary (default: CMD's first word, found on PATH); --code its game module (default:
#            RUNTIME_code.so beside it, when it is there); --src the ScarletNX checkout for fgx.py srcmap (default
#            none: the symbol table alone); --buildid-dir perf's build-id cache (default perf's, ~/.debug).
#
# Analysis, each step said in RUN/analyze.txt and none stops the others: perf-script.txt.zst (fgx.py's fields),
# switches.txt.zst (switch and task events, the comm events among them), map/ (fgx.py srcmap), fgx/ (fgx.py report with no /proc files),
# blame/ (frame-blame.py, when game.log has two perf lines or more). The exit code is CMD's; 2 on a bad argument, 1
# when RUN already holds a perf.data or perf cannot record.
set -u
T=$(dirname "$(readlink -f "$0")")
usage() { sed -n '2p' "$0" | sed 's/^# /usage: /' >&2; exit 2; }
die() { echo "snx-profile-run.sh: $1" >&2; exit "${2:-2}"; }
[ $# -ge 1 ] || usage
RUN=$1; shift
FREQ=499 RT= CODE= SRC= BID=
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    case $1 in
        --freq|--runtime|--code|--src|--buildid-dir)
            [ $# -ge 2 ] || die "$1 needs a value"
            case $1 in --freq) FREQ=$2 ;; --runtime) RT=$2 ;; --code) CODE=$2 ;; --src) SRC=$2 ;; --buildid-dir) BID=$2 ;; esac
            shift 2 ;;
        --*) die "unknown option $1 (--freq, --runtime, --code, --src, --buildid-dir, then -- CMD...)" ;;
        *) die "no -- before the command" ;;
    esac
done
[ "${1:-}" = "--" ] || die "no -- before the command"
shift
[ $# -ge 1 ] || die "no command after --"
[[ $FREQ =~ ^[1-9][0-9]*$ ]] || die "--freq $FREQ is not a whole number of samples a second"
[ -z "$RT" ] && RT=$(type -P -- "$1")
[ -n "$RT" ] && [ -f "$RT" ] || die "the runtime ${RT:-$1} is not a file (give --runtime)"
RT=$(readlink -f "$RT")
[ -z "$CODE" ] && [ -f "${RT}_code.so" ] && CODE=${RT}_code.so
[ -z "$CODE" ] || [ -f "$CODE" ] || die "--code $CODE is not a file"
[ -z "$SRC" ] || [ -d "$SRC/src" ] || die "--src $SRC has no src folder"
[ -e "$RUN/perf.data" ] && die "$RUN already holds a perf.data: give a new folder" 1
command -v perf >/dev/null || die "perf is not on PATH" 1
mkdir -p "$RUN" || die "cannot make $RUN" 1
RUN=$(readlink -f "$RUN")
PERF=(perf)
[ -n "$BID" ] && { mkdir -p "$BID" && PERF=(perf --buildid-dir "$(readlink -f "$BID")"); }

{
    echo "command: $*"
    echo "date: $(date -Is)"
    echo "kernel: $(uname -sr)"
    echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')"
    echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
    echo "load: $(cut -d' ' -f1-3 /proc/loadavg)"
    echo "perf: $(perf --version) at $FREQ Hz, paranoid $(cat /proc/sys/kernel/perf_event_paranoid)"
} >"$RUN/meta.txt"
{ echo "$RT"; [ -n "$CODE" ] && echo "code $CODE"; } >"$RUN/prog.txt"
# perf buildid-cache -a hard-links the file where it can. A later cp of another build into the same path writes into
# that inode, and the cache entry then holds the other build. So cache a copy that this run owns (a reflink where the
# file system has them, so the copy costs no space there).
CACHED="$RUN/runtime.$(basename "$RT")"
cp --reflink=auto "$RT" "$CACHED" || die "cannot copy $RT to $CACHED"
if "${PERF[@]}" buildid-cache -a "$CACHED" 2>"$RUN/buildid.err"; then
    echo "buildid-cache: $RT added, as its copy $CACHED" >>"$RUN/meta.txt"
else
    echo "buildid-cache: $RT not added: $(head -1 "$RUN/buildid.err")" >>"$RUN/meta.txt"
fi

python3 -I "$T/frame-stamps.py" "$RUN/game.log" "$RUN/log-stamps.txt" & stamper=$!
"${PERF[@]}" record -q -k CLOCK_MONOTONIC --switch-events --call-graph dwarf,16384 -e cycles:u -F "$FREQ" \
    -o "$RUN/perf.data" -- "$@" >"$RUN/game.log" 2>&1
rc=$?
sleep 0.05  # frame-stamps.py looks every millisecond: its last look after the last write
kill -TERM "$stamper" 2>/dev/null
wait "$stamper" 2>/dev/null
echo "exit: $rc" >>"$RUN/meta.txt"
if [ ! -s "$RUN/perf.data" ]; then
    echo "snx-profile-run.sh: perf recorded nothing (exit $rc): see the end of $RUN/game.log" >&2
    exit 1
fi

# analysis, each step said and none stops the others
step() { # step NAME CMD...: runs CMD, says in analyze.txt how it ended
    local name=$1; shift
    if "$@" >"$RUN/analyze-$name.log" 2>&1; then
        echo "$name: ok" >>"$RUN/analyze.txt"
    else
        echo "$name: failed: $(tail -1 "$RUN/analyze-$name.log")" >>"$RUN/analyze.txt"
    fi
}
: >"$RUN/analyze.txt"
script_fields() { "${PERF[@]}" script -i "$RUN/perf.data" -F comm,pid,tid,time,period,event,ip,sym,dso 2>/dev/null | zstd -q -o "$RUN/perf-script.txt.zst" -f; }
script_switches() {
    "${PERF[@]}" script -i "$RUN/perf.data" -F tid,time --show-switch-events --show-task-events \
        2>/dev/null | grep -F PERF_RECORD_ | zstd -q -o "$RUN/switches.txt.zst" -f
}
step perf-script script_fields
step switches script_switches
step srcmap python3 -I "$T/fgx.py" srcmap "$RT" "${SRC:-$RUN/map}" "$RUN/map"
presents=$(grep -o '([0-9]* shown in all)' "$RUN/game.log" | tail -1 | tr -dc 0-9)
prog=$(basename "$RT")${CODE:+=$(basename "$CODE")}
step fgx python3 -I "$T/fgx.py" report "$prog" "$RUN/map" "$RUN/perf-script.txt.zst" - - "${presents:-1}" "$RUN/fgx"
if [ "$(grep -c '^perf: .* shown in all)' "$RUN/game.log")" -ge 2 ]; then
    step frame-blame python3 -I "$T/frame-blame.py" "$RUN"
else
    echo "frame-blame: not run: game.log has fewer than two perf lines (the runtime writes one every 5 s with --stats=1)" \
        >>"$RUN/analyze.txt"
fi
cat "$RUN/analyze.txt"
exit $rc
