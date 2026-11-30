#!/bin/bash
# presence.sh: is someone at this machine? Every signal is read without root and under a timeout; the person's word wins.
#   presence.sh status               present, away or unknown; then one line of evidence each, with its value;
#                                   then what follows: display: (their display while present, else xvfb) and
#                                   long suites: (yes or no)
#   presence.sh set present [HOURS]  the person's word: here, for HOURS (default 2)
#   presence.sh set away [HOURS]     the person's word: away, for HOURS (default 12: a word they forget ends)
#   presence.sh clear                drop the person's word
# The person's word lives in PRESENCE_STATE_DIR/state (default ~/.local/state/presence). Thresholds and their reasons: tools/README.md.
# PRESENCE_PROC, PRESENCE_SYS, PRESENCE_NOW and PRESENCE_TIMEOUT_S are the gate test's: /proc, /sys, the clock and the
# probe timeout.
set -u
export LC_ALL=C

PRESENT_IDLE_S=300 # a key or the mouse in the last 5 min: someone is at the PC
AWAY_IDLE_S=1200   # 20 min without input, nothing holding the screen on, no game of theirs: they left
SDL_TICKLE_S=35    # an SDL app resets the idle clock every 30 s: under this, with an agent's app on their display,
                   # the reading may be the app's, not theirs
PRESENT_WORD_H=2   # how long "set present" lasts without HOURS
AWAY_WORD_H=12     # how long "set away" lasts without HOURS: one they forget must not keep long suites on beside them
PROBE_TIMEOUT_S=${PRESENCE_TIMEOUT_S:-2} # each probe; a session bus that misses it is not asked again
SESSION_COMMS="plasmashell kwin_x11 kwin_wayland ksmserver" # whose environment names the session's bus and display
# Games and emulators, as the kernel names them (15 characters; matched lower-cased). Presence: a pad is not X input,
# and SDL keeps the idle clock low. ScarletNX's recompiled games are named after their title id; reaper is the
# process Steam starts each game under (the Steam client itself stays in the tray and says nothing).
GAME_RE='^((r?eden|yuzu|citron|sudachi|suyu|torzu)(-cli|-cmd|-qt)?|ryujinx|azahar|citra(-qt)?|lime3ds|dolphin-emu'
GAME_RE+='|pcsx2(-qt)?|rpcs3|ppsspp(sdl|qt)?|retroarch|cemu|mgba(-qt)?|melonds|duckstation(-qt)?|xemu|shadps4|vita3k'
GAME_RE+='|flycast|edenprobe|reaper|gamescope|0[01][0-9a-f]{13,14})$'
# Theirs, so no long suite, but no presence: a recording, or their own ScarletNX (its launcher, a recompile)
BUSY_RE='^(obs|gpu-screen-reco|scarletnx)$'
AGENT_ENV_RE='^(CLAUDECODE|AI_AGENT|GROK_SESSION_ID)=' # set in every command an agent runs
AGENT_COMM_RE='^(claude|grok)$'                       # an agent above the process

STATE_DIR=${PRESENCE_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/presence}
STATE_FILE=$STATE_DIR/state
PROC=${PRESENCE_PROC:-/proc}
SYS=${PRESENCE_SYS:-/sys}
LOCK_WHO=${CLAUDE_LOCK_DIR:-$HOME/.local/state/claude-locks}/who # machine-lock's holders, one file per pid
WATCHED=${LOCK_WATCHED:-a person watches} # lock.sh's label prefix of a game a person plays: theirs, whoever started it
if [ -n "${PRESENCE_NOW:-}" ]; then NOW=$PRESENCE_NOW; else printf -v NOW '%(%s)T' -1; fi

die() { echo "presence: $*" >&2; exit 2; }
usage() { awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "$0"; } # the comment at the top
[[ $PROBE_TIMEOUT_S =~ ^[0-9]+([.][0-9]+)?$ ]] || die "PRESENCE_TIMEOUT_S=$PROBE_TIMEOUT_S is not a number of seconds"
[[ $NOW =~ ^[0-9]+$ ]] || die "PRESENCE_NOW=$NOW is not epoch seconds"

