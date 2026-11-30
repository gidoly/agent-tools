#!/bin/bash
# Gate test of machine-lock, in private lock folders: shared builds overlap, a measurement excludes them, a gpu
# run takes the GPU lock exclusive and then the CPU lock shared, holding nothing while it waits for the GPU, status names the label and the level, the exit status
# passes through, what a command leaves running behind it does not keep its lock, the levels order who waits, and
# busy, notice and hold give a background job (root's backup pull) what it waits for and a lock it can hold, an
# exclusive wait that shared holders keep out past LOCK_PATIENCE stops holding the builds back, and at most
# LOCK_BUILD_SLOTS builds run at once, the others waiting by level, a count lock.sh slots changes while they wait, and a
# build that has not started waits while a GPU request labelled "$LOCK_WATCHED..." ("a person watches" by default) holds or waits. No network, about
# 13 s. LOCK_SH=FILE runs the cases against another lock.sh (a mutant, a slowed copy).
set -u
export LC_ALL=C
# Run under lock.sh itself, as every test is: the label and level it was given are not the cases'.
unset LOCK_LABEL LOCK_PRIORITY LOCK_PATIENCE LOCK_RETRY LOCK_DRAIN LOCK_LOAD_WAIT LOCK_BUILD_SLOTS
# The cases but split's run with no CPUs split (both lists empty): builds take the CPU lock shared, as before the split
export LOCK_MEASURE_CPUS= LOCK_BUILD_CPUS=
L=${LOCK_SH:-$(dirname "$(readlink -f "$0")")/lock.sh}
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }

