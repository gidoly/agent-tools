#!/bin/bash
# lock.sh: one machine, several sessions and agents. Locks taken in a fixed order, so nobody deadlocks and no run
# lands inside a timing measurement.
#   lock.sh build   CMD...  shared CPU lock at nice 19: builds, ctest, recompiles, anything that tolerates company. With
#                           the CPUs split (below), the builds' lock instead, on the builds' CPUs: it waits for no
#                           measurement and keeps none out. It does not start while a GPU request labelled
#                           "$LOCK_WATCHED..." holds or waits (a person plays it), and starts by itself once none does
#   lock.sh measure CMD...  exclusive CPU lock, then the builds' lane drained, then waits (LOCK_LOAD_WAIT at most) for
#                           the CPUs busy under LOAD_MAX (default 2), with the CPUs split only the measurement's,
#                           and the command runs on them
#   lock.sh gpu     CMD...  the exclusive GPU lock, then the shared CPU lock: a game, an emulator, a Vulkan run
#   lock.sh gpu-shared CMD... the GPU lock shared, then the shared CPU lock: a correctness test that times nothing (a
#                           headless Vulkan check); several run at once, none beside a gpu or gpu-measure run. With
#                           the CPUs split, the builds' lock in place of the CPU lock, on the builds' CPUs at nice 19
#                           A gpu or gpu-shared request holds nothing while it waits for the GPU, and with the GPU
#                           it waits GPU_CPU_WAIT seconds (default 10) for the CPU lock, else it gives the GPU back
#                           and asks again: so it never keeps a measurement or a gpu-measure run out while it waits
#   lock.sh gpu-measure CMD... exclusive CPU lock, then the exclusive GPU lock: a timed GPU run
#   lock.sh status          who holds, waits and yields for each lock, with the level and label each declared
#   lock.sh line            the same in one short line, for the status bar ("cpu timing x +2 | gpu free")
#   lock.sh watch           status every 2 s (for a terminal left open)
#   lock.sh notice MINUTES  posts, under LOCK_LABEL, that timing work or a game is coming for MINUTES (0 takes it back)
#   lock.sh busy            exit 0, one line each, while a measurement, a game or a timed GPU run holds or waits, or a
#                           notice other than LOCK_LABEL's stands; exit 1 when none does: for a background job to wait
#   lock.sh hold --pid PID  the CPU lock shared, as a build takes it, until PID ends; prints "held" once it has it: for
#                           a job of another user (root's backup) that runs this as this user and its own command itself
#   lock.sh wait-free MINUTES  waits until busy says nothing, MINUTES at most: exit 0 free, 3 still busy (what keeps it
#                           on stderr). An agent waits through this, never longer than its prompt cache lives (an hour)
#   lock.sh slots [N]       how many builds run at once, and where that comes from; with N, sets it for every request
#                           from then on, those that already wait included (they read it again each second)
# LOCK_PRIORITY=urgent|high|medium|low orders the requests that wait. Unset, the file priorities in the lock folder
# gives it, by lines "<label prefix> <level>" (the longest prefix the label starts with wins), else it is medium.
# LOCK_BUILD_GAP (minutes, default 10): a measurement not started yet lets in first the builds and holds that waited
#                           for measurements that long, so measurements one after another never keep builds out. The
#                           wait counts from the first measurement waited for until the command runs, through the
#                           slots' line; a build that waits while every build slot is held counts only once one is free
# LOCK_PATIENCE (minutes, default 15): an exclusive request on the CPU lock that shared holders still keep out that long
# after it asked defers: the shared requests stop giving way to it, and it gets in whenever the CPU lock is free.
# LOCK_RETRY (minutes, default 15): it asks again that long after it deferred, once the holders that kept it out are
# gone.
# LOCK_DRAIN (minutes, default 2): with the CPUs split, a measurement that holds the CPU lock and waits that long for the
# builds and tests of the builds' lane to end gives the CPU lock back, so the builds behind it go on, and asks again once
# the holders that kept it out are gone.
# LOCK_LOAD_WAIT (minutes, default 2): a measurement that holds the CPU lock (and with the CPUs split the builds' lane)
# and waits that long for the CPUs busy to fall under LOAD_MAX gives them back, so the builds behind it go on, and asks
# again. The four take whole or decimal minutes; any other value stops the call.
# LOCK_BUILD_SLOTS (a whole number from 1): how many builds run at once (with the CPUs split the gpu-shared tests too;
# a hold takes none); the others wait, the higher level first, then the one that asked first. Unset, the number
# lock.sh slots N wrote in the lock folder's build-slots, else 3. Any other value, in either, stops the call. A request
# inside one that holds a slot (a lock.sh build its command runs) takes none
# LOCK_MEASURE_CPUS and LOCK_BUILD_CPUS (CPU lists, such as 0-3,6-9): the CPUs a measurement runs on and those the
# builds, holds and gpu-shared tests run on, at the same time. Unset, the topology gives them (every core but the last
# two to measurements, from 4 cores up, each with its siblings, and none of the CPUs the lock folder's bad-cpus file
# lists); both set empty, no split: builds take the CPU lock
# shared and give way to measurements, as before. Split, taskset must be on PATH.
# LOCK_WATCHED is the label prefix of a game a person plays, which no build starts beside (default "a person watches").
# LOCK_LABEL names what a command is in status (default: its command line). CLAUDE_LOCK_DIR moves the locks
# (default ~/.local/state/claude-locks). LOCK_PROC_LOCKS reads a file in place of /proc/locks (the gate test's). The
# exit status is the command's. A TERM, INT or HUP to a measure, gpu, gpu-shared or gpu-measure lock.sh whose command
# runs goes on to the command, and the locks stay held until it ends.
set -u
D=${CLAUDE_LOCK_DIR:-$HOME/.local/state/claude-locks}
PROC_LOCKS=${LOCK_PROC_LOCKS:-/proc/locks} # the gate test gives a file of its own
CPU=$D/cpu.lock GPU=$D/gpu.lock BUILDL=$D/build.lock WHO=$D/who P=$D/prio PRIOS=$D/priorities NOTES=$D/notices
SLOTS=$D/slots SLOTN=$D/build-slots
LEVELS="urgent, high, medium, low"
mkdir -p "$WHO" "$P" "$NOTES" "$SLOTS"
[ -e "$CPU" ] || : > "$CPU"
[ -e "$GPU" ] || : > "$GPU"
[ -e "$BUILDL" ] || : > "$BUILDL"

usage() { awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "$0"; exit 2; }

lock_dev() { # in LDEV the device /proc/locks names the lock folder's file system by, "MAJ MIN" in decimal; a failure stops
    # the call. It is the superblock's, which findmnt reads from mountinfo; stat's st_dev is not: btrfs gives each
    # subvolume a device of its own (stat 0:58, /proc/locks 0:35 on one machine), so no lock in a folder there was found
    local m
    m=$(findmnt -no MAJ:MIN -T "$D" 2>/dev/null | tr -d ' ')
    [[ $m =~ ^[0-9]+:[0-9]+$ ]] || { echo "lock.sh: findmnt -no MAJ:MIN -T '$D' gave '$m', not the device of its file system" \
        "(findmnt is util-linux)" >&2; exit 2; }
    LDEV="${m%:*} ${m#*:}"
}

key() { # FILE: the device and inode /proc/locks names a file of the lock folder by ("00:24:660878"), as the kernel
    # prints them
    printf '%02x:%02x:%s' $LDEV "$(stat -L -c %i "$1")"
}

locks() { # FILE: its lines of /proc/locks, the holders and the waiters ("->")
    locks_k "$(key "$1")"
}

proc_locks() { # the lines of /proc/locks, read two times, each line once, its number made 0. The kernel gives at most
    # a page each read() and starts the next at a count of lines: a lock that comes or goes before it moves the others
    # by one, and the read misses a line or gives one twice. A lock held the whole time was missing from 1 read in 30230
    # beside a test run, and a measurement that saw its blocker gone asked again too early, then deferred to the next
    # build for good. A line one read misses the other has. awk reads each one through, and bash's read, which reads
    # ahead and seeks back, got lines cut short while locks came and went
    { cat "$PROC_LOCKS"; cat "$PROC_LOCKS"; } 2>/dev/null | awk '{ $1 = "0:" } !seen[$0]++'
}

locks_k() { # KEY: the same by its key
    proc_locks | awk -v k="$1" '($2 == "->" ? $7 : $6) == k'
}