# Builtins only from here to the probes: on a loaded machine every fork costs.
at() { printf '%(%Y-%m-%d %H:%M)T' "$1"; }
span() { # SECONDS: "2 h 5 min", "12 min", "40 s"
    if [ "$1" -ge 3600 ]; then echo "$(($1 / 3600)) h $(($1 % 3600 / 60)) min"
    elif [ "$1" -ge 60 ]; then echo "$(($1 / 60)) min"
    else echo "$1 s"; fi
}
val() { # VAR KEY TEXT: VAR gets the value of the first KEY= line of TEXT, else nothing
    local l
    printf -v "$1" ''
    while IFS= read -r l; do [[ $l == "$2="* ]] && { printf -v "$1" '%s' "${l#*=}"; return 0; }; done <<<"$3"
    return 0
}
readenv() { ENVL=(); mapfile -d '' -t ENVL 2>/dev/null <"$PROC/$1/environ"; } # PID: its environment in ENVL
envv() { # VAR KEY: VAR gets KEY's value in ENVL, else nothing
    local x
    printf -v "$1" ''
    for x in "${ENVL[@]}"; do [[ $x == "$2="* ]] && { printf -v "$1" '%s' "${x#*=}"; return 0; }; done
    return 0
}
failed() { # CMD RC OUT: why a probe gave nothing
    local first=${3%%$'\n'*}
    case $2 in
        124 | 137) echo "$1 timed out after $PROBE_TIMEOUT_S s" ;;
        *) echo "$1 exit $2: ${first:0:160}" ;;
    esac
}
join() { local out="" x; for x; do out+="${out:+; }$x"; done; printf '%s' "$out"; }

# The person's word: W_IN_FORCE (1 or 0), W_STATE, W_LINE
read_word() {
    W_IN_FORCE=0 W_STATE="" W_LINE=""
    if [ ! -e "$STATE_FILE" ]; then W_LINE="none ($STATE_FILE does not exist)"; return; fi
    local k v st="" said="" until="" head
    while IFS='=' read -r k v || [ -n "$k" ]; do
        case $k in state) st=$v ;; set) said=$v ;; until) until=$v ;; esac
    done <"$STATE_FILE"
    if [[ ! $st =~ ^(present|away)$ ]] || [[ ! $said =~ ^[0-9]+$ ]] || [[ ! $until =~ ^([0-9]+|never)$ ]]; then
        W_LINE="unreadable: $STATE_FILE has state=$st set=$said until=$until (wants present or away, epoch seconds,"
        W_LINE+=" epoch seconds or never); set or clear rewrites it"
        echo "presence: $W_LINE" >&2
        return
    fi
    W_STATE=$st
    head="$st, said $(at "$said") ($(span $((NOW - said))) ago)"
    if [ "$until" = never ]; then W_IN_FORCE=1 W_LINE="$head, until they say otherwise"
    elif [ "$until" -gt "$NOW" ]; then W_IN_FORCE=1 W_LINE="$head, until $(at "$until") ($(span $((until - NOW))) left)"
    else W_LINE="$head, ended $(at "$until") ($(span $((NOW - until))) ago), so the signals decide"; fi
}