# Each case runs in a lock folder of its own (CLAUDE_LOCK_DIR), all cases at once. Every request has a timeout, so a
# broken rule (two requests that give way to each other) fails instead of hanging; the order of events is read from
# the times the commands write. No case leans on how long lock.sh takes to get anywhere: under a load of 35 to 47 it
# took longer than the 0.4 s the cases once slept. A holder runs until its go file appears (hold_until, go), and a
# request is followed in the kernel's view of the locks (inkernel) or in status before the next step.
lk() { timeout 30 bash "$L" "$@"; }
stamp() { echo "date +%s.%N > '$T/$1'"; } # NAME: a command that writes the time to T/NAME
before() { # A B: the time in T/A is before the one in T/B. awk compares the seconds, then the nanoseconds: a double
    # holds no 19 digits, and bc is not on every machine
    [ -s "$T/$1" ] && [ -s "$T/$2" ] && awk -v a="$(cat "$T/$1")" -v b="$(cat "$T/$2")" 'BEGIN { split(a, x, "."); split(b, y, ".")
        exit !(x[1] + 0 < y[1] + 0 || (x[1] + 0 == y[1] + 0 && x[2] + 0 < y[2] + 0)) }'
}
wait_for() { # CONDITION: up to 20 s for it to hold
    local end=$((SECONDS + 20))
    until eval "$1"; do
        [ "$SECONDS" -lt "$end" ] || { echo "FAIL timed out waiting for: $1"; return 1; }; sleep 0.05
    done
}
# NAME: a command that writes T/NAME once it runs, runs until T/NAME.go is there, then writes the time to T/NAME.end
hold_until() { echo "touch '$T/$1'; until [ -e '$T/$1.go' ]; do sleep 0.05; done; $(stamp "$1.end")"; }
go() { touch "$T/$1.go"; } # NAME: lets hold_until NAME end
# status, line and busy read /proc/locks, and a read of it while other locks come and go (the other cases', another
# run's) can miss a line or give one twice: what they must show is read again, up to 20 s, until it is there
seen() { # CMD REGEX [LOCK]: lock.sh's CMD prints a line that matches REGEX, under status's LOCK (CPU or GPU) if given
    local cmd=$1 re=$2 lock=${3:-}
    if [ -n "$lock" ]; then
        wait_for "lk \$cmd 2>&1 | awk -v s=\"\$lock:\" '\$0 == s { on = 1; next } /^[^ ]/ { on = 0 } on' | grep -qE -- \"\$re\""
    else
        wait_for "lk \$cmd 2>&1 | grep -qE -- \"\$re\""
    fi
}
only() { local cmd=$1 want=$2; wait_for "[ \"\$(lk \$cmd 2>&1)\" = \"\$want\" ]"; } # CMD TEXT: CMD prints TEXT alone
nomarks() { [ -z "$(find "$T/who" "$T/prio" -type f)" ]; }
state_of() { # LABEL: the state in its CPU mark (yields, asks, defers) of the request in T that registered LABEL
    local f l k lv s st
    for f in "$T"/who/*; do
        read -r l 2>/dev/null < "$f" && [ "$l" = "$1" ] || continue
        read -r k lv s st l 2>/dev/null < "$T/prio/${f##*/}.cpu" && echo "$st"; return 0
    done
}
is_state() { [ "$(state_of "$1")" = "$2" ]; } # LABEL STATE
slot_state() { # LABEL: the state in its build slot mark (waits, yields, holds) of the request in T that registered LABEL
    local f l k lv s st
    for f in "$T"/who/*; do
        read -r l 2>/dev/null < "$f" && [ "$l" = "$1" ] || continue
        read -r k lv s st l 2>/dev/null < "$T/prio/${f##*/}.slot" && echo "$st"; return 0
    done
}
in_line() { case $(slot_state "$1") in waits|yields) return 0 ;; esac; return 1; } # LABEL: it waits for a build slot
slot_is() { [ "$(slot_state "$1")" = "$2" ]; } # LABEL STATE
bwait_of() { # LABEL: the time in the mark (prio/PID.bwait) of the request in T that registered LABEL, while it waits for
    # measurements; nothing once it has none
    local f l
    for f in "$T"/who/*; do
        read -r l 2>/dev/null < "$f" && [ "$l" = "$1" ] || continue
        cat "$T/prio/${f##*/}.bwait" 2>/dev/null; return 0
    done
}
xfield() { # N: field N of the CPU mark of the exclusive request that waits in T: 4 its state, 6 when it asked, 7 when it
    # deferred, 8 when it may ask again, 9 its patience (microseconds)
    awk -v n="$1" '$1 == "exclusive" { print $n; exit }' "$T"/prio/*.cpu 2>/dev/null
}
past() { [ "$(date +%s%N)" -gt $(($1 * 1000 + ${2:-0} * 1000000)) ]; } # US [MS]: the clock is MS past the epoch US
# The patience cases have a window: a build must start, and give way, before a LOCK_PATIENCE runs out. With eight runs
# of this test at once at a load of 45, a build did not get to give way within a 3 s one, and the 30 s timeouts ended
# holders mid-case; so the window is ten times the longest of three build starts timed here and now, 3 s at least,
# and the requests that live through a case get 120 s before their timeout
patience_for() { # in pmin the minutes of a LOCK_PATIENCE ten times the longest of three build starts, 0.05 at least
    local i s ms=0 d
    for i in 1 2 3; do
        s=$(date +%s%N); lk build true; d=$((($(date +%s%N) - s) / 1000000)); [ "$d" -gt "$ms" ] && ms=$d
    done
    pmin=$(LC_ALL=C awk -v ms="$ms" 'BEGIN { m = ms * 10 / 60000; printf "%.4f", (m < 0.05 ? 0.05 : m) }')
}
lkl() { timeout 120 bash "$L" "$@"; }
defers_by() { # LABEL: until the exclusive request in T that registered LABEL defers, up to 20 s past the time its mark
    # says its LOCK_PATIENCE runs out (when it asked, field 6, and its patience, field 9). The patience is ten build
    # starts, and a defer comes one start, the patience and a turn of its loop after the request: on a 4-CPU runner with
    # every case at once, starts of 1.5 to 1.8 s made it 0.25 to 0.30 min, and a fixed 20 s from the request ran out
    # first (2 CI runs). Until it has a mark, 20 s
    local end=$((SECONDS + 20)) a p
    until is_state "$1" defers; do
        a=$(xfield 6) p=$(xfield 9)
        if [[ $a =~ ^[0-9]+$ && $p =~ ^[0-9]+$ ]]; then
            past $((a + p)) 20000 || { sleep 0.05; continue; }
        elif [ "$SECONDS" -lt "$end" ]; then sleep 0.05; continue; fi
        echo "FAIL timed out waiting for '$1' to defer (asked ${a:-?} us, patience ${p:-?} us, now $(date +%s%6N) us)"
        return 1
    done
}
seen_all() { # CMD REGEX...: an output of lock.sh's CMD, read again for up to 20 s, that matches every REGEX; the last
    # one read is printed when none does
    local cmd=$1 out re miss end=$((SECONDS + 20)); shift
    while :; do
        out=$(lk "$cmd" 2>&1); miss=
        for re; do grep -qE -- "$re" <<<"$out" || { miss=$re; break; }; done
        [ -z "$miss" ] && return 0
        if [ "$SECONDS" -ge "$end" ]; then
            echo "FAIL timed out waiting for $cmd to show: $miss"; printf '%s\n' "$out" | sed 's/^/     | /'; return 1
        fi
        sleep 0.05
    done
}
inkernel() { # LOCK HOW KIND: how many hold (HOLDS) or wait for (waits) T's LOCK (cpu or gpu) as KIND (READ, WRITE)
    [ -e "$T/$1.lock" ] || { echo 0; return; }
    local m; m=$(findmnt -no MAJ:MIN -T "$T/$1.lock" | tr -d ' ') # the superblock's device, as lock.sh's key
    awk -v k="$(printf '%02x:%02x:%s' "${m%:*}" "${m#*:}" "$(stat -L -c %i "$T/$1.lock")")" -v how="$2" -v t="$3" '
        ($2 == "->") == (how == "waits") && ($2 == "->" ? $5 : $4) == t && ($2 == "->" ? $7 : $6) == k { n++ }
        END { print n + 0 }' /proc/locks
}

case_before() { # before, which reads the order of events in every case, compares the times exactly, with no bc
    mkdir -p "$T/who" "$T/prio" # no lock.sh runs here, and the check after each case reads them
    echo 1796000000.000000001 > "$T/t1"; echo 1796000000.000000002 > "$T/t2"; echo 1795999999.999999999 > "$T/t0"
    check "before: one nanosecond apart, in order" "before t1 t2 && before t0 t1"
    check "before: not out of order, and not equal" "! before t2 t1 && ! before t1 t1 && ! before t1 t0"
}

case_share() { # shared builds overlap, a measurement excludes them
    lk build sh -c "$(hold_until a)" &
    wait_for "[ -e '$T/a' ]"
    lk build sh -c "$(stamp b1)"; rc=$? # were the lock not shared, this one would wait for a build nothing lets go
    go a; wait
    check "two builds share the CPU lock (the second ran while the first held it, exit $rc)" "[ $rc = 0 ] && before b1 a.end"
    LOAD_MAX=1000 lk measure sh -c "$(hold_until m)" &
    wait_for "[ -e '$T/m' ]"
    lk build sh -c "$(stamp b2)" &
    wait_for "[ \$(inkernel cpu waits READ) = 1 ]"
    go m; wait
    check "a build waits for a measurement" "before m.end b2"
}

case_gpu_basic() { # a gpu run takes the CPU lock shared and the GPU lock exclusive; status and line name it
    LOCK_LABEL="the gpu one" lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    check "status shows the GPU lock held exclusive by its label" "seen status 'HOLDS  exclusive.*the gpu one' GPU"
    check "status shows the CPU lock held shared by the gpu run" "seen status 'HOLDS  shared.*the gpu one' CPU"
    check "line names both holders by label, the GPU one as exclusive" "only line 'cpu the gpu one | gpu the gpu one x'"
    lk gpu sh -c "$(stamp b)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    go g; wait
    check "a second gpu run waits for the first" "before g.end b"
}

case_yield() {
    # A measurement waiting for the exclusive lock goes before the builds that ask after it: flock alone hands each new
    # shared lock out at once, and on 2026-11-03 two measurements waited over two hours behind a stream of builds
    lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOAD_MAX=1000 lk measure sh -c "$(stamp m)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    LOCK_LABEL="the late build" lk build sh -c "$(stamp b)" &
    check "status lists the build that yields to the measurement" \
        "wait_for \"lk status | grep -A6 '^CPU:' | grep -q 'yields .*the late build'\""
    go h; wait
    check "a build that asks after a waiting measurement runs after it" "before m b"
    check "no yield mark is left behind" "[ -z \"\$(find '$CLAUDE_LOCK_DIR/who' '$CLAUDE_LOCK_DIR/prio' -type f)\" ]"
}

case_misc() { # the exit status, an unknown mode, status and line with nobody there
    lk build sh -c 'exit 7'; rc=$?
    check "the command's exit status comes back (7)" "[ $rc = 7 ]"
    m=$(env -u MACHINE_LOCK_MODE timeout 30 bash "$L" build sh -c 'echo "$MACHINE_LOCK_MODE"')
    check "the command sees the lock it runs under (MACHINE_LOCK_MODE=build)" "[ '$m' = build ]"
    m=$(MACHINE_LOCK_MODE=gpu timeout 30 bash "$L" build sh -c 'echo "$MACHINE_LOCK_MODE"')
    check "an outer lock's mode is kept (gpu)" "[ '$m' = gpu ]"
    lk nope >/dev/null 2>&1; rc=$?
    check "an unknown mode is refused (2)" "[ $rc = 2 ]"
    check "no label is left behind" "wait_for nomarks"
    check "status exits 0 with nothing to clean" "bash '$L' status >/dev/null"
    check "line says free when nobody holds" "[ \"\$(bash '$L' line)\" = 'cpu free | gpu free' ]"
}

case_leftover() {
    # What a command leaves running (a server it started, a daemon) must not keep the lock once the command returns: on
    # 2026-10-18 a test server started under `lock.sh build` held the CPU lock for an hour, and every measure waited.
    # The leftovers live until the case ends: a lock one of them kept is never given, and the request times out (124)
    leftover() {
        echo "(until [ -e '$T/left.go' ]; do sleep 0.05; done) >/dev/null 2>&1 & echo \$! >> '$CLAUDE_LOCK_DIR/leftovers'"
    }
    lk build bash -c "$(leftover)"
    LOAD_MAX=1000 lk measure true; rc=$?
    check "what a build leaves running does not keep the CPU lock (measure: $rc)" "[ $rc = 0 ]"
    lk gpu bash -c "$(leftover)"
    lk gpu true; rc=$?
    check "what a gpu run leaves running does not keep the GPU lock (gpu: $rc)" "[ $rc = 0 ]"
    LOAD_MAX=1000 lk measure true; rc=$?
    check "what a gpu run leaves running does not keep the CPU lock (measure: $rc)" "[ $rc = 0 ]"
    LOAD_MAX=1000 lk measure bash -c "$(leftover)"
    lk build true; rc=$?
    check "what a measurement leaves running does not keep the CPU lock (build: $rc)" "[ $rc = 0 ]"
    check "the leftovers were still running then" "[ \$(xargs -n1 kill -0 < '$CLAUDE_LOCK_DIR/leftovers' 2>&1 | wc -l) = 0 ] && [ \$(wc -l < '$CLAUDE_LOCK_DIR/leftovers') = 3 ]"
    touch "$T/left.go"
}

case_fd() {
    # A lock taken on a descriptor is listed under the flock that took it, gone by then: the holder is found by its open
    # file, and among the processes that have the file open (an older one first) it is the one whose descriptor holds it
    runs_as() { [ "$(tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline" | cut -d' ' -f1)" = "$2" ]; } # PID NAME
    ( exec 8> "$CLAUDE_LOCK_DIR/cpu.lock"; exec -a openonly sleep 60 ) & p1=$!
    wait_for "runs_as $p1 openonly"
    ( exec 8> "$CLAUDE_LOCK_DIR/cpu.lock"; flock -x 8; exec -a heldbyfd sleep 60 ) & p2=$!
    wait_for "runs_as $p2 heldbyfd"
    ( exec 8> "$CLAUDE_LOCK_DIR/cpu.lock"; flock -x 8; exec -a waitsbyfd sleep 0.1 ) &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    check "a lock held on a descriptor is named by its holder" "only line 'cpu heldbyfd x +1 | gpu free'"
    check "status names a lock held on a descriptor by its holder's pid and level, not the kernel's command line" \
        "seen status 'HOLDS  exclusive medium pid [0-9]+ +heldbyfd' CPU"
    kill "$p2" "$p1"; wait
}

case_superblock() { # a lock file's key is the device of its file system's superblock, as findmnt gives it, not stat's
    # st_dev: btrfs gives each subvolume a device of its own, and no lock in a lock folder there was found. A findmnt
    # that names another device than stat's, and a /proc/locks that names a holder on it, stand for one
    local p
    mkdir -p "$T/bin"; : > "$T/cpu.lock"
    printf '#!/bin/sh\necho " 0:99 "\n' > "$T/bin/findmnt"; chmod +x "$T/bin/findmnt"
    ( exec -a sbholder sleep 60 ) & p=$!
    wait_for "[ \"\$(tr '\\0' ' ' < /proc/$p/cmdline 2>/dev/null)\" = 'sbholder 60 ' ]"
    printf '1: FLOCK  ADVISORY  WRITE %s 00:63:%s 0 EOF\n' "$p" "$(stat -c %i "$T/cpu.lock")" > "$T/locks"
    out=$(PATH="$T/bin:$PATH" LOCK_PROC_LOCKS="$T/locks" lk line 2>&1)
    check "a holder that /proc/locks names on the superblock's device (00:63, findmnt 0:99) is found: $out" \
        "[ \"\$out\" = 'cpu sbholder x | gpu free' ]"
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/findmnt"
    out=$(PATH="$T/bin:$PATH" lk line 2>&1); rc=$?
    check "a findmnt that gives no device stops the call (exit $rc), named: $out" \
        "[ $rc = 2 ] && grep -q \"findmnt -no MAJ:MIN -T '$T' gave '', not the device\" <<<\"\$out\""
    kill "$p"; wait
}

case_misread() { # a read of /proc/locks that misses a line hides no holder: the kernel gives it a page at a time, and a
    # lock that comes or goes moves the lines after it, so a held lock was missing from 1 read in 30230 beside a test
    # run (a measurement then saw its blocker gone and asked again too early). Here a fifo stands for /proc/locks, and
    # every second read of it misses the line of the GPU lock's holder
    local p f m k full
    : > "$T/gpu.lock"; mkfifo "$T/locks"
    ( exec -a missedholder sleep 60 ) & p=$!
    wait_for "[ \"\$(tr '\\0' ' ' < /proc/$p/cmdline 2>/dev/null)\" = 'missedholder 60 ' ]"
    m=$(findmnt -no MAJ:MIN -T "$T" | tr -d ' ')
    k=$(printf '%02x:%02x:%s' "${m%:*}" "${m#*:}" "$(stat -c %i "$T/gpu.lock")")
    full=$(printf '1: FLOCK  ADVISORY  WRITE 1 00:00:1 0 EOF\n2: FLOCK  ADVISORY  WRITE %s %s 0 EOF' "$p" "$k")
    (
        i=0
        while :; do
            i=$((i + 1))
            if [ $((i % 2)) = 1 ]; then echo "$full"; else echo "${full%%$'\n'*}"; fi > "$T/locks" || exit 0
        done
    ) & f=$!
    out=$(LOCK_PROC_LOCKS="$T/locks" lk line 2>&1)
    check "line names a holder that one read of two misses: $out" "[ \"\$out\" = 'cpu free | gpu missedholder x' ]"
    kill "$f" "$p"; wait
}

case_comm() { # status and line name a holder that registered no label by the label of the lock.sh it runs under, its
    # parent read past its comm: a comm with a space ("my holder") moved awk's 4th field of /proc/PID/stat to the state
    printf '#!/bin/sh\nexec 9> "%s/gpu.lock"; flock -x 9; touch "%s/c"\nuntil [ -e "%s/c.go" ]; do sleep 0.05; done\n' \
        "$T" "$T" "$T" > "$T/my holder"
    chmod +x "$T/my holder"
    LOCK_LABEL="outer label" lk build "$T/my holder" &
    wait_for "[ -e '$T/c' ]"
    check "line names a holder whose comm has a space by the label of its lock.sh" \
        "only line 'cpu outer label | gpu outer label x'"
    check "status does too" "seen status 'HOLDS  exclusive medium pid [0-9]+ +outer label\$' GPU"
    go c; wait
}

case_refuse() {
    LOCK_PRIORITY=highest lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "LOCK_PRIORITY=highest is refused (exit $rc) and its command does not run" "[ $rc = 2 ] && [ ! -e '$T/ran' ]"
    check "the refusal names the value and the levels: $(cat "$T/err")" \
        "grep -qx \"lock.sh: LOCK_PRIORITY='highest' is not a level; the levels are urgent, high, medium, low\" '$T/err'"
    LOCK_PRIORITY= lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "an empty LOCK_PRIORITY is refused too (exit $rc): $(cat "$T/err")" "[ $rc = 2 ] && [ ! -e '$T/ran' ]"
    printf 'wtx lowest\n' > "$T/priorities"
    LOCK_LABEL="wtx a" lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "a priorities line with an unknown level is refused (exit $rc): $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] &&
         grep -q \"priorities line 1: 'lowest' is not a level; the levels are urgent, high, medium, low\" '$T/err'"
    LOCK_PRIORITY=high LOCK_LABEL="wtx a" lk build touch "$T/ran"; rc=$?
    check "a set LOCK_PRIORITY beats the file, which it does not read (exit $rc)" "[ $rc = 0 ] && [ -e '$T/ran' ]"
}

case_low_measure() { # a low measurement that waits does not hold back a medium build
    lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=low LOCK_LABEL="low measure" LOAD_MAX=1000 lk measure sh -c "$(stamp m)" &
    check "status lists the low measurement as yielding to the build, with its level" \
        "wait_for \"lk status | grep -qE '^  yields +exclusive +low +pid [0-9]+ +low measure'\""
    lk build sh -c "$(stamp b)"
    go h; wait
    check "a medium build does not wait for a low measurement that waits" "before b h.end"
    check "the low measurement runs once the builds are done" "before h.end m"
}

case_low_load() { # a low measurement that has the lock but waits for the load gives it to a medium build
    # The measurement runs until this case stops it: a lock it kept is never given, and the build ends with 124. It
    # has no timeout of its own: timeout passes a TERM on to its command and then to the whole group, and a bash that
    # gets the second one inside its EXIT trap dies there, its label and marks left (2 runs in 40)
    LOCK_PRIORITY=low LOAD_MAX=0 bash "$L" measure touch "$T/ran" & p=$!
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    lk build true; rc=$?
    check "a low measurement waiting for the load gives the CPU lock to a medium build (exit $rc)" "[ $rc = 0 ]"
    kill "$p"; wait "$p"
    check "the low measurement did not run (the load never fell under LOAD_MAX=0)" "[ ! -e '$T/ran' ]"
}

case_running() { # a holder is never preempted
    LOCK_PRIORITY=low LOAD_MAX=1000 lk measure sh -c "$(hold_until m)" &
    wait_for "[ -e '$T/m' ]"
    LOCK_PRIORITY=urgent lk build sh -c "$(stamp b)" &
    wait_for "[ \$(inkernel cpu waits READ) = 1 ]"
    go m; wait
    check "an urgent build waits for a low measurement that runs: a holder is never preempted" "before m.end b"
}

case_high_measure() { # a high measurement that waits goes before a medium build that asks after it
    lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=high LOCK_LABEL="high measure" LOAD_MAX=1000 lk measure sh -c "$(stamp m); sleep 0.3" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    LOCK_LABEL="the late build" lk build sh -c "$(stamp b)" &
    wait_for "lk status | grep -q '^  yields .*the late build'"
    check "status shows the holder's level" "seen status '^  HOLDS +shared +medium +pid [0-9]+ '"
    check "status shows the waiting measurement's level" \
        "seen status '^  waits +exclusive +high +pid [0-9]+ +high measure'"
    check "status shows the yielding build's level" \
        "seen status '^  yields +shared +medium +pid [0-9]+ +the late build'"
    go h; wait
    check "a medium build yields to a high measurement that waits" "before m b"
}

case_equal() { # equal levels keep the rule from before levels
    LOCK_PRIORITY=low lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=low LOAD_MAX=1000 lk measure sh -c "$(stamp m); sleep 0.3" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    LOCK_PRIORITY=low LOCK_LABEL="low late build" lk build sh -c "$(stamp b)" &
    wait_for "lk status | grep -qE '^  yields +shared +low .*low late build'"
    go h; wait
    check "equal levels as before: a low build yields to a low measurement that waits" "before m b"
}

tick() { local s; s=$(cat "/proc/$1/stat") && set -- ${s##*) } && echo "${20}"; } # PID: when it started (ticks)

case_fifo() { # exclusive requests of one level go in the order they asked: a later one gives the lock to the first
    mkdir -p "$T/prio"
    sleep 60 & a=$!
    printf 'exclusive medium %s asks\n' "$(tick $a)" > "$T/prio/$a.cpu" # a measurement that asked first and waits
    LOAD_MAX=1000 LOCK_LABEL="later measure" lk measure sh -c "$(stamp l)" &
    wait_for "is_state 'later measure' yields"
    check "a later measurement of the same level yields to the first, the lock free" "[ ! -e '$T/l' ]"
    kill $a; rm "$T/prio/$a.cpu"
    wait_for "[ -s '$T/l' ]"
    check "it runs once the first is gone" "[ -s '$T/l' ]"
    lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOAD_MAX=1000 LOCK_LABEL="first measure" lk measure sh -c "$(stamp f)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    sleep 60 & b=$!
    printf 'exclusive medium %s asks\n' "$(tick $b)" > "$T/prio/$b.cpu" # one of the same level that asked later
    go h
    wait_for "[ -s '$T/f' ]"
    check "the first measurement does not yield to a later one of its level" "[ -s '$T/f' ]"
    kill $b; rm "$T/prio/$b.cpu"; wait
}

case_file() { # the priorities file gives a level by label; LOCK_PRIORITY beats it
    export LOCK_BUILD_SLOTS=4 # its four builds hold at once
    printf '# levels by label\nwtx low\nwtx urgent-thing high\n\n' > "$T/priorities"
    LOCK_LABEL="wtx fork: perf a" lk build sh -c "$(hold_until a)" &
    LOCK_LABEL="wtx urgent-thing b" lk build sh -c "$(hold_until b)" &
    LOCK_PRIORITY=urgent LOCK_LABEL="wtx by env c" lk build sh -c "$(hold_until c)" &
    LOCK_LABEL="other d" lk build sh -c "$(hold_until d)" &
    wait_for "[ -e '$T/a' ] && [ -e '$T/b' ] && [ -e '$T/c' ] && [ -e '$T/d' ]"
    check "the file gives its level to the labels a line starts (wtx: low)" \
        "seen status '^  HOLDS +shared +low +pid [0-9]+ +wtx fork: perf a'"
    check "the longest prefix wins (wtx urgent-thing: high)" \
        "seen status '^  HOLDS +shared +high +pid [0-9]+ +wtx urgent-thing b'"
    check "a set LOCK_PRIORITY beats the file (urgent)" \
        "seen status '^  HOLDS +shared +urgent +pid [0-9]+ +wtx by env c'"
    check "a label no line starts is medium" "seen status '^  HOLDS +shared +medium +pid [0-9]+ +other d'"
    check "status lists the priorities file" \
        "lk status | grep -qx 'priorities: \"wtx\" low; \"wtx urgent-thing\" high'"
    go a; go b; go c; go d; wait
}

case_gpu() { # a high gpu run takes the GPU before a low one that asked first
    lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    LOCK_PRIORITY=low LOCK_LABEL="low game" lk gpu sh -c "$(stamp low)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    LOCK_PRIORITY=high LOCK_LABEL="high game" lk gpu sh -c "$(stamp high)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 2 ]"
    check "status shows the levels of the gpu runs that wait" \
        "seen status '^  waits +exclusive +low +pid [0-9]+ +low game' GPU &&
         seen status '^  waits +exclusive +high +pid [0-9]+ +high game' GPU"
    go g; wait
    check "a high gpu run takes the GPU before a low one that asked first" "before high low"
}

case_race() { # a low measurement the kernel woke with medium builds gives them the lock back
    LOAD_MAX=1000 lk measure sh -c "$(hold_until x)" &
    wait_for "[ -e '$T/x' ]"
    LOCK_PRIORITY=low LOAD_MAX=1000 lk measure sh -c "$(stamp low)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    lk build sh -c "$(stamp b); sleep 0.3" &
    wait_for "[ \$(inkernel cpu waits READ) = 1 ]"
    go x; wait
    check "a medium build that waited with a low measurement runs before it" "before b low"
}

case_shared() { # shared requests never wait for each other
    lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=low lk build sh -c "$(stamp b)"
    go h; wait
    check "a low build runs beside a medium one" "before b h.end"
}

case_gpu_shared() { # correctness runs share the GPU; an exclusive gpu run waits for them and they for it
    lk gpu-shared sh -c "$(hold_until s1)" &
    wait_for "[ -e '$T/s1' ]"
    lk gpu-shared sh -c "$(stamp s1b)"
    check "status shows the GPU held shared" "seen status 'HOLDS  shared' GPU"
    lk gpu sh -c "$(stamp x)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    go s1; wait
    check "a second gpu-shared run does not wait for the first" "before s1b s1.end"
    check "a gpu run waits for the gpu-shared one that holds the GPU" "before s1.end x"
    lk gpu sh -c "$(hold_until x2)" &
    wait_for "[ -e '$T/x2' ]"
    lk gpu-shared sh -c "$(stamp s2)" &
    wait_for "[ \$(inkernel gpu waits READ) = 1 ]"
    go x2; wait
    check "a gpu-shared run waits for the gpu run that holds the GPU" "before x2.end s2"
    lk gpu-shared sh -c "$(hold_until s3)" &
    wait_for "[ -e '$T/s3' ]"
    lk gpu sh -c "$(stamp x3)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    lk gpu-shared sh -c "$(stamp s4)" &
    wait_for "lk status | grep -A4 '^GPU:' | grep -qE '^  yields +shared +medium '"
    go s3; wait
    check "a gpu-shared run gives way to a gpu run that waits, as a build does to a measurement" "before x3 s4"
}

case_gpu_kill() { # the lock.sh of a gpu, gpu-measure or measure run, which holds the locks, passes a TERM, INT or HUP it
    # gets on to its command, and keeps the locks until the command has ended: a game told to end saves and quits, and
    # nothing takes the GPU or the CPUs while it does. The command here notes the signal and runs on until its go file
    local mode sig n other tp rc cp
    for mode in "gpu TERM gt gpu" "gpu INT gi gpu" "gpu-measure HUP gm gpu" "measure INT mi build"; do
        set -- $mode; mode=$1 sig=$2 n=$3 other=$4
        # env: a job started with & has INT ignored, and a shell cannot trap a signal ignored when it started
        LOAD_MAX=1000 env --default-signal=INT timeout 30 bash "$L" "$mode" sh -c "trap 'touch $T/$n.got' $sig; $(hold_until "$n")" & tp=$!
        wait_for "[ -e '$T/$n' ]"
        pkill -"$sig" -P "$tp"
        check "$mode: its command gets the $sig sent to its lock.sh" "wait_for \"[ -e '$T/$n.got' ]\""
        lk "$other" sh -c "$(stamp "$n.b")" &
        if [ "$other" = gpu ]; then wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"; else wait_for "[ \$(inkernel cpu waits READ) = 1 ]"; fi
        go "$n"; wait "$tp"; rc=$?; wait
        check "$mode: a $other run waits for the command that got $sig to end, and the exit status is its (exit $rc)" \
            "[ $rc = 0 ] && before $n.end $n.b"
    done
    LOAD_MAX=1000 timeout 30 bash "$L" measure sh -c "echo \$\$ > '$T/cmd.pid'; exec sleep 30" & tp=$!
    wait_for "[ -s '$T/cmd.pid' ]"; cp=$(cat "$T/cmd.pid")
    pkill -TERM -P "$tp"; wait "$tp"; rc=$?
    check "measure: a command that does not catch TERM ends with it, and so does its lock.sh (exit $rc)" \
        "[ $rc = 143 ] && ! kill -0 $cp 2>/dev/null"
    kill "$cp" 2>/dev/null
}

case_stale() { # a mark left by a request that was killed holds nobody back, even once its pid is another's
    mkdir -p "$T/prio"
    printf 'exclusive urgent 1 asks\n' > "$T/prio/$$.cpu" # this shell is alive, but did not start at tick 1
    check "the mark of an urgent measurement that is gone is there" "[ -s '$T/prio/$$.cpu' ]"
    lk build sh -c "$(stamp b)"; rc=$?
    check "a build does not yield to it (exit $rc)" "[ $rc = 0 ] && [ -s '$T/b' ]"
    rm "$T/prio/$$.cpu"
}

case_busy() { # busy says what a background job waits for: a measurement or a game, held or waiting; never a build.
    # Each step waits for the kernel's view of the locks (/proc/locks), not for a time, and each holder runs until
    # the file that lets it go appears: on a loaded machine lock.sh takes more than a fixed sleep to get anywhere
    out=$(lk busy); rc=$?
    check "busy with nobody there exits 1 and says nothing (exit $rc: $out)" "[ $rc = 1 ] && [ -z \"\$out\" ]"
    until_go() { echo "until [ -e '$T/$1' ]; do sleep 0.05; done"; }
    lk build bash -c "$(until_go go1)" &
    LOCK_LABEL="a gpu-shared check" lk gpu-shared bash -c "$(until_go go1)" &
    wait_for "[ \$(inkernel cpu HOLDS READ) = 2 ] && [ \$(inkernel gpu HOLDS READ) = 1 ]"
    lk busy > /dev/null; rc=$?
    check "a build and a gpu-shared run keep nothing (exit $rc)" "[ $rc = 1 ]"
    LOCK_LABEL="the timing" LOAD_MAX=1000 lk measure bash -c "$(until_go go2)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    check "a measurement that waits for a build is said" "seen busy '^measure waits: the timing\$'"
    touch "$T/go1"
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    check "a measurement that holds is said" "seen busy '^measure holds: the timing\$'"
    touch "$T/go2"; wait
    LOCK_LABEL="the game" lk gpu bash -c "$(until_go go3)" &
    wait_for "[ \$(inkernel gpu HOLDS WRITE) = 1 ]"
    check "a game on the GPU is said, not its shared CPU lock" "only busy 'gpu holds: the game' && lk busy >/dev/null"
    touch "$T/go3"; wait
}

case_wait_free() { # wait-free returns at once when nothing keeps the machine, and after its minutes when something does
    lk wait-free 1; rc=$?
    check "wait-free on a free machine returns 0 at once (exit $rc)" "[ $rc = 0 ]"
    LOCK_LABEL="a game" lk notice 5
    err=$(LOCK_LABEL=agent LOCK_WAIT_STEP=0.1 lk wait-free 0 2>&1 >/dev/null); rc=$?
    check "wait-free 0 while busy gives up with 3 and says what keeps it (exit $rc)" \
        "[ $rc = 3 ] && grep -q 'still busy after 0 min' <<<\"\$err\" && grep -q 'notice until .* a game' <<<\"\$err\""
    LOCK_LABEL="a game" lk notice 0
    err=$(lk wait-free soon 2>&1); rc=$?
    check "wait-free refuses minutes that are no number (exit $rc)" "[ $rc = 2 ] && grep -q \"not 'soon'\" <<<\"\$err\""
}

case_notice() { # a notice stands until it expires or is taken back; busy counts it, but not the caller's own
    LOCK_LABEL="live profiling" lk notice 30; rc=$?
    out=$(lk busy); b=$?
    check "a notice posted is said by busy until its time (exit $rc, busy $b: $out)" \
        "[ $rc = 0 ] && [ $b = 0 ] && grep -qE '^notice until [0-9]{2}:[0-9]{2} live profiling\$' <<<\"\$out\""
    LOCK_LABEL="live profiling" lk busy > /dev/null; b=$?
    check "busy leaves out the caller's own notice (exit $b)" "[ $b = 1 ]"
    check "status lists the notice" "lk status | grep -qE '^notices: [0-9]{2}:[0-9]{2} live profiling\$'"
    LOCK_LABEL="live profiling" lk notice 0
    lk busy > /dev/null; b=$?
    check "a notice taken back is gone (busy $b)" "[ $b = 1 ] && [ -z \"\$(ls '$T/notices')\" ]"
    printf '%s old one\n' "$(( $(date +%s) - 5 ))" > "$T/notices/0123456789abcdef"
    lk busy > /dev/null; b=$?
    check "an expired notice counts for nothing and is removed (busy $b)" "[ $b = 1 ] && [ ! -e '$T/notices/0123456789abcdef' ]"
    lk notice 5 2> "$T/err"; rc=$?
    check "a notice without LOCK_LABEL is refused (exit $rc): $(cat "$T/err")" "[ $rc = 2 ] && grep -q 'needs LOCK_LABEL' '$T/err'"
    LOCK_LABEL=x lk notice soon 2> "$T/err"; rc=$?
    check "a notice of no whole minutes is refused (exit $rc): $(cat "$T/err")" "[ $rc = 2 ] && grep -q \"not 'soon'\" '$T/err'"
}

case_hold() { # hold keeps the CPU lock shared for another process until it ends, and says when it has it. The order
    # of events is read from the times each one wrote, and every holder runs until its file appears
    bash -c "until [ -e '$T/go' ]; do sleep 0.05; done; $(stamp ended)" & sp=$!
    LOCK_PRIORITY=low LOCK_LABEL="zfs pull" lk hold --pid "$sp" > "$T/hold.out" & hp=$!
    wait_for "grep -qxs held '$T/hold.out'"
    check "status shows the hold as a low shared holder" "seen status 'HOLDS  shared    low .*zfs pull' CPU"
    LOAD_MAX=1000 lk measure bash -c "$(stamp m)" & mp=$!
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    touch "$T/go"; wait "$hp"; rc=$?; wait "$mp"
    check "a measurement waits for the process held for to end (hold exit $rc)" "[ $rc = 0 ] && before ended m"
    LOAD_MAX=1000 lk measure bash -c "until [ -e '$T/go2' ]; do sleep 0.05; done; $(stamp mend)" &
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    sleep 30 & sp=$!
    LOCK_PRIORITY=low LOCK_LABEL="zfs pull" lk hold --pid "$sp" | { read -r l; echo "$l" > "$T/held.line"; date +%s.%N > "$T/held"; cat > /dev/null; } &
    wait_for "[ \$(inkernel cpu waits READ) = 1 ]"
    touch "$T/go2"
    wait_for "[ -s '$T/held' ]"
    check "a hold waits for a measurement that holds, then says held ($(cat "$T/held.line"))" "before mend held && grep -qx held '$T/held.line'"
    kill "$sp"; wait
    lk hold --pid 999999999 2> "$T/err"; rc=$?
    check "a hold for no process is refused (exit $rc): $(cat "$T/err")" "[ $rc = 2 ] && grep -q 'no such process' '$T/err'"
    lk hold > /dev/null 2>&1; rc=$?
    check "a hold without --pid is refused (exit $rc)" "[ $rc = 2 ]"
}

case_patience() { # an exclusive wait that shared holders keep out past LOCK_PATIENCE defers: the builds stop giving way
    # to it, status says so with the values, and it gets in once the holders leave, without asking again first. It
    # runs under a locale with a decimal comma when there is one, as some sessions do
    local loc=C pmin
    locale -a 2>/dev/null | grep -qx 'pt_BR.utf8' && loc=pt_BR.utf8
    patience_for
    LOCK_LABEL="the long holder" lkl build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LC_ALL=$loc LOCK_PATIENCE=$pmin LOCK_RETRY=30 LOCK_LABEL="the timing" LOAD_MAX=1000 lkl measure sh -c "$(stamp m)" &
    wait_for "is_state 'the timing' asks"
    LOCK_LABEL="the early build" lk build sh -c "$(stamp b0)" &
    check "a build gives way to it while its LOCK_PATIENCE=$pmin min lasts" \
        "wait_for \"is_state 'the early build' yields\" && is_state 'the timing' asks && [ ! -e '$T/b0' ]"
    check "it defers once its LOCK_PATIENCE runs out (LC_ALL=$loc)" "defers_by 'the timing'"
    check "the build that gave way runs then, while the holder still holds" "wait_for \"[ -s '$T/b0' ]\" && [ ! -e '$T/h.end' ]"
    check "status lists it once, as deferring, with when it deferred and the LOCK_PATIENCE given, who keeps it out since when, and when it asks again with the LOCK_RETRY given" \
        "seen_all status '^  defers +exclusive +medium +pid [0-9]+ +the timing\$' \
            '^ +waiting since [0-9]{2}:[0-9]{2} \([0-9]+ (s|min)\), deferred at [0-9]{2}:[0-9]{2} \(LOCK_PATIENCE=$pmin min\): shared requests no longer give way to it\$' \
            '^ +kept out by pid [0-9]+ \(the long holder\), holding since [0-9]{2}:[0-9]{2} \([0-9]+ (s|min)\)\$' \
            '^ +asks again at [0-9]{2}:[0-9]{2} \(LOCK_RETRY=30 min\) if they have let go by then, else once they do\$' \
            '^ +it gets the lock as soon as the CPU lock is free\$' && ! lk status | grep -q 'waits .*the timing'"
    check "busy says the measurement defers" "seen busy '^measure defers: the timing\$'"
    LOCK_LABEL="the new build" lk build sh -c "$(stamp b1)"; rc=$?
    check "a new build runs at once (exit $rc)" "[ $rc = 0 ] && [ -s '$T/b1' ] && [ ! -e '$T/h.end' ]"
    go h
    check "it gets in once the holder leaves, LOCK_RETRY=30 min before it would ask again" "wait_for \"[ -s '$T/m' ]\""
    wait
    check "it ran after the holder" "before h.end m"
}

case_retry() { # a deferring wait asks again LOCK_RETRY after it deferred, and only once the holders that kept it out
    # are gone: asking while one of them holds would keep the builds out for nothing. Asked again, it defers again when
    # its new patience runs out
    local pmin first
    patience_for
    LOCK_LABEL="the blocker" lkl build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PATIENCE=$pmin LOCK_RETRY=0.01 LOCK_LABEL="the timing" LOAD_MAX=1000 lkl measure sh -c "$(stamp m)" &
    defers_by 'the timing'
    first=$(xfield 7)
    LOCK_LABEL="the later build" lkl build sh -c "$(hold_until b1)" &
    wait_for "[ -e '$T/b1' ]"
    wait_for "past $(xfield 8) 1000"
    lk build sh -c "$(stamp b2)"; rc=$?
    check "a second past LOCK_RETRY=0.01 min, with the blocker holding, it still defers: a new build runs at once (exit $rc)" \
        "[ $rc = 0 ] && [ -s '$T/b2' ] && [ ! -e '$T/h.end' ] && is_state 'the timing' defers && [ \"\$(xfield 7)\" = '$first' ]"
    go h
    check "once the blocker is gone it asks again" "wait_for \"is_state 'the timing' asks\" && [ \"\$(xfield 6)\" -gt '$first' ]"
    LOCK_LABEL="the late build" lk build sh -c "$(stamp b3)" &
    check "a new build gives way to it again" "wait_for \"is_state 'the late build' yields\" && [ ! -e '$T/b3' ]"
    check "with the later build still holding, it defers again when its new LOCK_PATIENCE runs out" \
        "defers_by 'the timing' && [ \"\$(xfield 7)\" -gt '$first' ]"
    check "the build that gave way runs then" "wait_for \"[ -s '$T/b3' ]\" && [ ! -e '$T/b1.end' ]"
    check "status says it asked again, deferred again, and who keeps it out now" \
        "seen_all status '^ +waiting since [0-9:]+ \([0-9]+ (s|min)\), asked again at [0-9:]+, deferred at [0-9:]+ \(LOCK_PATIENCE=$pmin min\)' \
            '^ +kept out by pid [0-9]+ \(the later build\), holding since ' \
            '^ +asks again once they let go \(LOCK_RETRY=0.01 min ran out at [0-9:]+\)\$'"
    go b1; wait
    check "it gets in once the later build leaves" "before b1.end m"
}

case_behind() { # behind an exclusive holder a wait keeps its place past LOCK_PATIENCE: nothing runs beside that one, and
    # builds let in would take the lock from it when that one ends
    LOAD_MAX=1000 lkl measure sh -c "$(hold_until x)" &
    wait_for "[ -e '$T/x' ]"
    LOCK_PATIENCE=0.02 LOCK_LABEL="the second timing" LOAD_MAX=1000 lkl measure sh -c "$(stamp m)" &
    wait_for "is_state 'the second timing' asks"
    wait_for "past $(( $(xfield 6) + $(xfield 9) )) 1000"
    LOCK_LABEL="the build" lkl build sh -c "$(stamp b)" &
    check "a second past LOCK_PATIENCE=0.02 min behind an exclusive holder it still asks, and a build gives way to it" \
        "wait_for \"is_state 'the build' yields\" && is_state 'the second timing' asks"
    check "status says it keeps its place" \
        "seen status '^ +waiting since [0-9:]+ \([0-9]+ (s|min)\); LOCK_PATIENCE=0.02 min ran out at [0-9:]+, and it keeps its place behind an exclusive holder\$'"
    go x; wait
    check "it gets in before the build" "before m b"
}

case_gpu_wait() { # a gpu run that waits for the GPU holds no CPU lock, so a measurement asked meanwhile goes first
    lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    lk gpu sh -c "$(stamp b)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    # one read can come while the second run still lets go of the CPU lock on its way to the GPU wait: wait for the
    # state, so that only a run that holds the CPU lock while it waits fails
    check "a gpu run that waits for the GPU holds no CPU lock (the one that runs holds it alone)" \
        "wait_for \"[ \\\$(inkernel cpu HOLDS READ) = 1 ]\""
    LOAD_MAX=1000 lk measure sh -c "$(stamp m)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    go g; wait
    check "a measurement asked while a gpu run waited for the GPU runs before that gpu run" "before m b"
}

case_gpu_backoff() { # a gpu run that got the GPU while a gpu-measure run holds the CPU gives the GPU back: no deadlock
    flock -x "$T/gpu.lock" sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOAD_MAX=1000 lk gpu-measure sh -c "$(stamp gm)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    GPU_CPU_WAIT=1 lk gpu sh -c "$(stamp x)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 2 ]"
    go h; wait
    check "the gpu-measure run and the gpu run both end, the gpu-measure one first" "before gm x"
    GPU_CPU_WAIT=soon lk gpu touch "$T/ran" 2> "$T/err"; rc=$?
    check "GPU_CPU_WAIT=soon is refused (exit $rc), naming the value: $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -q 'GPU_CPU_WAIT=soon is not a whole number of seconds from 1' '$T/err'"
}

case_split_gpu_shared() { # with the CPUs split, a gpu-shared run that holds the GPU and waits for the builds' lock
    # gives the GPU back after GPU_CPU_WAIT seconds: a gpu-measure run holds that lock while it waits for the GPU, and
    # the two held each other for 6 minutes on 2026-11-23
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    flock -x "$T/build.lock" sh -c "$(hold_until hb)" &
    wait_for "[ -e '$T/hb' ]"
    GPU_CPU_WAIT=1 lk gpu-shared sh -c "$(stamp gs)" &
    wait_for "[ \$(inkernel gpu HOLDS READ) = 1 ]"
    flock -x -w 8 "$T/gpu.lock" touch "$T/gx"
    check "while the builds' lock is held, an exclusive GPU request gets the GPU from the waiting gpu-shared run" "[ -e '$T/gx' ]"
    go hb; wait
    check "the gpu-shared run ends once the builds' lock is free" "[ -e '$T/gs' ]"
}

case_minutes() { # LOCK_PATIENCE and LOCK_RETRY take whole or decimal minutes; any other value stops the call, named
    LOCK_PATIENCE=soon LOAD_MAX=1000 lk measure touch "$T/ran" 2> "$T/err"; rc=$?
    check "LOCK_PATIENCE=soon is refused (exit $rc) and its command does not run" "[ $rc = 2 ] && [ ! -e '$T/ran' ]"
    check "the refusal names the value given and the one unset gives: $(cat "$T/err")" \
        "grep -qx \"lock.sh: LOCK_PATIENCE='soon' is not a number of minutes from 0 to 999999 (such as 10 or 0.5); unset, it is 15\" '$T/err'"
    LOCK_RETRY=-1 lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "LOCK_RETRY=-1 is refused on a build too (exit $rc): $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qx \"lock.sh: LOCK_RETRY='-1' is not a number of minutes from 0 to 999999 (such as 10 or 0.5); unset, it is 15\" '$T/err'"
    LOCK_PATIENCE= lk hold --pid $$ 2> "$T/err"; rc=$?
    check "an empty LOCK_PATIENCE is refused on a hold (exit $rc): $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"^lock.sh: LOCK_PATIENCE='' is not a number of minutes\" '$T/err'"
    LOCK_PATIENCE=0.5 LOCK_RETRY=0 LOAD_MAX=1000 lk measure touch "$T/ran"; rc=$?
    check "decimal and zero minutes are taken (exit $rc)" "[ $rc = 0 ] && [ -e '$T/ran' ]"
}

case_split() { # with the CPUs split, no build runs beside a measurement: a measurement waits for a running build to
    # end and a build waits for a measurement; with no measurement a build takes every CPU, at nice 19; a game still keeps a
    # measurement out; wrong CPU lists are refused, named
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    taskset -p $$ | sed 's/.*mask: //' > "$T/own"
    lk build sh -c "taskset -p \$\$ | sed 's/.*mask: //' > '$T/faff'"
    check "with no measurement a build takes every CPU its caller has: $(cat "$T/faff" 2>/dev/null), the caller $(cat "$T/own")" \
        "[ -s '$T/faff' ] && cmp -s '$T/faff' '$T/own'"
    lk build sh -c "$(hold_until bm)" &
    wait_for "[ -e '$T/bm' ]"
    LOAD_MAX=1000 lk measure sh -c "$(stamp mm)" &
    sleep 4; go bm; wait # longer than a measurement takes to get in (a second of load sampled), so one that did not wait shows
    check "a measurement waits for the build that runs when it asks to end" "before bm.end mm"
    lk build sh -c "$(hold_until bp); taskset -p \$\$ | sed 's/.*mask: //' > '$T/bpaff'" &
    wait_for "[ -e '$T/bp' ]"
    LOAD_MAX=1000 lk measure sh -c "$(stamp mp)" &
    sleep 3; go bp; wait # a measurement that drained the lane moved it to the builds' CPUs about once a second
    check "a build running when a measurement asks keeps every CPU while the measurement waits for it: $(cat "$T/bpaff" 2>/dev/null), the caller $(cat "$T/own")" \
        "[ -s '$T/bpaff' ] && cmp -s '$T/bpaff' '$T/own' && before bp.end mp"
    LOAD_MAX=1000 lk measure sh -c "taskset -p \$\$ > '$T/maff'; $(hold_until m)" &
    wait_for "[ -e '$T/m' ]"
    lk build sh -c "ps -o ni= -p \$\$ > '$T/bni'; $(stamp b)" &
    seen status "Builds and tests \(CPUs 1, nice 19; measurements on CPUs 0\)"
    sleep 1; go m; wait
    check "a build waits for the measurement that holds the CPU lock to end" "before m.end b"
    check "the build ran at nice 19: $(tr -d ' ' < "$T/bni" 2>/dev/null)" "[ \"\$(tr -d ' ' < '$T/bni')\" = 19 ]"
    check "the measurement ran on its CPU only: $(cat "$T/maff" 2>/dev/null)" "grep -q 'mask: 1\$' '$T/maff'"
    lk build sh -c "$(stamp ck)"; rc=$?
    check "with no measurement a run that times nothing (a check, marked dirty) still goes beside other work (exit $rc)" \
        "[ $rc = 0 ] && [ -s '$T/ck' ]"
    lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    LOAD_MAX=1000 lk measure sh -c "$(stamp m2)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    go g; wait
    check "a measurement still waits for a game (gpu) to end" "before g.end m2"
    LOCK_MEASURE_CPUS=0-x lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "LOCK_MEASURE_CPUS=0-x is refused (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qx \"lock.sh: LOCK_MEASURE_CPUS='0-x' is not a CPU list (such as 0-3,6-9); unset, the topology gives it\" '$T/err'"
    LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS= lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "one CPU list set and the other empty is refused (exit $rc): $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -q \"LOCK_MEASURE_CPUS='0' and LOCK_BUILD_CPUS='': both CPU lists, or both empty\" '$T/err'"
}

case_gap() { # with the CPUs split, a build that waited for measurements past LOCK_BUILD_GAP goes before the next
    # measurement, which waits for it to end; measurements one after another kept builds out for 40 minutes (2026-11-20)
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    LOAD_MAX=1000 lk measure sh -c "$(hold_until m1)" &
    wait_for "[ -e '$T/m1' ]"
    lk build sh -c "$(stamp b)" &
    wait_for "[ -n \"\$(find '$T/prio' -name '*.bwait')\" ]"
    LOCK_BUILD_GAP=0.02 LOAD_MAX=1000 lk measure sh -c "$(stamp m2)" &
    sleep 3; go m1; wait
    check "a build that waited past the gap ran before the next measurement" "before b m2"
    check "no build's wait mark is left behind" "[ -z \"\$(find '$T/prio' -name '*.bwait')\" ]"
    LOCK_BUILD_GAP=x lk measure true 2> "$T/err"; rc=$?
    check "LOCK_BUILD_GAP=x is refused (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"LOCK_BUILD_GAP='x' is not a number of minutes\" '$T/err'"
}

case_gap_line() { # with the CPUs split, a build's wait for measurements counts from the first one it waited for, through
    # the slots' line: at a measurement's end the builds that gave way there to one that asked first dropped their mark,
    # the next measurement started at once, and they wrote it anew, so none reached LOCK_BUILD_GAP (2026-11-27: builds
    # waited over an hour behind back-to-back game A/Bs while one high build got in at each end)
    local hi0 me0 f
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    LOAD_MAX=1000 lk measure sh -c "$(hold_until m1)" &
    wait_for "[ -e '$T/m1' ]"
    LOCK_PRIORITY=high LOCK_LABEL="the high build" lkl build sh -c "$(stamp hi)" &
    LOCK_LABEL="the medium build" lkl build sh -c "$(stamp me)" &
    wait_for "[ -n \"\$(bwait_of 'the high build')\" ] && [ -n \"\$(bwait_of 'the medium build')\" ]"
    hi0=$(bwait_of 'the high build') me0=$(bwait_of 'the medium build')
    # an urgent build that asked first, first in the slots' line: the two give way to it when the measurement ends
    sleep 120 & f=$!
    printf 'slot urgent %s waits %s -\n' "$(tick $f)" "$(date +%s%6N)" > "$T/prio/$f.slot"
    wait_for "past $(( (hi0 > me0 ? hi0 : me0) * 1000000 )) 4000" # both waited past the next one's gap, 0.05 min
    go m1
    check "when the measurement ends both builds give way in the slots' line to the urgent one" \
        "wait_for \"slot_is 'the high build' yields && slot_is 'the medium build' yields\""
    LOCK_BUILD_GAP=0.05 LOAD_MAX=1000 lkl measure sh -c "$(stamp m2)" 2> "$T/m2err" &
    wait_for "[ -e '$T/m2' ] || grep -qs 'lets in the builds' '$T/m2err'"
    check "the next measurement, LOCK_BUILD_GAP=0.05 min, lets them in first and has not started: $(cat "$T/m2err")" \
        "[ ! -e '$T/m2' ] && grep -q 'lets in the builds that waited for measurements over 0.05 min first' '$T/m2err'"
    check "their marks keep the time each first waited for a measurement ($hi0, $me0): $(bwait_of 'the high build'), $(bwait_of 'the medium build')" \
        "[ \"\$(bwait_of 'the high build')\" = '$hi0' ] && [ \"\$(bwait_of 'the medium build')\" = '$me0' ]"
    kill "$f"; rm -f "$T/prio/$f.slot"
    wait
    check "with the urgent one gone both run before that measurement" "before hi m2 && before me m2"
}

case_gap_full() { # with the CPUs split, a build that waited for measurements past LOCK_BUILD_GAP and then waits while
    # every build slot is held waits for builds: the next measurement does not stand aside for it, and it keeps its mark
    local b0
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=1
    mkdir -p "$T/slots"
    flock -x "$T/slots/1.lock" sh -c "$(hold_until s)" & # the only slot, held outside the builds' lane
    wait_for "[ -e '$T/s' ]"
    LOAD_MAX=1000 lk measure sh -c "$(hold_until m1)" &
    wait_for "[ -e '$T/m1' ]"
    LOCK_LABEL="the build" lkl build sh -c "$(stamp b)" &
    wait_for "[ -n \"\$(bwait_of 'the build')\" ]"
    b0=$(bwait_of 'the build')
    wait_for "past $((b0 * 1000000)) 4000"
    go m1
    LOCK_BUILD_GAP=0.05 LOAD_MAX=1000 lkl measure sh -c "$(stamp m2)" 2> "$T/m2err" &
    check "the next measurement runs while the build waits for the held slot" "wait_for \"[ -s '$T/m2' ]\" && [ ! -e '$T/b' ]"
    check "it did not stand aside for that build: $(cat "$T/m2err")" "! grep -q 'lets in the builds' '$T/m2err'"
    check "the build keeps the time it first waited for a measurement ($b0): $(bwait_of 'the build')" \
        "[ \"\$(bwait_of 'the build')\" = '$b0' ]"
    go s; wait
    check "it runs once the slot is free, after that measurement" "before m2 b"
}

case_drain() { # with the CPUs split, a measurement that waits past LOCK_DRAIN for the builds' lane gives the CPU lock
    # back: a build behind it runs beside the holder, and the measurement runs once that one ends; one sent TERM while it
    # waits leaves no CPU lock held (every build once waited 12 minutes behind one game run)
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    lkl build sh -c "$(hold_until long)" &
    wait_for "[ -e '$T/long' ]"
    LOCK_DRAIN=0.02 LOAD_MAX=1000 lkl measure sh -c "$(stamp m)" 2> "$T/merr" &
    wait_for "grep -q 'gives the CPU lock back' '$T/merr'"
    lk build sh -c "$(stamp b)"; rc=$?
    check "a build behind a measurement that waited past LOCK_DRAIN runs beside the holder (exit $rc)" \
        "[ $rc = 0 ] && [ -s '$T/b' ] && [ ! -e '$T/long.end' ]"
    check "the give-back names the holder and LOCK_DRAIN: $(grep -h 'gives the CPU' "$T/merr")" \
        "grep -q 'still held by pid [0-9][0-9]* after LOCK_DRAIN=0.02 min' '$T/merr'"
    go long; wait
    check "the measurement ran once the holder that kept it out ended" "before long.end m"
    lkl build sh -c "$(hold_until long2)" &
    wait_for "[ -e '$T/long2' ]"
    LOCK_DRAIN=5 LOAD_MAX=1000 timeout 60 bash "$L" measure sh -c "$(stamp m2)" 2> "$T/m2err" &
    mp=$!
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ] && grep -q 'LOCK_DRAIN=5 min at most' '$T/m2err'"
    # TERM to its lock.sh alone, so the flock that waits for the lane lives on: timeout would pass it to the whole group,
    # that flock too, and a lock.sh hit twice left its marks behind 1 run in 8
    pkill -TERM -P "$mp"; wait "$mp"
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 0 ]"
    check "a measurement sent TERM while it waits for the builds' lane leaves no CPU lock held" \
        "[ \$(inkernel cpu HOLDS WRITE) = 0 ] && [ ! -e '$T/m2' ]"
    go long2; wait
    LOCK_DRAIN=x lk measure true 2> "$T/err"; rc=$?
    check "LOCK_DRAIN=x is refused (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"LOCK_DRAIN='x' is not a number of minutes\" '$T/err'"
}

case_load_wait() { # a measurement drains the builds' lane before it waits for the load, the load on its CPUs being
    # theirs too, and gives the CPU lock back once LOCK_LOAD_WAIT passed with the CPUs still busy: held without a
    # bound, every build waited behind it. LOAD_MAX=0 is never met
    local p rc
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    lkl build sh -c "$(hold_until long)" &
    wait_for "[ -e '$T/long' ]"
    LOCK_DRAIN=5 LOCK_LOAD_WAIT=5 LOAD_MAX=0 bash "$L" measure touch "$T/ran" 2> "$T/derr" & p=$!
    check "with the load never under LOAD_MAX it drains the builds' lane first" \
        "wait_for \"grep -q 'waits for the builds and tests of the builds. lane' '$T/derr'\""
    kill "$p"; wait "$p"; go long; wait
    export LOCK_MEASURE_CPUS= LOCK_BUILD_CPUS=
    LOCK_LOAD_WAIT=0.02 LOAD_MAX=0 bash "$L" measure touch "$T/ran" 2> "$T/lerr" & p=$!
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    timeout 15 bash "$L" build sh -c "$(stamp b)"; rc=$?
    check "a build behind it runs once LOCK_LOAD_WAIT=0.02 min passed (exit $rc)" "[ $rc = 0 ] && [ -s '$T/b' ]"
    check "the give-back names the busy CPUs and LOCK_LOAD_WAIT: $(grep -h 'stayed busy' "$T/lerr" | head -n 1)" \
        "grep -qE 'CPUs stayed busy \([0-9.]+, LOAD_MAX=0\) for LOCK_LOAD_WAIT=0.02 min: it gives the CPU lock back' '$T/lerr'"
    kill "$p"; wait "$p"
    check "the measurement did not run" "[ ! -e '$T/ran' ]"
    LOCK_LOAD_WAIT=x lk measure true 2> "$T/err"; rc=$?
    check "LOCK_LOAD_WAIT=x is refused (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"LOCK_LOAD_WAIT='x' is not a number of minutes\" '$T/err'"
}

case_nice() { # a build runs at nice 19 whatever the caller's niceness, with the CPUs split or not, and so does a
    # gpu-shared test with them split: nice -n 19 adds to the caller's, and a caller at -4 ran its builds at 15. The
    # caller's niceness here is a nice on PATH that says -4 with no arguments
    local mode
    mkdir -p "$T/bin"
    printf '#!/bin/sh\n[ $# = 0 ] && { echo -4; exit 0; }\necho "$*" > "%s/nice.args"\nshift 2\nexec "$@"\n' "$T" > "$T/bin/nice"
    chmod +x "$T/bin/nice"
    for mode in "none build" "split build" "split gpu-shared"; do
        set -- $mode
        if [ "$1" = split ]; then export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1; else export LOCK_MEASURE_CPUS= LOCK_BUILD_CPUS=; fi
        rm -f "$T/nice.args"
        PATH="$T/bin:$PATH" lk "$2" true
        check "CPUs split: $1; from a caller at -4 a $2 runs under nice -n 23: $(cat "$T/nice.args" 2>/dev/null)" \
            "grep -q '^-n 23 true\$' '$T/nice.args'"
    done
    printf '#!/bin/sh\necho x\n' > "$T/bin/nice"
    PATH="$T/bin:$PATH" lk build true 2> "$T/err"; rc=$?
    check "a nice that gives no niceness stops the build (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"nice gave 'x'\" '$T/err'"
}

case_badcpus() { # with no CPU lists given, the topology's split leaves out the CPUs the lock folder's bad-cpus lists
    # (2026-11-26: a measurement the default put on the faulting core 2 died there); a wrong file stops the call, named
    local n
    n=$(lscpu -p=CORE 2>/dev/null | grep -v '^#' | sort -nu | grep -c .)
    if [ "$n" -lt 4 ]; then check "badcpus: under 4 cores no split, nothing to check" true; return; fi
    echo 0 > "$T/bad-cpus"
    env -u LOCK_MEASURE_CPUS -u LOCK_BUILD_CPUS bash "$L" status > "$T/st" 2>&1
    line=$(grep -o 'Builds and tests (CPUs [^;]*; measurements on CPUs [^)]*' "$T/st")
    check "the split names neither list with CPU 0, which bad-cpus lists: $line" \
        "[ -n \"\$line\" ] && ! grep -qE '(CPUs |,)0(,|;|$)' <<< \"\$line\""
    echo '2;8' > "$T/bad-cpus"
    env -u LOCK_MEASURE_CPUS -u LOCK_BUILD_CPUS bash "$L" build true 2> "$T/err"; rc=$?
    check "a bad-cpus that is no comma list stops the call (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"bad-cpus holds '2;8', not a comma list\" '$T/err'"
    rm -f "$T/bad-cpus"
}

# The build slots: about 7 builds at once on 10 CPUs each crawled; at most LOCK_BUILD_SLOTS
# run, the others wait by level. The cases but slots_cpu run with the CPUs split, as this machine does
case_slots() { # with LOCK_BUILD_SLOTS=2 a third build waits until one of two ends; status says who holds and who waits,
    # with the level and since when; what a build leaves running keeps no slot
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=2
    LOCK_LABEL="first holder" lk build sh -c "$(hold_until a)" &
    LOCK_LABEL="second holder" lk build sh -c "$(hold_until b)" &
    wait_for "[ -e '$T/a' ] && [ -e '$T/b' ]"
    LOCK_LABEL="the third build" lk build sh -c "$(stamp c)" &
    check "a third build waits for a slot while two builds hold them" "wait_for \"in_line 'the third build'\" && [ ! -e '$T/c' ]"
    check "status says 2 held, 0 free, 1 waiting, names each holder since when and the build that waits, its level and since when" \
        "seen_all status '^Build slots \(LOCK_BUILD_SLOTS=2\): 2 held, 0 free, 1 waiting\$' \
            '^  HOLDS +slot [12] +medium +pid [0-9]+ +first holder\$' '^  HOLDS +slot [12] +medium +pid [0-9]+ +second holder\$' \
            '^ +holding since [0-9]{2}:[0-9]{2} \([0-9]+ (s|min)\)\$' \
            '^  waits +slot +medium +pid [0-9]+ +the third build\$' \
            '^ +waiting since [0-9]{2}:[0-9]{2} \([0-9]+ (s|min)\), 1st in line\$'"
    check "busy says nothing for builds that hold or wait for a slot" "! lk busy > /dev/null"
    go a
    check "the third build runs once one of the two ends, the other still holding" "wait_for \"[ -s '$T/c' ]\" && [ ! -e '$T/b.end' ]"
    go b; wait
    LOCK_BUILD_SLOTS=1 lk build bash -c "(until [ -e '$T/left.go' ]; do sleep 0.05; done) > /dev/null 2>&1 & echo \$! > '$T/left.pid'"
    LOCK_BUILD_SLOTS=1 lk build true; rc=$?
    check "what a build leaves running keeps no slot: the next build with LOCK_BUILD_SLOTS=1 runs (exit $rc)" \
        "[ $rc = 0 ] && kill -0 \$(cat '$T/left.pid')"
    touch "$T/left.go"
}

case_slots_prio() { # a high build that waits for a slot goes before a medium one that asked first
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_LABEL="the medium build" lk build sh -c "$(stamp m)" &
    wait_for "in_line 'the medium build'"
    LOCK_PRIORITY=high LOCK_LABEL="the high build" lk build sh -c "$(stamp hi)" &
    check "status lists the high build 1st in line and the medium one, which asked first, behind it" \
        "seen_all status '^  waits +slot +high +pid [0-9]+ +the high build\$' '^  yields +slot +medium +pid [0-9]+ +the medium build\$' \
            ', 2nd in line\$'"
    go h; wait
    check "the high build runs before the medium one that asked first" "before hi m"
}

case_slots_kill() { # a holder killed with KILL frees its slot, and the mark a killed waiter left holds nobody back
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=1
    # timeout leads a process group of its own: the KILL to it reaches its lock.sh, flock and command
    LOCK_LABEL="the holder" timeout 30 bash "$L" build sh -c "$(hold_until h)" & hp=$!
    wait_for "[ -e '$T/h' ]"
    LOCK_LABEL="the first waiter" timeout 30 bash "$L" build sh -c "$(stamp w1)" & wp=$!
    wait_for "in_line 'the first waiter'"
    LOCK_LABEL="the second waiter" lk build sh -c "$(stamp w2)" &
    wait_for "[ \"\$(slot_state 'the second waiter')\" = yields ]"
    kill -KILL -- -"$wp"; wait "$wp" 2> /dev/null
    check "the waiter killed with KILL left its mark behind" "[ -n \"\$(slot_state 'the first waiter')\" ]"
    kill -KILL -- -"$hp"; wait "$hp" 2> /dev/null
    check "the holder killed with KILL frees its slot: the second waiter runs, past the first one's mark" \
        "wait_for \"[ -s '$T/w2' ]\" && [ ! -e '$T/h.end' ] && [ ! -e '$T/w1' ]"
    wait
    lk status > /dev/null # it removes what the killed requests left
}

case_slots_lane() { # with the CPUs split a gpu-shared test takes a slot too; a lock.sh build that a build's command
    # runs takes none (waiting for one there would never end)
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_LABEL="vk checks" lkl gpu-shared sh -c "$(stamp gs)" &
    check "a gpu-shared test waits for the slot a build holds" "wait_for \"in_line 'vk checks'\" && [ ! -e '$T/gs' ]"
    go h
    check "it gets the slot once the build ends" "wait_for \"[ -s '$T/gs' ]\" && before h.end gs"
    wait
    LOCK_LABEL="outer build" lk build bash "$L" build sh -c "$(stamp inner)"; rc=$?
    check "a lock.sh build inside a build that holds the only slot runs (exit $rc)" "[ $rc = 0 ] && [ -s '$T/inner' ]"
}

case_slots_hold() { # a hold takes no build slot: with the 3 slots full it is held at once, with the CPUs split and with
    # none. It guards root's zfs pull from measurements, and waiting in the slots' line left the pull unguarded
    local mode i
    for mode in split none; do
        if [ "$mode" = split ]; then export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1; else export LOCK_MEASURE_CPUS= LOCK_BUILD_CPUS=; fi
        for i in 1 2 3; do LOCK_LABEL="$mode build $i" lk build sh -c "$(hold_until "$mode$i")" & done
        wait_for "[ -e '$T/${mode}1' ] && [ -e '$T/${mode}2' ] && [ -e '$T/${mode}3' ]"
        LOCK_LABEL="$mode fourth build" lk build true &
        wait_for "in_line '$mode fourth build'"
        sleep 60 & sp=$!
        LOCK_LABEL="zfs pull" lk hold --pid "$sp" > "$T/held.$mode" &
        check "CPUs split: $mode; with the 3 slots full (a fourth build waits for one) a hold is held at once" \
            "wait_for \"grep -qx held '$T/held.$mode'\" && in_line '$mode fourth build'"
        kill "$sp"; go "${mode}1"; go "${mode}2"; go "${mode}3"; wait
    done
}

case_slots_measure() { # a measurement that asks while a build waits for a slot runs before that build once the holder
    # ends: no slot is taken while a measurement holds the CPU lock
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lkl build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_LABEL="the waiting build" lkl build sh -c "$(stamp b)" &
    wait_for "in_line 'the waiting build'"
    LOCK_DRAIN=5 LOAD_MAX=1000 lkl measure sh -c "$(stamp m)" 2> /dev/null &
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    check "status says no slot is taken while the measurement holds the CPU lock" \
        "seen status '^ +none takes a slot while the measurement holds the CPU lock\$'"
    go h; wait
    check "the measurement runs before the build that waited for a slot" "before m b"
}

case_slots_cpu() { # with no CPUs split the slots count the builds that take the CPU lock shared: a third waits for one of
    # two to end, holding no CPU lock, and a measurement that asks meanwhile still goes before a build that waits
    export LOCK_BUILD_SLOTS=2
    LOCK_LABEL="first holder" lk build sh -c "$(hold_until a)" &
    LOCK_LABEL="second holder" lk build sh -c "$(hold_until b)" &
    wait_for "[ -e '$T/a' ] && [ -e '$T/b' ] && [ \$(inkernel cpu HOLDS READ) = 2 ]"
    LOCK_LABEL="the third build" lk build sh -c "$(stamp c)" &
    # inkernel is read again until it says 2: a read of /proc/locks can miss a line or give one twice (above seen)
    check "a third build waits for a slot, holding no CPU lock" \
        "wait_for \"in_line 'the third build' && [ \\\$(inkernel cpu HOLDS READ) = 2 ]\" && [ ! -e '$T/c' ]"
    go a
    check "it runs once one of the two ends, the other still holding" "wait_for \"[ -s '$T/c' ]\" && [ ! -e '$T/b.end' ]"
    LOCK_LABEL="the next holder" lk build sh -c "$(hold_until n)" &
    wait_for "[ -e '$T/n' ]"
    LOAD_MAX=1000 LOCK_LABEL="the timing" lk measure sh -c "$(stamp m)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    LOCK_LABEL="the late build" lk build sh -c "$(stamp l)" &
    wait_for "in_line 'the late build'"
    go b
    check "with a slot free the late build still gives way to the measurement that waits" \
        "wait_for \"lk status | grep -qE '^  yields +shared +medium +pid [0-9]+ +the late build'\" && [ ! -e '$T/l' ]"
    go n; wait
    check "the measurement runs before it" "before m l"
}

case_slots_value() { # LOCK_BUILD_SLOTS takes a whole number from 1; any other value stops the call, named with the default
    local v
    for v in 0 x '' 1.5 -1 03; do
        LOCK_BUILD_SLOTS=$v lk build touch "$T/ran" 2> "$T/err"; rc=$?
        check "LOCK_BUILD_SLOTS='$v' is refused on a build (exit $rc), its command not run: $(cat "$T/err")" \
            "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qxF \"lock.sh: LOCK_BUILD_SLOTS='$v' is not a whole number from 1 to 999999 (such as 3); unset, it is 3\" '$T/err'"
    done
    LOCK_BUILD_SLOTS=0 LOAD_MAX=1000 lk measure touch "$T/ran" 2> "$T/err"; rc=$?
    check "on a measurement too (exit $rc)" "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qF \"LOCK_BUILD_SLOTS='0'\" '$T/err'"
    LOCK_BUILD_SLOTS=0 lk hold --pid $$ 2> "$T/err"; rc=$?
    check "on a hold too (exit $rc)" "[ $rc = 2 ] && grep -qF \"LOCK_BUILD_SLOTS='0'\" '$T/err'"
    LOCK_BUILD_SLOTS=none lk status > /dev/null 2> "$T/err"; rc=$?
    check "and on status (exit $rc)" "[ $rc = 2 ] && grep -qF \"LOCK_BUILD_SLOTS='none'\" '$T/err'"
    LOCK_BUILD_SLOTS=1 lk build touch "$T/ran"; rc=$?
    check "LOCK_BUILD_SLOTS=1 is taken (exit $rc)" "[ $rc = 0 ] && [ -e '$T/ran' ]"
    check "unset, status says 3, the default" "seen status '^Build slots \(3, the default\): 0 held, 3 free, 0 waiting\$'"
}

# the slots can change while builds wait (LOCK_BUILD_SLOTS read again at each look)
case_watched() { # a build that has not started waits while a GPU request labelled "$LOCK_WATCHED..." ("a person watches" by default) holds or waits for
    # the GPU, and starts by itself once none is left; a build that runs goes on; another label keeps no build out; status
    # says why and for whom; the caller's timeout ends the wait, said
    local rc
    LOCK_LABEL="agent game" lk gpu sh -c "$(hold_until o)" &
    wait_for "[ -e '$T/o' ]"
    LOCK_LABEL="free build" lk build sh -c "$(stamp f)"; rc=$?
    check "watched: a GPU request of another label keeps no build out (exit $rc)" "[ $rc = 0 ] && [ -s '$T/f' ]"
    go o; wait
    LOCK_LABEL="running build" lk build sh -c "$(hold_until r)" &
    wait_for "[ -e '$T/r' ]"
    LOCK_LABEL="a person watches: a game" lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    LOCK_LABEL="late build" lk build sh -c "$(stamp b)" 2> "$T/b.err" &
    seen_all status "waits +build +medium +pid [0-9]+ +late build" \
        "waits for 'a person watches: a game' \(pid [0-9]+\) to end, since"
    go r
    wait_for "[ -s '$T/r.end' ]"
    check "watched: the build that ran when the game began went on beside it" "[ -s '$T/r.end' ] && [ ! -e '$T/g.end' ]"
    timeout 3 bash "$L" build sh -c "$(stamp t)" 2> "$T/t.err"; rc=$?
    check "watched: the caller's timeout ends a build that waits (exit $rc), said with for whom and its status" \
        "[ $rc = 124 ] && [ ! -e '$T/t' ] && grep -qE \"TERM after [0-9]+ s waiting for 'a person watches: a game' \\(pid [0-9]+\\) to end: the build did not start \\(exit 143\\)\" '$T/t.err'"
    check "watched: the build that asked during the game has not run while it holds the GPU" "[ ! -e '$T/b' ]"
    go g; wait
    check "watched: it ran by itself once the game ended" "before g.end b"
    check "watched: it said for whom it waited, and when it went on" \
        "grep -q \"the build waits for 'a person watches: a game' (pid [0-9]*, lock.sh gpu) to end\" '$T/b.err' && grep -q 'the build goes on' '$T/b.err'"
    # a game of his that waits for the GPU, another run holding it, keeps the builds out too
    LOCK_LABEL="agent game" lk gpu sh -c "$(hold_until a)" &
    wait_for "[ -e '$T/a' ]"
    LOCK_LABEL="a person watches: next" lk gpu sh -c "$(hold_until n)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    LOCK_LABEL="build two" lk build sh -c "$(stamp b2)" 2>/dev/null &
    seen_all status "waits for 'a person watches: next' \(pid [0-9]+\) to end"
    check "watched: a build waits while his game waits for the GPU" "[ ! -e '$T/b2' ]"
    go a
    wait_for "[ -e '$T/n' ]"
    check "watched: and while that game then holds it" "[ ! -e '$T/b2' ]"
    go n; wait
    check "watched: it ran once that game ended" "before n.end b2"
}

case_watched_split() { # the same with the CPUs split: a build waits for his game out of the slots' line, then runs
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    LOCK_LABEL="a person watches: split" lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    LOCK_LABEL="split build" lk build sh -c "$(stamp b)" 2>/dev/null &
    seen_all status "waits +build +medium +pid [0-9]+ +split build" "waits for 'a person watches: split'"
    check "watched_split: the build is in no slot's line while it waits" "! in_line 'split build' && [ ! -e '$T/b' ]"
    go g; wait
    check "watched_split: it ran once the game ended" "before g.end b"
}

case_slots_live() { # lock.sh slots N sets the count for every request from then on, those that wait included: raised,
    # a waiting build starts; lowered with more holding, a new build waits until fewer than N hold; a bad N is refused
    # with the count in effect, a bad file stops the call, LOCK_BUILD_SLOTS in a shell still wins there
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    unset LOCK_BUILD_SLOTS
    check "with no file, slots says 3, the default" "[ \"\$(lk slots)\" = 'build slots: 3, the default' ]"
    lk slots 1 > "$T/out"; rc=$?
    check "slots 1 is written (exit $rc), saying what it was: $(cat "$T/out")" \
        "[ $rc = 0 ] && grep -qxF 'lock.sh: build slots 1 (was 3, the default); the requests that wait take it within a second' '$T/out' && [ \"\$(cat '$T/build-slots')\" = 1 ]"
    LOCK_LABEL="first holder" lk build sh -c "$(hold_until a)" &
    wait_for "[ -e '$T/a' ]"
    LOCK_LABEL="the raised build" lk build sh -c "$(hold_until b)" &
    check "with 1 slot a second build waits" "wait_for \"in_line 'the raised build'\" && [ ! -e '$T/b' ]"
    lk slots 2 > /dev/null
    check "raised to 2 while it waits, it starts, the first still holding" "wait_for \"[ -e '$T/b' ]\" && [ ! -e '$T/a.end' ]"
    lk slots 1 > /dev/null
    LOCK_LABEL="the lowered build" lk build sh -c "$(stamp c)" &
    check "lowered to 1 with 2 holding, a third build waits" "wait_for \"in_line 'the lowered build'\" && [ ! -e '$T/c' ]"
    check "status says where the count comes from: lock.sh slots 1, 2 held, 0 free, 1 waiting" \
        "seen status '^Build slots \(lock.sh slots 1\): 2 held, 0 free, 1 waiting\$'"
    go a
    wait_for "[ -s '$T/a.end' ]" && sleep 2.5 # two of its turns: a broken rule takes slot 1 in one
    check "slot 1 freed with slot 2 still held, the third still waits (1 held is not under 1)" "[ ! -e '$T/c' ]"
    go b
    check "it runs once none holds" "wait_for \"[ -s '$T/c' ]\""
    wait
    lk slots x 2> "$T/err"; rc=$?
    check "slots x is refused (exit $rc), naming the count that stays: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -qxF \"lock.sh: slots takes a whole number from 1 to 999999, not 'x': it stays 1\" '$T/err' && [ \"\$(cat '$T/build-slots')\" = 1 ]"
    check "LOCK_BUILD_SLOTS in a shell wins there, and slots says so with the file's count" \
        "[ \"\$(LOCK_BUILD_SLOTS=4 lk slots)\" = 'build slots: 4, from LOCK_BUILD_SLOTS in this shell (1 without it)' ] && LOCK_BUILD_SLOTS=4 lk status | grep -q '^Build slots (LOCK_BUILD_SLOTS=4)'"
    echo bad > "$T/build-slots"
    lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "a file holding 'bad' stops a build (exit $rc), its command not run, naming the file and the value" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qxF \"lock.sh: $T/build-slots holds 'bad', not a whole number from 1 to 999999: lock.sh slots N sets it (3 when the file is gone)\" '$T/err'"
    lk slots 3 > "$T/out"; rc=$?
    check "slots 3 mends it (exit $rc): $(cat "$T/out")" "[ $rc = 0 ] && grep -qF \"(was 'bad', which no call took)\" '$T/out' && lk build true"
}

cases="before wait_free share gpu_basic yield misc leftover fd superblock comm misread
    refuse low_measure low_load running high_measure equal fifo file gpu race shared stale gpu_kill gpu_shared
    busy notice hold patience retry behind minutes gpu_wait gpu_backoff split split_gpu_shared gap gap_line gap_full
    drain load_wait nice badcpus slots slots_prio slots_kill slots_lane slots_hold slots_measure slots_cpu slots_value slots_live
    watched watched_split"
R=$(mktemp -d)
for c in $cases; do
    (
        T=$R/$c; mkdir "$T"; export CLAUDE_LOCK_DIR=$T
        "case_$c"
        check "$c: no label or mark is left behind" "[ -z \"\$(find '$T/who' '$T/prio' -type f)\" ]"
    ) > "$R/$c.out" 2>&1 &
done
wait
for c in $cases; do cat "$R/$c.out"; done
grep -q '^FAIL' "$R"/*.out && fail=1
rm -r "$R"
[ "$fail" = 0 ] && echo "machine-lock: passed" || { echo "machine-lock: FAILED"; exit 1; }