cpus_of() { # LIST: the CPUs of a CPU list ("0-3,6-9"), one per line
    local r
    for r in ${1//,/ }; do
        if [[ $r == *-* ]]; then seq "${r%-*}" "${r#*-}"; else echo "$r"; fi
    done
}

stat_sum() { # LIST: the busy and the total ticks of the CPUs of LIST in /proc/stat, of all of them when LIST is empty
    if [ -z "$1" ]; then awk '/^cpu /{print $2+$3+$4+$7+$8+$9, $2+$3+$4+$5+$6+$7+$8+$9}' /proc/stat; return; fi
    awk -v l="$(cpus_of "$1" | paste -sd, -)" 'BEGIN { n = split(l, c, ","); for (i = 1; i <= n; i++) want["cpu" c[i]] = 1 }
        $1 in want { b += $2+$3+$4+$7+$8+$9; t += $2+$3+$4+$5+$6+$7+$8+$9 } END { print b + 0, t + 0 }' /proc/stat
}

cpu_busy() { # [LIST]: the CPUs busy over a second, from /proc/stat, of LIST or of all of them: what runs, never what
    # waits on a disk, which the loadavg counts too (2026-11-12: loadavg 14 with the CPU idle held an exclusive request,
    # and everyone, for 9 min)
    local a b n
    if [ -n "${1:-}" ]; then n=$(cpus_of "$1" | wc -l); else n=$(nproc); fi
    a=$(stat_sum "${1:-}")
    sleep 1 8>&-
    b=$(stat_sum "${1:-}")
    awk -v a="$a" -v b="$b" -v n="$n" 'BEGIN { split(a, x, " "); split(b, y, " "); t = y[2] - x[2]
        printf "%.1f", (t > 0 ? (y[1] - x[1]) / t * n : 0) }'
}
load_ok() { busy=$(cpu_busy "$MC") && [ -n "$busy" ] && awk -v b="$busy" -v m="${LOAD_MAX:-2}" 'BEGIN { exit !(b + 0 < m + 0) }'; }

# The CPUs split: with five agents at work the CPUs were never under
# LOAD_MAX, and a measurement waited for hours. A measurement runs on CPUs of its own, the builds and the tests that time
# nothing on the others at nice 19, at the same time. On a Ryzen 5 7500F (6 cores, 12 CPUs) that is cores 0 to 3 with
# their siblings (CPUs 0-3 and 6-9) for measurements and cores 4 and 5 (CPUs 4, 5, 10, 11) for the rest: no core shared.
cpu_split() { # in MC and BC the measurement's and the builds' CPU lists, both empty for no split; a wrong value stops
    local v name l core c cores n mc= bc=
    if [ -n "${LOCK_MEASURE_CPUS+set}" ] || [ -n "${LOCK_BUILD_CPUS+set}" ]; then
        MC=${LOCK_MEASURE_CPUS:-} BC=${LOCK_BUILD_CPUS:-}
        for name in LOCK_MEASURE_CPUS LOCK_BUILD_CPUS; do
            v=${!name:-}
            [[ $v =~ ^([0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*)?$ ]] && continue
            echo "lock.sh: $name='$v' is not a CPU list (such as 0-3,6-9); unset, the topology gives it" >&2
            return 2
        done
        if { [ -z "$MC" ] && [ -n "$BC" ]; } || { [ -n "$MC" ] && [ -z "$BC" ]; }; then
            echo "lock.sh: LOCK_MEASURE_CPUS='$MC' and LOCK_BUILD_CPUS='$BC': both CPU lists, or both empty for no split" >&2
            return 2
        fi
    else
        # every core but the last two to measurements, from 4 cores up; a core's CPUs are its siblings. A CPU the lock
        # folder's bad-cpus file lists (a comma list) is in neither: a core that faults kills what runs on it (2026-11-24,
        # core 2; on 2026-11-26 a measurement the default had put on it died there)
        local bad=
        if [ -s "$D/bad-cpus" ]; then
            bad=$(tr -d ' \n' < "$D/bad-cpus")
            [[ $bad =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo "lock.sh: $D/bad-cpus holds '$bad', not a comma list of CPUs (such as 2,8)" >&2; return 2; }
        fi
        cores=$(lscpu -p=CPU,CORE 2>/dev/null | awk -F, '!/^#/ { print $2 }' | sort -nu)
        n=$(printf '%s\n' "$cores" | grep -c .)
        if [ "$n" -ge 4 ]; then
            while IFS=, read -r c core; do
                case $c in '#'*|'') continue ;; esac
                case ",$bad," in *",$c,"*) continue ;; esac
                if [ "$core" -lt "$(printf '%s\n' "$cores" | sed -n "$((n - 1))p")" ]; then mc="$mc${mc:+,}$c"; else bc="$bc${bc:+,}$c"; fi
            done < <(lscpu -p=CPU,CORE 2>/dev/null)
        fi
        MC=$mc BC=$bc
    fi
    if [ -n "$MC" ] && ! command -v taskset > /dev/null; then
        echo "lock.sh: the CPUs split (measurements on $MC, builds on $BC) needs taskset (util-linux), not on PATH" >&2
        return 2
    fi
    return 0
}

rank() { # LEVEL: its order in r, urgent 4 to low 1. A request from before levels has none, and counts as medium
    case $1 in urgent) r=4 ;; high) r=3 ;; low) r=1 ;; *) r=2 ;; esac
}

priorities() { # MODE LABEL: "level" prints the level the priorities file gives LABEL (medium when no line matches),
    # "list" its lines. A line without a known level stops both, with exit 2.
    awk -v mode="$1" -v label="$2" -v file="$PRIOS" -v levels="$LEVELS" -v q="'" '
        /^[ \t]*(#|$)/ { next }
        {
            sub(/[ \t\r]+$/, "")
            if (NF < 2) err = sprintf("%s%s%s needs a label prefix and a level", q, $0, q)
            else if ($NF !~ /^(urgent|high|medium|low)$/)
                err = sprintf("%s%s%s is not a level; the levels are %s", q, $NF, q, levels)
            if (err != "") { printf "lock.sh: %s line %d: %s\n", file, NR, err > "/dev/stderr"; bad = 1; exit 2 }
            p = $0; sub(/[ \t]+[^ \t]+$/, "", p); sub(/^[ \t]+/, "", p)
            list = list (list == "" ? "" : "; ") "\"" p "\" " $NF
            if (index(label, p) == 1 && length(p) > best) { best = length(p); level = $NF }
        }
        END { if (bad) exit 2; if (mode == "list") print list; else print (level == "" ? "medium" : level) }
    ' "$PRIOS"
}

choose_level() { # the command: this request's level, from LOCK_PRIORITY, else the priorities file, else medium
    if [ -n "${LOCK_PRIORITY+set}" ]; then
        case $LOCK_PRIORITY in urgent|high|medium|low) echo "$LOCK_PRIORITY"; return ;; esac
        echo "lock.sh: LOCK_PRIORITY='$LOCK_PRIORITY' is not a level; the levels are $LEVELS" >&2
        return 2
    fi
    if [ -e "$PRIOS" ]; then priorities level "${LOCK_LABEL:-$*}"; else echo medium; fi
}

minutes() { # NAME DEFAULT: in mins the minutes the variable NAME gives, DEFAULT when it is unset, and in us the same
    # in microseconds. Anything but whole or decimal minutes stops the call (exit 2), with the value given
    if [ -n "${!1+set}" ]; then mins=${!1}; else mins=$2; fi
    if ! [[ $mins =~ ^[0-9]{1,6}([.][0-9]{1,6})?$ ]]; then
        echo "lock.sh: $1='$mins' is not a number of minutes from 0 to 999999 (such as 10 or 0.5); unset, it is $2" >&2
        return 2
    fi
    us=$(LC_ALL=C awk -v m="$mins" 'BEGIN { printf "%.0f", m * 60000000 }')
}

waits_given() { # the patience of an exclusive request (LOCK_PATIENCE, LOCK_RETRY, LOCK_DRAIN), read by every request
    # that takes a lock, so that a wrong value shows on the first call that has it
    minutes LOCK_PATIENCE 15 || return 2
    patience=$us patience_min=$mins
    minutes LOCK_RETRY 15 || return 2
    retry=$us retry_min=$mins
    minutes LOCK_DRAIN 2 || return 2
    drain=$us drain_min=$mins
    minutes LOCK_LOAD_WAIT 2 || return 2
    loadwait=$us loadwait_min=$mins
    slots_given
}

slots_file() { # the count lock.sh slots N wrote in nfile, 3 in nfile when there is none; nfsrc says which. 2 when the
    # file holds anything but a whole number from 1 (nfile then holds what it read)
    nfile=3 nfsrc=default
    [ -e "$SLOTN" ] || return 0
    nfile=; read -r nfile 2>/dev/null < "$SLOTN"; nfsrc=file
    [[ $nfile =~ ^[1-9][0-9]{0,5}$ ]]
}

slots_given() { # nslots: LOCK_BUILD_SLOTS when set, else slots_file's; nsrc says which (env, file, default). Anything
    # but a whole number from 1 stops the call (exit 2)
    local unset_is
    if [ -n "${LOCK_BUILD_SLOTS+set}" ]; then
        nslots=$LOCK_BUILD_SLOTS nsrc=env
        [[ $nslots =~ ^[1-9][0-9]{0,5}$ ]] && return 0
        if ! slots_file; then unset_is="'$nfile' in $SLOTN, which stops the call too"
        elif [ "$nfsrc" = file ]; then unset_is="$nfile, set by lock.sh slots"; else unset_is=3; fi
        echo "lock.sh: LOCK_BUILD_SLOTS='$nslots' is not a whole number from 1 to 999999 (such as 3); unset, it is $unset_is" >&2
        return 2
    fi
    if slots_file; then nslots=$nfile nsrc=$nfsrc; return 0; fi
    echo "lock.sh: $SLOTN holds '$nfile', not a whole number from 1 to 999999: lock.sh slots N sets it (3 when the file is gone)" >&2
    return 2
}