# This user's processes (COMM_OF), and the desktop session's: S_NAME S_BUS S_DISPLAY S_WAYLAND S_XAUTH S_ID, or S_MISSING
scan() {
    declare -gA COMM_OF=()
    local p c pid n t f best="" bestt=-1
    for p in "$PROC"/[0-9]*; do
        [ -O "$p" ] || continue
        read -r c 2>/dev/null <"$p/comm" || continue
        COMM_OF[${p##*/}]=$c
    done
    for n in $SESSION_COMMS; do
        for pid in "${!COMM_OF[@]}"; do
            [ "${COMM_OF[$pid]}" = "$n" ] || continue
            # a headless compositor (kwin_wayland --virtual, the A/B runner's) is no desktop of theirs
            tr '\0' ' ' <"$PROC/$pid/cmdline" 2>/dev/null | grep -q -- ' --virtual' && continue
            t="" # its start time, field 22 of stat: the newest one wins (a restarted plasmashell)
            read -r t 2>/dev/null <"$PROC/$pid/stat"
            read -ra f <<<"${t##*) }"
            t=${f[19]:-0}
            [[ $t =~ ^[0-9]+$ ]] || t=0
            [ "$t" -gt "$bestt" ] && best=$pid bestt=$t
        done
        [ -n "$best" ] && break
    done
    S_NAME="" S_BUS="" S_DISPLAY="" S_WAYLAND="" S_XAUTH="" S_ID="" S_MISSING=""
    if [ -z "$best" ]; then S_MISSING="none of $SESSION_COMMS runs as uid $UID"; return; fi
    S_NAME="${COMM_OF[$best]} pid $best"
    readenv "$best"
    envv S_BUS DBUS_SESSION_BUS_ADDRESS
    envv S_DISPLAY DISPLAY
    S_DISPLAY=${S_DISPLAY%.[0-9]*} # :0.0 is :0
    envv S_WAYLAND WAYLAND_DISPLAY
    envv S_XAUTH XAUTHORITY
    envv S_ID XDG_SESSION_ID
}

# One call on the session bus: the reply in REPLY_OUT, else the reason in DBUS_ERR. A bus that times out once is
# not asked again (DBUS_DEAD), so a hung bus costs one timeout.
DBUS_DEAD="" DBUS_ERR="" REPLY_OUT=""
dbus_call() { # DEST PATH IFACE.METHOD
    local out rc
    [ -z "$DBUS_DEAD" ] || { DBUS_ERR="not asked: $DBUS_DEAD"; return 1; }
    [ -n "$S_BUS" ] || { DBUS_ERR="no session bus: ${S_MISSING:-$S_NAME has no DBUS_SESSION_BUS_ADDRESS}"; return 1; }
    out=$(DBUS_SESSION_BUS_ADDRESS=$S_BUS timeout -k 1 "$PROBE_TIMEOUT_S" \
        dbus-send --session --print-reply --dest="$1" "$2" "$3" 2>&1)
    rc=$?
    [ $rc = 0 ] && { REPLY_OUT=$out; return 0; }
    DBUS_ERR=$(failed dbus-send $rc "$out")
    case $rc in 124 | 137) DBUS_DEAD="the session bus did not answer ${3##*.} in $PROBE_TIMEOUT_S s" ;; esac
    return 1
}

probe_idle() { # IDLE (seconds, empty when unread), IDLE_LINE
    IDLE=""
    local dest errs="" rest
    for dest in org.freedesktop.ScreenSaver org.kde.screensaver; do
        if dbus_call "$dest" /ScreenSaver org.freedesktop.ScreenSaver.GetSessionIdleTime; then
            if [[ $REPLY_OUT =~ uint32\ ([0-9]+) ]]; then # KDE answers in milliseconds
                IDLE=$((BASH_REMATCH[1] / 1000))
                IDLE_LINE="$IDLE s ($dest GetSessionIdleTime ${BASH_REMATCH[1]} ms)"
                return
            fi
            rest=${REPLY_OUT#*$'\n'}
            DBUS_ERR="$dest answered no uint32: ${rest:0:100}"
        fi
        errs="${errs:+$errs; }$DBUS_ERR"
        [ -z "$DBUS_DEAD" ] || break
    done
    # KWin and other Wayland compositors answer GetSessionIdleTime with NotSupported: there the idle time comes only
    # through the ext-idle-notify-v1 protocol, which tells when a timeout passes, not the time so far
    if [ "$SESS_TYPE" = wayland ]; then IDLE_LINE="not available (Wayland session $S_ID: $errs)"
    else IDLE_LINE="unread ($errs)"; fi
}

probe_session() { # from loginctl: LH (LockedHint), SESS_ACTIVE (yes, no or empty when unread), SESS_TYPE (x11,
    # wayland... or empty), L1 (what loginctl said, for the lock line), SESSION_LINE
    SESS_ACTIVE="" SESS_TYPE="" LH=""
    local out rc
    if [ -z "$S_ID" ]; then
        L1="loginctl not asked: ${S_MISSING:-$S_NAME has no XDG_SESSION_ID}"
        SESSION_LINE="unread ($L1)"
    else
        out=$(timeout -k 1 "$PROBE_TIMEOUT_S" loginctl show-session "$S_ID" -p LockedHint -p Active -p Type 2>&1)
        rc=$?
        if [ $rc = 0 ]; then
            val LH LockedHint "$out"
            val SESS_ACTIVE Active "$out"
            val SESS_TYPE Type "$out"
            L1="loginctl session $S_ID LockedHint=${LH:-missing}"
            SESSION_LINE="$S_ID Active=${SESS_ACTIVE:-missing} Type=${SESS_TYPE:-missing} ($S_NAME, display ${S_DISPLAY:-none})"
            [[ $SESS_ACTIVE =~ ^(yes|no)$ ]] || SESS_ACTIVE=""
        else
            L1=$(failed loginctl $rc "$out")
            SESSION_LINE="unread ($L1)"
        fi
    fi
}

probe_lock() { # LOCKED (yes, no or empty when unread), LOCK_LINE; after probe_session
    LOCKED=""
    local lh=$LH ga="" l1=$L1 l2
    if dbus_call org.freedesktop.ScreenSaver /ScreenSaver org.freedesktop.ScreenSaver.GetActive; then
        [[ $REPLY_OUT =~ boolean\ (true|false) ]] && ga=${BASH_REMATCH[1]}
        l2="screensaver active=${ga:-no boolean in its answer}"
    else
        l2="screensaver unread ($DBUS_ERR)"
    fi
    if [ "$lh" = yes ] || [ "$ga" = true ]; then LOCKED=yes
    elif [ "$lh" = no ] || [ "$ga" = false ]; then LOCKED=no; fi
    LOCK_LINE="${LOCKED:-unread} ($l1; $l2)"
}

probe_drm() { # in a Wayland session: MONITOR and OUTPUTS from the kernel's DRM connectors. XWayland has no DPMS, and
    # xrandr through it lists the outputs as active while the compositor has them off
    MONITOR="" OUTPUTS=""
    local d name st en dp seen=0 conn=0 n=0 on=0 act=""
    for d in "$SYS"/class/drm/card*-*; do
        read -r st 2>/dev/null <"$d/status" || continue
        seen=1
        [ "$st" = connected ] || continue
        conn=$((conn + 1))
        en="" dp=""
        read -r en 2>/dev/null <"$d/enabled"
        [ "$en" = enabled ] || continue
        read -r dp 2>/dev/null <"$d/dpms"
        name=${d##*/} n=$((n + 1))
        act+="${act:+, }${name#card*-} dpms ${dp:-unread}"
        [ "$dp" = On ] && on=$((on + 1))
    done
    if [ $seen = 0 ]; then
        MONITOR_LINE="unread (no DRM connector in $SYS/class/drm)" OUTPUTS_LINE=$MONITOR_LINE
        return
    fi
    OUTPUTS=$n OUTPUTS_LINE="$n enabled of $conn connected (DRM)${act:+: $act}"
    if [ $on -gt 0 ]; then MONITOR=on MONITOR_LINE="on (DRM dpms of an enabled output)"
    elif [ $n -gt 0 ]; then MONITOR=off MONITOR_LINE="off (DRM dpms of each enabled output)"
    else MONITOR_LINE="unread (no enabled output in DRM)"; fi
}

xrun() { env ${S_XAUTH:+XAUTHORITY="$S_XAUTH"} DISPLAY="$S_DISPLAY" timeout -k 1 "$PROBE_TIMEOUT_S" "$@" 2>&1; }
probe_screen() { # MONITOR (on, off, standby, suspend or empty), OUTPUTS (a count or empty), their lines
    MONITOR="" OUTPUTS=""
    local out rc l w x act="" conn=0 n=0
    if [ "$SESS_TYPE" = wayland ]; then probe_drm; return; fi
    if [ -z "$S_DISPLAY" ]; then
        MONITOR_LINE="unread (no X display: ${S_MISSING:-$S_NAME has no DISPLAY})"
        OUTPUTS_LINE=$MONITOR_LINE
        return
    fi
    out=$(xrun xset q)
    rc=$?
    if [ $rc = 124 ] || [ $rc = 137 ]; then # a hung X server costs one timeout, as a hung bus does
        MONITOR_LINE="unread ($(failed xset $rc "$out"))"
        OUTPUTS_LINE="unread (not asked: $S_DISPLAY did not answer xset in $PROBE_TIMEOUT_S s)"
        return
    fi
    if [ $rc != 0 ]; then MONITOR_LINE="unread ($(failed xset $rc "$out"))"
    elif [[ $out =~ Monitor\ is\ ([A-Za-z]+) ]]; then
        MONITOR=${BASH_REMATCH[1],,} MONITOR_LINE="${BASH_REMATCH[1],,} (DPMS on $S_DISPLAY)"
    elif [[ $out == *"DPMS is Disabled"* ]]; then MONITOR_LINE="unread (DPMS is disabled on $S_DISPLAY)"
    else MONITOR_LINE="unread (xset q printed no 'Monitor is' line)"; fi
    out=$(xrun xrandr --current) # --current: never probe the outputs again, which can blank their screens
    rc=$?
    if [ $rc != 0 ]; then OUTPUTS_LINE="unread ($(failed xrandr $rc "$out"))"; return; fi
    while IFS= read -r l; do # "NAME connected [primary] WxH+X+Y ...": a geometry means it shows something
        read -ra w <<<"$l"
        [ "${w[1]:-}" = connected ] || continue
        conn=$((conn + 1))
        for x in "${w[@]:2}"; do
            [[ $x =~ ^[0-9]+x[0-9]+\+[0-9]+\+[0-9]+$ ]] && { act+="${act:+, }${w[0]} $x"; n=$((n + 1)); break; }
        done
    done <<<"$out"
    OUTPUTS=$n OUTPUTS_LINE="$n active of $conn connected on $S_DISPLAY${act:+: $act}"
}

probe_inhibit() { # INHIBIT (who holds the screen on, empty for nobody), INHIBIT_LINE
    INHIBIT=""
    local l s=() i
    if ! dbus_call org.kde.Solid.PowerManagement /org/kde/Solid/PowerManagement/PolicyAgent \
        org.kde.Solid.PowerManagement.PolicyAgent.ListInhibitions; then
        INHIBIT_LINE="unread ($DBUS_ERR)"
        return
    fi
    while IFS= read -r l; do [[ $l =~ ^\ *string\ \"(.*)\"$ ]] && s+=("${BASH_REMATCH[1]}"); done <<<"$REPLY_OUT"
    for ((i = 0; i < ${#s[@]}; i += 2)); do INHIBIT+="${INHIBIT:+, }${s[i]} (${s[i + 1]:-no reason})"; done
    INHIBIT_LINE=${INHIBIT:-nobody}
}

ppid_of() { # PID: PP gets its parent
    local l
    PP=""
    while IFS= read -r l; do
        [[ $l =~ ^PPid:[[:space:]]*([0-9]+) ]] && { PP=${BASH_REMATCH[1]}; return; }
    done 2>/dev/null <"$PROC/$1/status"
}
watched_mark() { # PID: WMARK names the lock.sh above it whose label starts with WATCHED, empty when none does. The
    # nearest lock.sh decides: an agent starts the game a person watches, so its environment says nothing
    local p=$1 n=0 l
    WMARK=""
    while [ -n "$p" ] && [ "$p" -gt 1 ] && [ $n -lt 64 ]; do
        if [ -e "$LOCK_WHO/$p" ]; then
            l=""; read -r l 2>/dev/null <"$LOCK_WHO/$p"
            [[ $l == "$WATCHED"* ]] && WMARK="lock.sh pid $p: $l"
            return
        fi
        ppid_of "$p"
        p=$PP n=$((n + 1))
    done
}
agent_mark() { # PID, its environment in ENVL: MARK says why it is an agent's run, empty when it is not
    local x p=$1 n=0
    MARK=""
    for x in "${ENVL[@]}"; do [[ $x =~ $AGENT_ENV_RE ]] && { MARK="${x%%=*} in its environment"; return; }; done
    while [ -n "$p" ] && [ "$p" -gt 1 ] && [ $n -lt 64 ]; do
        [ -e "$LOCK_WHO/$p" ] && { MARK="under lock.sh pid $p"; return; }
        [[ ${COMM_OF[$p]:-} =~ $AGENT_COMM_RE ]] && { MARK="under ${COMM_OF[$p]} pid $p"; return; }
        ppid_of "$p"
        p=$PP n=$((n + 1))
    done
}

probe_apps() { # HIS_GAMES, HIS_BUSY (theirs, on their display), AGENT_ON and AGENT_ELSE (an agent's, on their display or not)
    HIS_GAMES=() HIS_BUSY=() AGENT_ON=() AGENT_ELSE=()
    local pid lc kind d wl name x args
    for pid in $(printf '%s\n' "${!COMM_OF[@]}" | sort -n); do
        lc=${COMM_OF[$pid],,}
        if [[ $lc =~ $GAME_RE ]]; then kind=game
        elif [[ $lc =~ $BUSY_RE ]]; then kind=busy
        else continue; fi
        readenv "$pid"
        envv d DISPLAY
        d=${d%.[0-9]*}
        envv wl WAYLAND_DISPLAY
        name="${COMM_OF[$pid]} pid $pid"
        if [ "$lc" = reaper ]; then
            args=()
            mapfile -d '' -t args 2>/dev/null <"$PROC/$pid/cmdline"
            for x in "${args[@]}"; do [[ $x == AppId=* ]] && name="steam ${x} (reaper pid $pid)"; done
        fi
        watched_mark "$pid"
        if [ -n "$WMARK" ]; then MARK="" name+=" ($WMARK)"; else agent_mark "$pid"; fi
        if [ -n "$MARK" ]; then
            if [ "$d" = "$DISP" ]; then AGENT_ON+=("$name, $MARK"); else AGENT_ELSE+=("$name on ${d:-no display}"); fi
        elif [ "$d" = "$DISP" ] || { [ -n "$wl" ] && [ "$wl" = "$S_WAYLAND" ]; }; then
            # an unmarked run on another display or another compositor (a headless kwin --virtual) is on no one's screen
            if [ $kind = game ]; then HIS_GAMES+=("$name"); else HIS_BUSY+=("$name"); fi
        fi
    done
}

decide() { # SIG SIG_WHY from the signals, then STATE WHY with the person's word
    local masked=""
    [ -n "$IDLE" ] && [ "$IDLE" -lt "$SDL_TICKLE_S" ] && [ ${#AGENT_ON[@]} -gt 0 ] && masked=1
    if [ -z "$S_NAME" ] && [ ${#HIS_GAMES[@]} = 0 ]; then
        SIG=away SIG_WHY="no desktop session of theirs runs ($S_MISSING): only a login screen, if anything"
    elif [ "$LOCKED" = yes ]; then SIG=away SIG_WHY="the session is locked"
    elif [ -n "$MONITOR" ] && [ "$MONITOR" != on ]; then SIG=away SIG_WHY="the monitor is $MONITOR (DPMS)"
    elif [ "$OUTPUTS" = 0 ]; then SIG=away SIG_WHY="no output is active on $DISP"
    elif [ "$SESS_ACTIVE" = no ]; then SIG=away SIG_WHY="session $S_ID is not the one in front of its seat"
    elif [ -n "$IDLE" ] && [ "$IDLE" -ge "$AWAY_IDLE_S" ] && [ -z "$INHIBIT" ] && [ ${#HIS_GAMES[@]} = 0 ]; then
        SIG=away SIG_WHY="no input for $IDLE s (away from $AWAY_IDLE_S s), nothing holds the screen on, no game of theirs"
    elif [ ${#HIS_GAMES[@]} -gt 0 ]; then SIG=present SIG_WHY="a game of theirs runs: $(join "${HIS_GAMES[@]}")"
    elif [ -n "$IDLE" ] && [ "$IDLE" -lt "$PRESENT_IDLE_S" ] && [ -z "$masked" ]; then
        SIG=present SIG_WHY="input $IDLE s ago (present under $PRESENT_IDLE_S s)"
    else
        SIG=unknown
        if [ -n "$masked" ]; then
            SIG_WHY="idle $IDLE s may be an agent's app resetting the clock every 30 s: $(join "${AGENT_ON[@]}")"
        elif [ -z "$IDLE" ] && [ "$SESS_TYPE" = wayland ]; then
            SIG_WHY="the idle time is not available in a Wayland session and nothing else decides"
        elif [ -z "$IDLE" ]; then SIG_WHY="the idle time is unread and nothing else decides"
        elif [ "$IDLE" -ge "$AWAY_IDLE_S" ]; then
            SIG_WHY="no input for $IDLE s, but $INHIBIT holds the screen on"
            # An SDL game inhibits on the session bus it inherited, whatever display it draws on
            [ ${#AGENT_ELSE[@]} = 0 ] ||
                SIG_WHY+=" (an agent's game runs elsewhere and may be the one holding it: $(join "${AGENT_ELSE[@]}"))"
        else SIG_WHY="idle $IDLE s is between $PRESENT_IDLE_S s (present) and $AWAY_IDLE_S s (away)"; fi
    fi
    if [ "$W_IN_FORCE" = 1 ]; then STATE=$W_STATE WHY="the person's word"
    else STATE=$SIG WHY=$SIG_WHY; fi
}

status() {
    read_word
    scan
    DISP=${S_DISPLAY:-:0}
    probe_session
    probe_idle
    probe_lock
    probe_screen
    probe_inhibit
    probe_apps
    decide
    local his=("${HIS_GAMES[@]}" "${HIS_BUSY[@]}") suites
    if [ "$STATE" != away ]; then suites="no ($STATE)"
    elif [ ${#his[@]} -gt 0 ]; then suites="no (away, but their $(join "${his[@]}") runs)"
    else suites=yes; fi
    echo "$STATE"
    echo "why: $WHY"
    echo "word: $W_LINE"
    [ "$W_IN_FORCE" = 1 ] && echo "signals: $SIG ($SIG_WHY)"
    echo "idle: $IDLE_LINE"
    echo "locked: $LOCK_LINE"
    echo "session: $SESSION_LINE"
    echo "monitor: $MONITOR_LINE"
    echo "outputs: $OUTPUTS_LINE"
    echo "screen held on by: $INHIBIT_LINE"
    if [ ${#his[@]} -gt 0 ]; then echo "their apps: $(join "${his[@]}")"; else echo "their apps: none"; fi
    if [ ${#AGENT_ON[@]} -gt 0 ]; then echo "agent apps on $DISP: $(join "${AGENT_ON[@]}")"
    else echo "agent apps on $DISP: none"; fi
    # their display only while they are here: unknown (a Wayland session with no idle time, most of the time) is xvfb
    if [ "$STATE" = present ]; then echo "display: $DISP"; else echo "display: xvfb"; fi
    echo "long suites: $suites"
}

cmd_set() { # present|away [HOURS]
    [ $# -ge 1 ] && [ $# -le 2 ] || die "set takes present or away and an optional HOURS; got $# arguments: $*"
    [[ $1 =~ ^(present|away)$ ]] || die "set: '$1' is neither present nor away"
    local until tmp
    if [ $# = 2 ]; then
        [[ $2 =~ ^[0-9]+([.][0-9]+)?$ ]] && awk -v h="$2" 'BEGIN { exit !(h > 0) }' ||
            die "set: HOURS '$2' is not a number of hours above 0"
        until=$(awk -v n="$NOW" -v h="$2" 'BEGIN { printf "%d", n + h * 3600 }')
    elif [ "$1" = present ]; then until=$((NOW + PRESENT_WORD_H * 3600))
    else until=$((NOW + AWAY_WORD_H * 3600)); fi
    mkdir -p "$STATE_DIR" && tmp=$(mktemp "$STATE_DIR/.state.XXXXXX") || exit 1
    if ! printf 'state=%s\nset=%s\nuntil=%s\n' "$1" "$NOW" "$until" >"$tmp" || ! mv -f "$tmp" "$STATE_FILE"; then
        rm -f "$tmp"
        echo "presence: could not write $STATE_FILE" >&2
        exit 1
    fi
    read_word
    echo "set: $W_LINE ($STATE_FILE)"
}

cmd_clear() {
    [ $# = 0 ] || die "clear takes no arguments; got: $*"
    if [ ! -e "$STATE_FILE" ]; then echo "clear: no word to drop ($STATE_FILE does not exist)"; return; fi
    read_word
    rm -f "$STATE_FILE" || exit 1
    echo "clear: dropped the person's word: $W_LINE"
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
cmd=$1
shift
case $cmd in
    status) [ $# = 0 ] || die "status takes no arguments; got: $*"; status ;;
    set) cmd_set "$@" ;;
    clear) cmd_clear "$@" ;;
    -h | --help | help) usage ;;
    *) die "unknown command '$cmd': status, set present|away [HOURS], or clear" ;;
esac