slots_set() { # [N]: says the count in effect and where it comes from; with N, writes it for every request from then on
    local was
    if [ $# -eq 0 ]; then
        slots_given || return 2
        case $nsrc in
            env) slots_file && was="$nfile without it" || was="'$nfile' in $SLOTN without it, which stops every call"
                echo "build slots: $nslots, from LOCK_BUILD_SLOTS in this shell ($was)" ;;
            file) echo "build slots: $nslots, set by lock.sh slots" ;;
            *) echo "build slots: $nslots, the default" ;;
        esac
        return 0
    fi
    if slots_file; then [ "$nfsrc" = file ] && was=$nfile || was="3, the default"; else was="'$nfile', which no call took"; fi
    if ! [[ $1 =~ ^[1-9][0-9]{0,5}$ ]]; then
        echo "lock.sh: slots takes a whole number from 1 to 999999, not '$1': it stays $was" >&2
        return 2
    fi
    mkdir -p "$D" && printf '%s\n' "$1" > "$SLOTN.$$" && mv -f "$SLOTN.$$" "$SLOTN" || return 2
    echo "lock.sh: build slots $1 (was $was); the requests that wait take it within a second"
    [ -z "${LOCK_BUILD_SLOTS+set}" ] ||
        echo "lock.sh: LOCK_BUILD_SLOTS='$LOCK_BUILD_SLOTS' in this shell still sets this shell's requests, not $1" >&2
    return 0
}

ppid_of() { # PID: its parent in pp, empty once it is gone
    local s; pp=
    read -r s 2>/dev/null < "/proc/$1/stat" || return 0
    s=${s##*) }; s=${s#* }; pp=${s%% *}
}

started() { # PID: in since, when it started (clock ticks after boot), empty once it is gone. A mark whose pid
    # started at another time was left by a process that was killed, its pid taken since by another
    local s; since=
    read -r s 2>/dev/null < "/proc/$1/stat" || return 0
    set -- ${s##*) }; since=${20:-}
}

register() { # the command: the label and level of this request, for status and the others; removed when it ends
    trap 'rm -f "$WHO/$$" "$P/$$" "$P/$$.cpu" "$P/$$.cpu.tmp" "$P/$$.gpu" "$P/$$.gpu.tmp" "$P/$$.slot" "$P/$$.slot.tmp" "$P/$$.bwait" "$P/$$.watch" "$P/$$.watch.tmp"' EXIT
    started $$; since0=$since
    printf '%s\n' "$level" > "$P/$$"
    printf '%s\n' "${LOCK_LABEL:-$*}" | cut -c1-100 > "$WHO/$$"
}

level_of() { # PID: in lv, the level of the request PID belongs to (its nearest ancestor with a label), and in rq that
    # request's pid; medium and no rq for a request from before levels and for a process outside lock.sh
    local p=$1; lv=medium; rq=
    while [ -n "$p" ] && [ "$p" != 0 ] && [ "$p" != 1 ]; do
        if [ -s "$WHO/$p" ]; then rq=$p; read -r lv 2>/dev/null < "$P/$p" || lv=medium; return 0; fi
        ppid_of "$p"; p=$pp
    done
}

# Who waits goes by level. flock hands a shared lock at once to whoever asks while an exclusive one waits, so with
# builds always coming a measurement never ran (2026-11-03: two waited over two hours behind 18 shared holders): a
# shared request gives way to an exclusive one that waits at its level or higher. Shared requests never wait for
# each other, so that is all a shared one gives way to. An exclusive request gives way to any request of a higher
# level, and so does a low measurement to the builds that outrank it.
gives_way() { # MINE THEIRS RANK [SINCE PID STATE]: does this request, of kind MINE, give way to one of kind THEIRS at
    # rank RANK? A shared one gives way to an exclusive one of its rank or higher; an exclusive one to a higher rank, and
    # to an exclusive one of its own rank that asked first (SINCE, then PID) and does not defer. The kernel hands a freed
    # lock to any of its waiters, so without that an urgent edenprobe waited from 13:50 behind urgent jobs that asked
    # after it (2026-11-18): the one the kernel picks gives the lock back to the first, which takes it
    if [ "$1" = shared ]; then [ "$2" = exclusive ] && [ "$3" -ge "$mine" ]; return; fi
    [ "$3" -gt "$mine" ] && return 0
    [ "$2" = exclusive ] && [ "$3" = "$mine" ] && [ -n "${4:-}" ] && [ "${6:-}" != defers ] || return 1
    [ "$4" -lt "$since0" ] || { [ "$4" = "$since0" ] && [ "$5" -lt "$$" ]; }
}

defers() { # PID LOCK: does request PID wait for LOCK deferring, its LOCK_PATIENCE run out (its mark says so)
    local k l s state rest
    read -r k l s state rest 2>/dev/null < "$P/$1.$2" && [ "$state" = defers ] || return 1
    started "$1"; [ "$since" = "$s" ]
}

outranked() { # LOCK KIND: does a request this one gives way to wait for LOCK (cpu or gpu)? A request of this
    # version marks itself while it waits, and a shared one keeps its mark while it runs (no exclusive one can hold
    # the lock then); the kernel's queue adds the requests from before levels, as medium. A shared request gives
    # no way to an exclusive one that defers: that one waits in the kernel's queue as well, and is passed over there.
    local lock=$1 kind=$2 f p k l s state rest fk
    for f in "$P"/*."$lock"; do
        p=${f##*/}; p=${p%%.*}
        [ "$p" = "$$" ] && continue
        read -r k l s state rest 2>/dev/null < "$f" || continue
        started "$p"; [ "$since" = "$s" ] || continue
        [ "$kind$state" = shareddefers ] && continue
        rank "$l"; gives_way "$kind" "$k" "$r" "$s" "$p" "$state" && return 0
    done
    if [ "$lock" = cpu ]; then
        fk=$CPUK
        for f in "$WHO"/*.yield; do # a build from before levels that yields
            [ -e "$f" ] || continue
            p=${f##*/}; kill -0 "${p%.yield}" 2>/dev/null || continue
            gives_way "$kind" shared 2 && return 0
        done
    else
        fk=$GPUK
    fi
    while read -r s; do
        set -- $s
        [ "$2" = "->" ] || continue
        if [ "$5" = WRITE ]; then k=exclusive; else k=shared; fi
        [ "$kind$k" = sharedshared ] && continue
        level_of "$6"
        [ "$kind" = shared ] && [ -n "$rq" ] && defers "$rq" "$lock" && continue
        rank "$lv"; gives_way "$kind" "$k" "$r" && return 0
    done < <(locks_k "$fk")
    return 1
}

mark() { # LOCK KIND STATE: this request waits for LOCK as KIND, yielding or asking the kernel, for the others to see
    printf '%s %s %s %s\n' "$2" "$level" "$since0" "$3" > "$P/$$.$1.tmp" && mv -f "$P/$$.$1.tmp" "$P/$$.$1"
}

give_way() { # LOCK KIND: wait, marked as yielding, while a request this one gives way to waits for LOCK; then mark
    # it as asking the kernel
    if outranked "$1" "$2"; then
        mark "$1" "$2" yields
        while outranked "$1" "$2"; do sleep 1 8>&- 9>&-; done
    fi
    mark "$1" "$2" asks
}

# An exclusive request makes the shared ones give way, and a holder that runs for hours kept 25 builds waiting behind
# a measurement that could not get in (three times in one day). So patience is bounded: LOCK_PATIENCE
# after it asked, while shared holders keep it out, the request defers. It stays in the kernel's queue, which hands it
# the lock whenever the holders all leave, but the shared requests stop giving way to it. It asks again LOCK_RETRY after
# it deferred, once the holders that kept it out are gone: asking while one of them holds keeps the builds out for
# nothing, since it cannot get in before that one leaves. Behind an exclusive holder it never defers: nothing runs
# beside that one anyway, and builds let in by then would take the lock from it when that one ends.
xmark() { # STATE: this exclusive request's mark on the CPU lock, with what status shows of its wait; written on a change
    local m="exclusive $level $since0 $1 $waited $asked $deferred $asks_at $patience $patience_min $retry_min ${blockers:--}"
    [ "$m" = "$marked" ] && return 0
    printf '%s\n' "$m" > "$P/$$.cpu.tmp" && mv -f "$P/$$.cpu.tmp" "$P/$$.cpu" && marked=$m
}

cpu_holders() { # in hs the pids that hold the CPU lock, as /proc/locks lists them, and in hx 1 when one holds it exclusive
    local k p
    hs= hx=0
    while read -r k p; do
        hs="$hs${hs:+,}$p"; [ "$k" = WRITE ] && hx=1
    done < <(proc_locks | awk -v k="$CPUK" '$2 != "->" && $6 == k { print $4, $5 }')
    return 0
}


lane_kept() { # HELD: does a pid of HELD (a comma list, as /proc/locks named them) still hold the builds' lock? In lh, the
    # pids that hold it now
    local b p
    lh=
    while read -r p; do lh="$lh${lh:+,}$p"; done < <(proc_locks | awk -v k="$BUILDK" '$2 != "->" && $6 == k { print $5 }')
    for b in ${1//,/ }; do
        case ",$lh," in *",$b,"*) return 0 ;; esac
    done
    return 1
}

blocked() { # does a holder that kept this request out when it deferred (blockers) still hold the CPU lock?
    local b
    for b in ${blockers//,/ }; do
        case ",$hs," in *",$b,"*) return 0 ;; esac
    done
    return 1
}

# A gpu request once took the CPU lock shared and then waited for the GPU holding it: five game A/Bs waiting their
# turn on the GPU kept a measurement and a ctest A/B out for over an hour. Now it waits for the GPU holding nothing and takes the CPU lock after it, for a
# bounded time: a gpu-measure run takes the CPU lock first, so a gpu request that held the GPU and waited for the CPU
# without a bound would deadlock with it; giving the GPU back after GPU_CPU_WAIT seconds lets that one through.
gpu_take() { # KIND: the GPU lock on descriptor 9 as KIND (exclusive or shared), giving way by level
    exec 9> "$GPU"
    if [ "$1" = exclusive ]; then
        while :; do
            give_way gpu exclusive
            flock -x 9
            rm -f "$P/$$.gpu"
            outranked gpu exclusive || return 0 # not started yet: one of a higher level that waits goes first
            flock -u 9
        done
    fi
    give_way gpu shared
    flock -s 9
}

cpu_shared_within() { # SECONDS: the CPU lock shared on descriptor 8 within SECONDS, giving way as a build does; 1 if not
    local end=$((SECONDS + $1)) left
    exec 8> "$CPU"
    if outranked cpu shared; then
        mark cpu shared yields
        while outranked cpu shared; do
            [ "$SECONDS" -lt "$end" ] || return 1
            sleep 1 8>&- 9>&-
        done
    fi
    mark cpu shared asks
    left=$((end - SECONDS)); [ "$left" -ge 1 ] || left=1
    LC_ALL=C flock -w "$left" -s 8
}

gpu_then_cpu() { # KIND: the GPU lock as KIND, then the CPU lock shared; the GPU given back while the CPU lock is not had.
    # A shared one with the CPUs split takes the builds' lock instead. A measurement holds that one exclusive, and a
    # gpu-measure run holds it while it waits for the GPU, so the GPU is given back here too after GPU_CPU_WAIT seconds
    # (2026-11-23, a gpu-shared ctest and a gpu-measure game A/B each held what the other waited for, 6 minutes)
    local wait=${GPU_CPU_WAIT:-10}
    [[ $wait =~ ^[1-9][0-9]*$ ]] || { echo "lock.sh: GPU_CPU_WAIT=$wait is not a whole number of seconds from 1: it stops here" >&2; exit 2; }
    # It is one of the builds' lane, so it takes a build slot with the GPU held, within GPU_CPU_WAIT seconds too: waiting
    # for one without a bound while it holds the GPU would keep a game out for as long as the builds run
    if [ "$1" = shared ] && [ -n "$BC" ]; then
        while :; do
            gpu_take shared
            if slot_take "$wait"; then
                exec 8> "$BUILDL"
                if [ -n "$slotfd" ]; then LC_ALL=C flock -w "$wait" -s 8 9>&- {slotfd}>&- && return 0
                else LC_ALL=C flock -w "$wait" -s 8 9>&- && return 0; fi
                flock -u 8
                slot_drop
            fi
            flock -u 9
            sleep 2 8>&- 9>&- # a gpu-measure run blocked on the GPU lock takes it now
        done
    fi
    while :; do
        gpu_take "$1"
        cpu_shared_within "$wait" && return 0
        flock -u 9; flock -u 8; rm -f "$P/$$.cpu"
        sleep 2 8>&- 9>&- # a request blocked on the GPU lock, a gpu-measure run, takes it now
    done
}

wait_measure() { # a request of the builds' lane waits while a measurement holds the CPU lock exclusive. Its mark
    # (P/PID.bwait, when it first began to wait for one) stays until its command holds the builds' lock (_lane, _hold take
    # it away), through the measurements' ends and the slots' line, so measurements that come one after another let it
    # in once it waited LOCK_BUILD_GAP for them (builds_starved)
    export LOCK_BWAIT=$P/$$.bwait
    while cpu_holders; [ "$hx" = 1 ]; do
        if [ -z "$wm_said" ]; then echo "lock.sh: waits for the measurement that holds the CPU lock to end" >&2; wm_said=1; fi
        [ -e "$LOCK_BWAIT" ] || echo "$EPOCHSECONDS" > "$LOCK_BWAIT"
        sleep 1
    done
}

# The build slots: about 7 builds ran at once on 10 CPUs (load 63 to 71), each wanting
# every core, so each one crawled, and a level only ordered the requests that waited. Now at most LOCK_BUILD_SLOTS run:
# a build (or a gpu-shared test, with the CPUs split) holds one of the lock files slots/1.lock to slots/N.lock on
# descriptor slotfd, in this script and in the flock that runs its command (never in the command, so what it leaves
# running keeps none), and without a free one it waits: the higher level first, then the one that asked first, as
# gives_way orders exclusive requests. A holder keeps its slot to its end. A hold takes none.
smark() { # STATE AT [SLOT]: this request's mark for the slots: waiting since AT (waits: none of those it gives way to
    # waits; yields: one does) or holding SLOT since AT (holds); written on a change
    local m="slot $level $since0 $1 $2 ${3:--}"
    [ "$m" = "$smarked" ] && return 0
    printf '%s\n' "$m" > "$P/$$.slot.tmp" && mv -f "$P/$$.slot.tmp" "$P/$$.slot" && smarked=$m
}

slot_outranked() { # does a request this one gives way to wait for a slot: a higher level, or its own and asked first
    local f p k l s state rest
    for f in "$P"/*.slot; do
        p=${f##*/}; p=${p%%.*}
        [ "$p" = "$$" ] && continue
        read -r k l s state rest 2>/dev/null < "$f" || continue
        case $state in waits|yields) ;; *) continue ;; esac
        started "$p"; [ "$since" = "$s" ] || continue
        rank "$l"; gives_way exclusive exclusive "$r" "$s" "$p" "$state" && return 0
    done
    return 1
}

slot_try() { # the first free of slots 1 to nslots, on descriptor slotfd and its number in slot; 1 when all are held,
    # and when nslots or more are held in all: after lock.sh slots lowered the count, the builds on the slots above it
    # end and none starts until fewer hold
    local k sl hp held=0
    if [ -e "$SLOTS/$((nslots + 1)).lock" ]; then
        while read -r sl hp; do [ -z "$sl" ] || held=$((held + 1)); done < <(slots_held)
        [ "$held" -lt "$nslots" ] || { slotfd=; return 1; }
    fi
    for ((k = 1; k <= nslots; k++)); do
        exec {slotfd}> "$SLOTS/$k.lock"
        flock -n -x "$slotfd" 8>&- 9>&- && { slot=$k; return 0; }
        exec {slotfd}>&-
    done
    slotfd=
    return 1
}

in_slot() { # is this request inside one that holds a slot (a lock.sh that a build's command runs)? It takes none then:
    # the outer one's covers it, and waiting for another while every slot is held by such outer requests never ends
    local p=$PPID k l s state rest
    while [ -n "$p" ] && [ "$p" != 0 ] && [ "$p" != 1 ]; do
        if read -r k l s state rest 2>/dev/null < "$P/$p.slot" && [ "$state" = holds ]; then
            started "$p"; [ "$since" = "$s" ] && return 0
        fi
        ppid_of "$p"; p=$pp
    done
    return 1
}

# The game a person plays (agents' builds once ran beside a game someone watched): a build that has not started waits while a request whose label starts with WATCHED holds,
# waits or yields for the GPU, and starts by itself once none does. A build that runs goes on: a recompile stopped
# mid-way dies, so nothing that runs is stopped. A lock.sh build inside a build that runs waits for nothing either
WATCHED=${LOCK_WATCHED:-a person watches} # the label prefix of a game a person plays: no build starts beside it
gpu_mode() { # PID: in gm the mode its lock.sh was asked for (gpu, build...), from its command line; empty when PID is no
    # lock.sh any more. The command line serves the requests of a lock.sh from before this as well
    local a=()
    gm=
    mapfile -d '' a 2>/dev/null < "/proc/$1/cmdline" || return 0
    case ${a[0]##*/} in bash|sh) gm=${a[2]:-} ;; *) gm=${a[1]:-} ;; esac
}
watched() { # in wp and wl the pid and the label of a request labelled WATCHED... that asked for the GPU (gpu, gpu-shared
    # or gpu-measure) and has not ended: it holds, waits or yields for the GPU from its start to its end
    local f p l
    wp= wl=
    for f in "$WHO"/*; do
        p=${f##*/}
        case $p in ''|*[!0-9]*) continue ;; esac
        [ "$p" != "$$" ] || continue
        read -r l 2>/dev/null < "$f" || continue
        [[ $l == "$WATCHED"* ]] || continue
        gpu_mode "$p"
        case $gm in gpu|gpu-shared|gpu-measure) wp=$p wl=$l; return 0 ;; esac
    done
    return 1
}
watch_stopped() { # SIGNAL STATUS: the caller's timeout (or a person) ended the wait: said with how long and for whom
    echo "lock.sh: $1 after $(span $(((${EPOCHREALTIME/[.,]/} - at) / 1000000))) waiting for '$wl' (pid $wp) to end:" \
        "the build did not start (exit $2)" >&2
    exit "$2"
}
wait_watched() { # a build that has not started: while watched says yes, it waits out of the slots' line, holding nothing,
    # marked (P/PID.watch: since when, for whom) for status; a signal (the caller's timeout) ends it, said with the wait
    local at m now was=
    watched || return 0
    at=${EPOCHREALTIME/[.,]/}
    trap 'watch_stopped TERM 143' TERM
    trap 'watch_stopped INT 130' INT
    trap 'watch_stopped HUP 129' HUP
    while watched; do
        if [ "$wp" != "$was" ]; then
            echo "lock.sh: the build waits for '$wl' (pid $wp, lock.sh $gm) to end: no build starts while a GPU request labelled '$WATCHED...' holds or waits" >&2
            m="$at $wp $wl"
            printf '%s
' "$m" > "$P/$$.watch.tmp" && mv -f "$P/$$.watch.tmp" "$P/$$.watch"
            was=$wp
        fi
        sleep 1 8>&- 9>&-
    done
    trap - TERM INT HUP
    rm -f "$P/$$.watch"
    now=${EPOCHREALTIME/[.,]/}
    echo "lock.sh: no GPU request labelled '$WATCHED...' left after $(span $(((now - at) / 1000000))): the build goes on" >&2
}

slot_take() { # [SECONDS]: a slot, waiting while every one is held or a request it gives way to waits for one; within
    # SECONDS when given, else 1 and its place in line left. With the CPUs split none is taken while a measurement holds
    # the CPU lock (a build waits for it first: wait_measure); with none a build gives way to a measurement that
    # waits, as before slots, marked on the CPU lock as asking while it waits for a slot (a lower measurement gives way
    # to it as it does to the builds that run)
    local end= cm=
    slotfd= slot=
    [ -z "${1:-}" ] || end=$((SECONDS + $1))
    if in_slot; then
        if [ -z "$BC" ]; then give_way cpu shared; elif [ -z "$end" ]; then wait_measure; fi
        return 0
    fi
    [ -n "$slot_at" ] || slot_at=${EPOCHREALTIME/[.,]/}
    [ -n "$end" ] || smark waits "$slot_at"
    while :; do
        slots_given || exit 2 # lock.sh slots N changes it while this waits
        if [ -n "$watch_on" ] && watched; then # out of the line and with no CPU mark while the watched game runs
            rm -f "$P/$$.slot" "$P/$$.cpu"; smarked= cm=
            wait_watched
            continue
        fi
        if [ -z "$BC" ]; then
            if outranked cpu shared; then
                [ "$cm" = yields ] || { mark cpu shared yields; cm=yields; }
                sleep 1 8>&- 9>&-; continue
            fi
            [ "$cm" = asks ] || { mark cpu shared asks; cm=asks; }
        elif [ -z "$end" ]; then
            wait_measure
        fi
        if [ -n "$BC" ] && [ -n "$end" ] && cpu_holders && [ "$hx" = 1 ]; then
            smark waits "$slot_at" # a gpu-shared test takes no slot while a measurement holds the CPU lock
        elif slot_outranked; then
            smark yields "$slot_at"
        elif slot_try; then
            smark holds "${EPOCHREALTIME/[.,]/}" "$slot"
            return 0
        else
            smark waits "$slot_at"
        fi
        if [ -n "$end" ] && [ "$SECONDS" -ge "$end" ]; then rm -f "$P/$$.slot"; smarked=; return 1; fi
        sleep 1 8>&- 9>&-
    done
}

slot_drop() { # gives the slot back before the command runs (a gpu-shared test that could not take the builds' lock)
    [ -z "$slotfd" ] || exec {slotfd}>&-
    slotfd= slot= smarked=
    rm -f "$P/$$.slot"
}

slot_close() { # in _lane and _cmd, under the flock that holds the slot with the request: its descriptor
    # (LOCK_SLOT_FD) closed, so the command and what it leaves running keep no slot
    local fd=${LOCK_SLOT_FD:-}
    unset LOCK_SLOT_FD
    if [[ $fd =~ ^[0-9]+$ ]]; then exec {fd}>&-; fi
    return 0
}

slots_held() { # each slot held now, from the kernel, by number: "SLOT PID", the pid /proc/locks names (the flock that
    # took it, gone by then)
    local files=("$SLOTS"/*.lock) keys
    [ -e "${files[0]}" ] || return 0
    keys=$(stat -L -c '%i %n' "${files[@]}" 2>/dev/null)
    awk -v keys="$keys" -v dev="$LDEV" 'BEGIN { n = split(keys, a, "\n"); split(dev, d, " ")
            for (i = 1; i <= n; i++) {
                split(a[i], f, " "); s = a[i]; sub(/^[^ ]+ /, "", s); sub(/.*\//, "", s); sub(/[.]lock$/, "", s)
                if (s ~ /^[0-9]+$/) key[sprintf("%02x:%02x:%s", d[1], d[2], f[1])] = s
            } }
        $2 != "->" && ($6 in key) { print key[$6], $5 }' <(proc_locks) | sort -n -k1,1 -u
}
slot_free() { # is a build slot free: fewer than nslots held in all, the count read again (lock.sh slots N)
    local sl hp held=0
    slots_given || exit 2
    while read -r sl hp; do [ -z "$sl" ] || held=$((held + 1)); done < <(slots_held)
    [ "$held" -lt "$nslots" ]
}
builds_starved() { # has a request of the builds' lane that can get in waited for measurements longer than LOCK_BUILD_GAP
    # (gap_us)? Measurements one after another kept the builds out for 40 minutes (2026-11-20); a measurement not yet
    # started then lets them in first. The wait counts from the mark wait_measure wrote, kept through the slots' line:
    # builds that gave way there wrote it anew at each measurement and never reached the gap, over an hour behind game
    # A/Bs (2026-11-27). One in the slots' line counts only while a slot is free: with all held it waits for builds,
    # which a measurement standing aside does not end
    local f p t k l s state rest free=
    for f in "$P"/*.bwait; do
        [ -e "$f" ] || continue
        p=${f##*/}; p=${p%.bwait}
        kill -0 "$p" 2> /dev/null || { rm -f "$f"; continue; }
        read -r t < "$f" 2> /dev/null || continue
        [ $(((EPOCHSECONDS - t) * 1000000)) -ge "$gap_us" ] || continue
        if read -r k l s state rest 2> /dev/null < "$P/$p.slot" && [ "$state" != holds ]; then
            [ -n "$free" ] || { free=0; slot_free && free=1; }
            [ "$free" = 1 ] || continue
        fi
        return 0
    done
    return 1
}
take_cpu() { # the CPU lock exclusive on descriptor 8, with no request this one gives way to waiting
    local now due rc secs gap_us said_gap=
    minutes LOCK_BUILD_GAP 10 || exit 2
    gap_us=$us
    exec 8> "$CPU"
    marked= deferred=0 asks_at=0 blockers=
    waited=${EPOCHREALTIME/[.,]/}; asked=$waited
    while :; do
        now=${EPOCHREALTIME/[.,]/}
        cpu_holders
        if [ "$deferred" = 0 ]; then
            if [ "$now" -ge $((asked + patience)) ] && [ -n "$hs" ] && [ "$hx" = 0 ]; then
                deferred=$now asks_at=$((now + retry)) blockers=$hs
            fi
        elif [ "$now" -ge "$asks_at" ] && ! blocked; then
            deferred=0 asks_at=0 blockers= asked=$now
        fi
        if [ "$deferred" = 0 ] && outranked cpu exclusive; then # one second of giving way to a higher request
            xmark yields; sleep 1 8>&- 9>&-; continue
        fi
        if [ "$deferred" = 0 ]; then xmark asks; due=$((asked + patience)); else xmark defers; due=$asks_at; fi
        # In the kernel's queue until the next step is due, a second at a time once it is (a holder to leave)
        due=$((due - now)); [ "$due" -gt 0 ] || due=1000000; [ "$due" -ge 10000 ] || due=10000
        printf -v secs '%d.%06d' $((due / 1000000)) $((due % 1000000))
        LC_ALL=C flock -w "$secs" -x 8; rc=$?
        case $rc in
            0) ;;
            1) continue ;;
            *) echo "lock.sh: flock -w $secs -x on $CPU ended with exit $rc" >&2; exit 2 ;;
        esac
        rm -f "$P/$$.cpu"; marked=
        if [ "$level" != urgent ] && builds_starved; then # not started yet: builds that waited past the gap go first
            [ -n "$said_gap" ] || { echo "lock.sh: lets in the builds that waited for measurements over $mins min first" >&2; said_gap=1; }
            flock -u 8
            sleep 2 8>&- 9>&-
            continue
        fi
        # The command has not started, so a request of a higher level that waits by now (one the kernel woke with
        # this one) gets the lock back. Once the command runs it keeps the lock: a holder is never preempted.
        outranked cpu exclusive || return 0
        flock -u 8
    done
}

drain_lane() { # with the CPUs split and the CPU lock held, the builds' lane exclusive on descriptor 7: 0 once it has it;
    # 1 once it gave the CPU lock back, LOCK_DRAIN past, and the holders that kept it out are gone
    local rc held secs
    exec 7> "$BUILDL"
    flock -n -x 7 && return 0
    echo "lock.sh: the measurement waits for the builds and tests of the builds' lane to end," \
        "LOCK_DRAIN=$drain_min min at most" >&2
    printf -v secs '%d.%06d' $((drain / 1000000)) $((drain % 1000000))
    # 8>&-: a flock left waiting when this script is killed must not keep the CPU lock (2026-11-25, 12 more minutes)
    LC_ALL=C flock -w "$secs" -x 7 8>&-; rc=$?
    case $rc in
        0) return 0 ;;
        1) ;;
        *) echo "lock.sh: flock -w $secs -x on $BUILDL ended with exit $rc" >&2; exit 2 ;;
    esac
    lane_kept ""; held=$lh
    [ -z "$held" ] && flock -n -x 7 8>&- && return 0 # the last holder left as the wait ran out
    echo "lock.sh: the builds' lane is still held by pid ${held//,/, } after LOCK_DRAIN=$drain_min min: the" \
        "measurement gives the CPU lock back and asks again once they end" >&2
    exec 7>&-
    flock -u 8
    while lane_kept "$held"; do sleep 1 8>&-; done
    return 1
}

load_wait() { # with the CPU lock held (and the lane drained): 0 once the CPUs busy fall under LOAD_MAX; 1 when a request
    # of a higher level waits by now (one that came while the load fell); 2 once LOCK_LOAD_WAIT passed, the CPUs still busy
    local end=$((${EPOCHREALTIME/[.,]/} + loadwait))
    while ! outranked cpu exclusive; do
        load_ok && return 0
        [ "${EPOCHREALTIME/[.,]/}" -lt "$end" ] || return 2
        sleep 1 8>&- 7>&-
    done
    return 1
}

fwd_child= # the pid of the command run_fwd runs
fwd() { [ -z "$fwd_child" ] || kill -"$1" "$fwd_child" 2>/dev/null; } # SIGNAL: passed on to the command
run_fwd() { # CMD...: runs CMD, with descriptors 7, 8, 9 and the slot's closed, and returns its exit status once it has
    # ended. This process holds the locks, and `pkill -f lock.sh` finds it: a TERM, INT or HUP to it goes on to the
    # command, and the locks stay held until the command has ended. Bash runs a trap only once its foreground command
    # returns, so the command runs in the background, its standard input kept, with INT and QUIT, which bash ignores
    # in a background job, set back
    local rc
    trap 'fwd TERM' TERM; trap 'fwd INT' INT; trap 'fwd HUP' HUP
    (
        trap - INT QUIT
        [ -z "$slotfd" ] || exec {slotfd}>&-
        exec "$@" 7>&- 8>&- 9>&-
    ) <&0 &
    fwd_child=$!
    while :; do
        wait "$fwd_child"; rc=$?
        kill -0 "$fwd_child" 2>/dev/null || break # a trap ended the wait, not the command
    done
    trap - TERM INT HUP
    fwd_child=
    return "$rc"
}

nice19() { # in nice19 the command words that run a command at nice 19: nice -n adds to the niceness of this process, and
    # a caller at -4 ran its builds at 15
    local n
    n=$(nice) && [[ $n =~ ^-?[0-9]+$ ]] || { echo "lock.sh: nice gave '$n', not this process's niceness" >&2; exit 2; }
    nice19=(nice -n $((19 - n)))
}

label() { # PID: the label its lock.sh registered, else its command line
    local p=$1 c
    while [ -n "$p" ] && [ "$p" != 1 ]; do
        [ -s "$WHO/$p" ] && { cat "$WHO/$p"; return; }
        ppid_of "$p"; p=$pp # read past the comm, which can hold a space
    done
    c=$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null)
    echo "${c:0:100}"
}

owner() { # PID FILE: PID while it lives. A lock taken on a descriptor (`exec 8>F; flock 8`) is listed under the
    # flock that took it, gone by then: the holder is the process whose descriptor of FILE has that lock in its
    # fdinfo (the others that have FILE open only wait for it)
    local fd k l
    if [ -e "/proc/$1" ]; then echo "$1"; return; fi
    k=$(key "$2")
    for fd in $(find /proc/[0-9]*/fd -maxdepth 1 -lname "$(readlink -f "$2")" 2>/dev/null); do
        while read -r l; do
            case $l in "lock:"*" $1 $k "*) fd=${fd#/proc/}; echo "${fd%%/*}"; return ;; esac
        done 2>/dev/null < "${fd%/fd/*}/fdinfo/${fd##*/}"
    done
    echo "$1"
}

short() { # PID: a label for the status bar, at most 18 characters: the declared label, else the program it runs
    local p=$1 t prev=""
    [ -e "/proc/$p" ] || { echo "?"; return; }
    while [ -n "$p" ] && [ "$p" != 1 ]; do
        [ -s "$WHO/$p" ] && { cut -c1-18 "$WHO/$p"; return; }
        ppid_of "$p"; p=$pp
    done
    # The first word that is not the lock wrapper, an option, a lock file or a launcher in front of the program
    while IFS= read -r -d '' t; do
        case $t in
            flock|nice|env|timeout|unshare|-*|*.lock|[0-9]*|*=*) prev=$t; continue ;;
            bash|sh) prev=$t; continue ;;
        esac
        [ "$prev" = -c ] && t=${t%% *}
        basename -- "${t%% *}" | cut -c1-18; return
    done < "/proc/$1/cmdline" 2>/dev/null
    echo "?"
}

line() { # one line for the status bar: who holds each lock, and how many wait
    local f name holder kind waits out=""
    for f in "$CPU:cpu" "$GPU:gpu"; do
        name=${f##*:}; f=${f%:*}
        holder="" kind="" waits=0
        while read -r l; do
            set -- $l
            if [ "$2" = "->" ]; then waits=$((waits + 1))
            elif [ -z "$holder" ]; then holder=$(short "$(owner "$5" "$f")"); [ "$4" = WRITE ] && kind=" x" || kind=""
            fi
        done < <(locks "$f")
        if [ -z "$holder" ]; then out="$out $name free"
        else out="$out $name $holder$kind"; fi
        [ "$waits" -gt 0 ] && out="$out +$waits"
        out="$out |"
    done
    printf '%s\n' "${out# }" | sed 's/ |$//'
}

clock() { printf '%(%H:%M)T' $(($1 / 1000000)); } # US: the time of day of an epoch in microseconds

span() { # SECONDS: how long, as "45 s", "12 min" or "2 h 05 min"
    if [ "$1" -lt 60 ]; then echo "$1 s"
    elif [ "$1" -lt 3600 ]; then echo "$(($1 / 60)) min"
    else printf '%d h %02d min\n' $(($1 / 3600)) $(($1 % 3600 / 60)); fi
}

detail() { # PID: the wait of exclusive request PID on the CPU lock, from its mark, under its status line: how long it has
    # waited, when it defers or deferred and who keeps it out since when, and when it asks again
    local k l s state waited asked deferred asks_at pat pmin rmin blockers now b o t boot tick n=0 at
    read -r k l s state waited asked deferred asks_at pat pmin rmin blockers 2>/dev/null < "$P/$1.cpu" || return 0
    [ -n "$blockers" ] || return 0 # a shared request's mark, or one from before LOCK_PATIENCE
    now=${EPOCHREALTIME/[.,]/}
    printf '         waiting since %s (%s)' "$(clock "$waited")" "$(span $(((now - waited) / 1000000)))"
    [ "$asked" = "$waited" ] || printf ', asked again at %s' "$(clock "$asked")"
    if [ "$state" != defers ]; then
        if [ "$now" -lt $((asked + pat)) ]; then
            printf '; defers at %s (LOCK_PATIENCE=%s min) if shared holders still keep it out\n' \
                "$(clock $((asked + pat)))" "$pmin"
        else
            printf '; LOCK_PATIENCE=%s min ran out at %s, and it keeps its place behind an exclusive holder\n' \
                "$pmin" "$(clock $((asked + pat)))"
        fi
        return 0
    fi
    printf ', deferred at %s (LOCK_PATIENCE=%s min): shared requests no longer give way to it\n' \
        "$(clock "$deferred")" "$pmin"
    boot=$(awk '/^btime/ { print $2 }' /proc/stat) tick=$(getconf CLK_TCK)
    cpu_holders
    for b in ${blockers//,/ }; do
        case ",$hs," in *",$b,"*) ;; *) continue ;; esac
        o=$(owner "$b" "$CPU"); started "$o"; n=$((n + 1))
        if [ -n "$since" ]; then t=$((boot + since / tick)); at="since $(clock $((t * 1000000))) ($(span $((now / 1000000 - t))))"
        else at="since a time this process cannot read"; fi
        printf '         kept out by pid %s (%s), holding %s\n' "$o" "$(label "$o")" "$at"
    done
    if [ "$n" = 0 ]; then
        printf '         the holders it deferred to are gone; '
        if [ "$now" -lt "$asks_at" ]; then printf 'asks again at %s (LOCK_RETRY=%s min)\n' "$(clock "$asks_at")" "$rmin"
        else printf 'asks again within a second (LOCK_RETRY=%s min ran out at %s)\n' "$rmin" "$(clock "$asks_at")"; fi
    elif [ "$now" -lt "$asks_at" ]; then
        printf '         asks again at %s (LOCK_RETRY=%s min) if they have let go by then, else once they do\n' \
            "$(clock "$asks_at")" "$rmin"
    else
        printf '         asks again once they let go (LOCK_RETRY=%s min ran out at %s)\n' "$rmin" "$(clock "$asks_at")"
    fi
    printf '         it gets the lock as soon as the CPU lock is free\n'
}

show() { # FILE NAME LOCK: who holds and waits for FILE, from the kernel, then who yields or defers, from the marks
    local file=$1 lock=$3 f p kind l s state rest
    echo "$2:"
    locks "$file" | while read -r f; do
        set -- $f # the fields of the /proc/locks line; the lock file is $file from here on
        if [ "$2" = "->" ]; then state=waits; kind=$5; p=$6; else state=HOLDS; kind=$4; p=$5; fi
        [ "$kind" = WRITE ] && kind=exclusive || kind=shared
        [ "$state" = HOLDS ] && p=$(owner "$p" "$file")
        level_of "$p"
        [ "$state" = waits ] && [ -n "$rq" ] && defers "$rq" "$lock" && continue # listed below, as it defers
        printf '  %-6s %-9s %-6s pid %-8s %s\n' "$state" "$kind" "$lv" "$p" "$(label "$p")"
        [ "$state$lock" = waitscpu ] && [ -n "$rq" ] && detail "$rq"
    done
    for f in "$P"/*."$lock"; do
        read -r kind l s state rest 2>/dev/null < "$f" || continue
        case $state in yields|defers) ;; *) continue ;; esac
        p=${f##*/}; p=${p%%.*}
        started "$p"; [ "$since" = "$s" ] || continue
        printf '  %-6s %-9s %-6s pid %-8s %s\n' "$state" "$kind" "$l" "$p" "$(label "$p")"
        [ "$lock" = cpu ] && detail "$p"
    done
    [ "$lock" = cpu ] || return 0
    for f in "$WHO"/*.yield; do # a build from before levels that yields
        [ -e "$f" ] || continue
        printf '  %-6s %-9s %-6s pid %-8s %s\n' yields shared medium "$(basename "$f" .yield)" "$(cat "$f")"
    done
}

nth() { # N: "1st", "2nd", "3rd", "4th"...
    case $(($1 % 100)) in 11|12|13) echo "${1}th"; return ;; esac
    case $(($1 % 10)) in 1) echo "${1}st" ;; 2) echo "${1}nd" ;; 3) echo "${1}rd" ;; *) echo "${1}th" ;; esac
}

show_slots() { # the build slots: how many are held and by whom (from the kernel), and who waits for one in the order
    # they get one, each with its level and since when: the first in line waits, those behind it yield
    local f p k l s state at n rest now sl hp line src i=0 waiting=() held=()
    local -A by=()
    now=${EPOCHREALTIME/[.,]/}
    for f in "$P"/*.slot; do
        p=${f##*/}; p=${p%%.*}
        read -r k l s state at n rest 2>/dev/null < "$f" || continue
        started "$p"; [ "$since" = "$s" ] || continue
        case $state in
            holds) by[$n]="$p $l $at" ;;
            waits|yields) rank "$l"; waiting+=("$r $s $p $l $at") ;;
        esac
    done
    while read -r sl hp; do
        [ -n "$sl" ] || continue
        held+=("$sl $hp")
    done < <(slots_held)
    case $nsrc in env) src="LOCK_BUILD_SLOTS=$nslots" ;; file) src="lock.sh slots $nslots" ;; *) src="$nslots, the default" ;; esac
    printf 'Build slots (%s): %s held, %s free, %s waiting\n' "$src" "${#held[@]}" \
        $((nslots > ${#held[@]} ? nslots - ${#held[@]} : 0)) "${#waiting[@]}"
    for line in "${held[@]}"; do
        set -- $line; sl=$1
        if [ -n "${by[$sl]:-}" ]; then set -- ${by[$sl]}; p=$1 l=$2 at=$3
        else p=$(owner "$2" "$SLOTS/$sl.lock"); level_of "$p"; l=$lv at=; fi # its lock.sh is gone, its flock holds it
        printf '  %-6s %-9s %-6s pid %-8s %s\n' HOLDS "slot $sl" "$l" "$p" "$(label "$p")"
        [ -z "$at" ] || printf '         holding since %s (%s)\n' "$(clock "$at")" "$(span $(((now - at) / 1000000)))"
    done
    [ "${#waiting[@]}" -gt 0 ] || return 0
    while read -r r s p l at; do
        i=$((i + 1)); state=yields; [ "$i" = 1 ] && state=waits
        printf '  %-6s %-9s %-6s pid %-8s %s\n' "$state" slot "$l" "$p" "$(label "$p")"
        printf '         waiting since %s (%s), %s in line\n' "$(clock "$at")" "$(span $(((now - at) / 1000000)))" "$(nth "$i")"
    done < <(printf '%s\n' "${waiting[@]}" | sort -k1,1nr -k2,2n -k3,3n)
    if [ -n "$BC" ]; then cpu_holders; [ "$hx" = 0 ] || echo "         none takes a slot while the measurement holds the CPU lock"; fi
    return 0
}

show_watched() { # the builds that wait for a GPU request labelled WATCHED... to end, from their marks: since when, for whom
    local f p at wpid wlab now
    now=${EPOCHREALTIME/[.,]/}
    for f in "$P"/*.watch; do
        [ -e "$f" ] || continue
        p=${f##*/}; p=${p%%.*}
        read -r at wpid wlab 2>/dev/null < "$f" || continue
        kill -0 "$p" 2>/dev/null || continue
        level_of "$p"
        printf '  %-6s %-9s %-6s pid %-8s %s\n' waits build "$lv" "$p" "$(label "$p")"
        printf "         waits for '%s' (pid %s) to end, since %s (%s)\n" "$wlab" "$wpid" "$(clock "$at")" \
            "$(span $(((now - at) / 1000000)))"
    done
    return 0
}

notice() { # MINUTES: post this caller's notice, named by LOCK_LABEL, for MINUTES; 0 takes it back. A session that
    # will time something soon (a person playing while a game is profiled) says so ahead, and busy counts it
    local f m=${1:-}
    case $m in ''|*[!0-9]*) echo "lock.sh: notice takes whole minutes, not '$m'" >&2; return 2 ;; esac
    [ -n "${LOCK_LABEL:-}" ] || { echo "lock.sh: notice needs LOCK_LABEL, the name it is posted under" >&2; return 2; }
    f=$NOTES/$(printf '%s' "$LOCK_LABEL" | md5sum | cut -c1-16)
    if [ "$m" = 0 ]; then rm -f "$f"; return 0; fi
    printf '%s %s\n' "$(( $(date +%s) + m * 60 ))" "$(printf '%s' "$LOCK_LABEL" | head -n 1 | cut -c1-100)" > "$f.tmp"
    mv -f "$f.tmp" "$f"
}

notices() { # each notice that stands, "<until HH:MM> <label>", but the one posted under SKIP; expired ones removed
    local f e l now
    now=$(date +%s)
    for f in "$NOTES"/*; do
        [ -f "$f" ] || continue
        case $f in *.tmp) continue ;; esac
        read -r e l 2>/dev/null < "$f" || continue
        if [ "${e:-0}" -le "$now" ] 2>/dev/null; then rm -f "$f"; continue; fi
        [ "$l" = "${1:-}" ] && continue
        printf '%s %s\n' "$(date -d "@$e" +%H:%M)" "$l"
    done
}

busy() { # what keeps the machine for timing work or a game, one line each: the CPU lock held, asked for, yielded or
    # deferred for as exclusive (a measurement), the GPU lock the same (a game, a timed GPU run; not gpu-shared, which times
    # nothing), and the notices but the caller's own. Returns 1 when nothing does
    local l f p k lv s state rest n="" what
    for what in "$CPU:measure:cpu" "$GPU:gpu:gpu"; do
        f=${what%%:*}; what=${what#*:}
        while read -r l; do
            set -- $l
            if [ "$2" = "->" ]; then
                [ "$5" = WRITE ] || continue; state=waits; p=$6
                level_of "$p"; [ -n "$rq" ] && defers "$rq" "${what#*:}" && continue # said below, from its mark
            else [ "$4" = WRITE ] || continue; state=holds; p=$(owner "$5" "$f"); fi
            n="$n${what%:*} $state: $(label "$p")"$'\n'
        done < <(locks "$f")
        for l in "$P"/*."${what#*:}"; do
            read -r k lv s state rest 2>/dev/null < "$l" && [ "$k" = exclusive ] || continue
            case $state in yields|defers) ;; *) continue ;; esac
            p=${l##*/}; p=${p%%.*}
            started "$p"; [ "$since" = "$s" ] || continue
            n="$n${what%:*} $state: $(label "$p")"$'\n'
        done
    done
    while read -r l; do
        [ -n "$l" ] && n="${n}notice until $l"$'\n'
    done < <(notices "${LOCK_LABEL:-}")
    [ -n "$n" ] || return 1
    printf '%s' "$n"
}

status() {
    local f b l
    date +%H:%M:%S
    show "$CPU" CPU cpu
    show "$GPU" GPU gpu
    [ -z "$BC" ] || show "$BUILDL" "Builds and tests (CPUs $BC, nice 19; measurements on CPUs $MC)" build
    show_slots
    show_watched
    if [ -n "$BC" ]; then
        printf 'load %s (cpus busy %s; of the measurement'"'"'s %s)\n' "$(cut -d' ' -f1-3 /proc/loadavg)" "$(cpu_busy)" "$(cpu_busy "$MC")"
    else
        printf 'load %s (cpus busy %s)\n' "$(cut -d' ' -f1-3 /proc/loadavg)" "$(cpu_busy)"
    fi
    if [ -e "$PRIOS" ]; then l=$(priorities list "") && printf 'priorities: %s\n' "${l:-none}"; fi
    l=$(notices "" | paste -sd';' - | sed 's/;/; /g')
    [ -z "$l" ] || printf 'notices: %s\n' "$l"
    for f in "$WHO"/* "$P"/*; do # what a process that is gone left behind
        [ -e "$f" ] || continue
        b=${f##*/}; b=${b%%.*}
        kill -0 "$b" 2>/dev/null || rm -f "$f"
    done
    return 0
}

[ $# -ge 1 ] || usage
mode=$1; shift
lock_dev
CPUK=$(key "$CPU") GPUK=$(key "$GPU") BUILDK=$(key "$BUILDL")
MC= BC=
slotfd= slot= slot_at= smarked= wm_said= nslots=3 nsrc=default watch_on=
case $mode in build|hold|gpu|gpu-shared|measure|gpu-measure|status|watch|_lane) cpu_split || exit 2 ;; esac
case $mode in status|watch) slots_given || exit 2 ;; esac
wait_free() { # MINUTES: busy, again every 30 s, until it says nothing (0) or MINUTES pass (3, what keeps it said)
    local m=${1:-} until n
    case $m in ''|*[!0-9]*) echo "lock.sh: wait-free takes whole minutes, not '$m'" >&2; return 2 ;; esac
    until=$(( $(date +%s) + m * 60 ))
    while n=$(busy); do
        if [ "$(date +%s)" -ge "$until" ]; then
            printf 'lock.sh: still busy after %s min:\n%s\n' "$m" "$n" >&2
            return 3
        fi
        sleep "${LOCK_WAIT_STEP:-30}"
    done
    return 0
}

case $mode in
    build|gpu|gpu-shared|measure|gpu-measure)
        [ $# -ge 1 ] || usage
        waits_given || exit 2
        level=$(choose_level "$@") || exit 2
        rank "$level"; mine=$r
        register "$@" ;;
    hold) # --pid PID: the process to hold the lock for, and when it started, so its pid taken by another ends it too
        [ $# -eq 2 ] && [ "$1" = --pid ] && [ -n "$2" ] && [ -z "${2//[0-9]/}" ] || usage
        hpid=$2; started "$hpid"; hsince=$since
        [ -n "$hsince" ] || { echo "lock.sh: hold --pid $hpid: no such process" >&2; exit 2; }
        set -- hold --pid "$hpid"
        waits_given || exit 2
        level=$(choose_level "$@") || exit 2
        rank "$level"; mine=$r
        register "$@" ;;
    _hold) [ $# -eq 2 ] || usage ;;
    _cmd) [ $# -ge 1 ] || usage ;;
    _gpu|_gpus) # the GPU half of gpu (gpu-shared), run by flock under the shared CPU lock: LEVEL CMD...
        [ $# -ge 2 ] || usage
        level=$1; shift
        case $level in
            urgent|high|medium|low) ;;
            *) echo "lock.sh: _gpu '$level' is not a level; the levels are $LEVELS" >&2; exit 2 ;;
        esac
        rank "$level"; mine=$r
        trap 'rm -f "$P/$$.gpu" "$P/$$.gpu.tmp"' EXIT
        started $$; since0=$since ;;
esac
# The command learns which lock it runs under, so a tool that must never run bare (a build script)
# can check MACHINE_LOCK_MODE and stop; an outer lock's mode is kept.
case $mode in build|gpu|gpu-shared|measure|gpu-measure) export MACHINE_LOCK_MODE=${MACHINE_LOCK_MODE:-$mode} ;; esac
# The lock lives as long as any descriptor of it is open, so a command that leaves something running (a server it
# started, a daemon) would hand the lock to that and keep it after it returns. flock -o holds the lock in flock and
# closes it in the command, and 8>&- and 9>&- do the same for the descriptors this script holds.
case $mode in
    build)
        # A measurement runs with no build beside it (two A/Bs measured beside other agents' builds once gave a false
        # regression and a false 23%): a build waits while one holds the CPU lock, so a measurement that waits for the builds' lane
        # to empty is never starved by builds that keep coming
        # A build slot first (slot_take): at most LOCK_BUILD_SLOTS builds at once, the rest by level. The flock that runs
        # the command holds the slot with this script, and _lane or _cmd closes it before the command runs
        watch_on=1
        slot_take
        if [ -n "$BC" ]; then LOCK_SLOT_FD=$slotfd flock -o -s "$BUILDL" "$BASH" "$0" _lane "$@"
        else LOCK_SLOT_FD=$slotfd flock -o -s "$CPU" "$BASH" "$0" _cmd "$@"; fi ;;
    _cmd) # a build's command with no CPUs split, under the CPU lock, at nice 19: its slot's descriptor closed
        slot_close
        nice19
        exec "${nice19[@]}" "$@" ;;
    # The builds' lane once its lock is held, at nice 19: on the builds' CPUs while a measurement holds the CPU lock,
    # else on every CPU it was given. A measurement that asks later lets it end on those CPUs: it waits for the
    # whole lane (the builds' lock exclusive), and moving the lane to the builds' CPUs only made that wait longer
    # (2026-11-20: five builds on 4 of 12 CPUs, the machine 58% idle, the measurement waiting for them)
    _lane)
        [ -z "${LOCK_BWAIT:-}" ] || rm -f "$LOCK_BWAIT"
        slot_close
        cpu_holders
        nice19
        if [ "$hx" = 1 ]; then exec taskset -c "$BC" "${nice19[@]}" "$@"; else exec "${nice19[@]}" "$@"; fi ;;
    # A hold takes no build slot: it guards a process from measurements and runs no CPU work, and waiting in the slots'
    # line would leave root's zfs pull unguarded while the builds run
    hold)
        if [ -n "$BC" ]; then wait_measure; flock -o -s "$BUILDL" "$BASH" "$0" _hold "$hpid" "$hsince"
        else give_way cpu shared; flock -o -s "$CPU" "$BASH" "$0" _hold "$hpid" "$hsince"; fi ;;
    # The process held for is read from /proc, not signalled: it belongs to another user (root) as a rule
    _hold)
        [ -z "${LOCK_BWAIT:-}" ] || rm -f "$LOCK_BWAIT"
        echo held
        while started "$1"; [ "$since" = "$2" ]; do sleep 1; done ;;
    # The GPU half is a second lock.sh under the shared CPU lock, so that it gives way on the GPU lock as well
    gpu|gpu-shared)
        if [ "$mode" = gpu ]; then gpu_then_cpu exclusive; else gpu_then_cpu shared; fi
        # This process holds both locks: a signal goes on to the command, and the GPU stays locked until it ends.
        # The slot stays with this process, never with the command
        if [ "$mode" = gpu-shared ] && [ -n "$BC" ]; then
            cpu_holders
            nice19
            pin=("${nice19[@]}"); [ "$hx" = 1 ] && pin=(taskset -c "$BC" "${nice19[@]}")
            run_fwd "${pin[@]}" "$@"
        else run_fwd "$@"; fi ;;
    # _gpu and _gpus: the GPU half of gpu and gpu-shared as a lock.sh from before 2026-11-18 asks for it, under the CPU
    # lock it took first; kept while requests of that version still run
    _gpu)
        exec 9> "$GPU"
        while :; do
            give_way gpu exclusive
            flock -x 9
            rm -f "$P/$$.gpu"
            outranked gpu exclusive || break # not started yet: one of a higher level that waits goes first
            flock -u 9
        done
        # This process holds the GPU lock: a signal goes on to the command, and the GPU stays locked until it ends
        run_fwd "$@" ;;
    # Correctness tests share the GPU with each other (agents queued behind one another for runs that time nothing),
    # never with a game or a timed run: as a shared build gives way to a waiting measurement
    _gpus)
        exec 9> "$GPU"
        give_way gpu shared
        flock -s 9
        run_fwd "$@" ;;
    measure|gpu-measure)
        # the builds' lane held exclusive: the builds and tests running now end first, and none starts until the
        # measurement does (a build waits while the CPU lock is held exclusive: wait_measure). That wait held every
        # build out for 12 minutes behind one game run, so past LOCK_DRAIN the CPU lock goes
        # back: the builds behind it run beside the holders that kept it out, and it asks again once those are gone
        # The lane first: the builds in it run on every CPU, the measurement's too, so the load waits for them. Then
        # the load, LOCK_LOAD_WAIT at most: the CPU lock held without a bound while something outside the locks keeps
        # the CPUs busy kept every build out
        while :; do
            take_cpu
            if [ -n "$BC" ]; then drain_lane || continue; fi
            load_wait; rc=$?
            [ "$rc" = 0 ] && break
            exec 7>&-
            flock -u 8
            [ "$rc" = 2 ] || continue
            echo "lock.sh: the measurement's CPUs stayed busy ($busy, LOAD_MAX=${LOAD_MAX:-2}) for LOCK_LOAD_WAIT=$loadwait_min" \
                "min: it gives the CPU lock back and asks again" >&2
            sleep 2 8>&- 9>&- # the builds that waited for it go first
        done
        # The GPU lock of a gpu-measure run on descriptor 9 of this process, as the CPU lock: a signal goes on to the
        # command, and both stay locked until it ends (a flock that ran it died of the TERM, and let the GPU go)
        if [ "$mode" = gpu-measure ]; then exec 9> "$GPU"; flock -x 9 7>&- 8>&-; fi
        pin=(); [ -n "$MC" ] && pin=(taskset -c "$MC")
        run_fwd "${pin[@]}" "$@" ;;
    status)  status ;;
    notice)  [ $# -eq 1 ] || usage; notice "$1" ;;
    busy)    [ $# -eq 0 ] || usage; busy ;;
    wait-free) [ $# -eq 1 ] || usage; wait_free "$1" ;;
    line)    line ;;
    slots)   [ $# -le 1 ] || usage; slots_set "$@" ;;
    watch)   while :; do clear; status; sleep 2; done ;;
    *)       usage ;;
esac
