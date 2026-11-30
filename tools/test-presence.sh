#!/bin/bash
# Gate test of presence: every probe is a fake (dbus-send, loginctl, xset and xrandr on PATH; /proc, the clock and the
# lock folder and /sys by variable), so it runs offline in a few seconds and never reads or touches the real desktop.
set -u
export LC_ALL=C TZ=UTC
unset LOCK_WATCHED
S=$(dirname "$(readlink -f "$0")")/presence.sh
T=$(mktemp -d)
export FK=$T/fake
NOW=$(date -u -d '2026-11-02 00:00' +%s)
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$out${err:+$'\n'$err}" | sed 's/^/     | /'; fail=1; fi; }

mkdir -p "$T/bin"
cat >"$T/bin/dbus-send" <<'EOF'
#!/bin/bash
# The answer is $FK/<method>, an error is $FK/<method>.err; no file: the service is not there. $FK/dbus_sleep hangs it.
[ "${DBUS_SESSION_BUS_ADDRESS:-}" = "unix:path=$FK/bus" ] || { echo "fake dbus-send: wrong bus '${DBUS_SESSION_BUS_ADDRESS:-}'" >&2; exit 1; }
[ -e "$FK/dbus_sleep" ] && exec sleep "$(cat "$FK/dbus_sleep")"
for a; do case $a in --dest=*) dest=${a#--dest=} ;; esac; m=$a; done
[ -e "$FK/${m##*.}.err" ] && { cat "$FK/${m##*.}.err" >&2; exit 1; } # a service that answers with an error
[ -e "$FK/${m##*.}" ] || { echo "Error org.freedesktop.DBus.Error.ServiceUnknown: The name $dest was not provided by any .service files" >&2; exit 1; }
echo "method return time=1 sender=:1.16 -> destination=:1.2 serial=3 reply_serial=2"
cat "$FK/${m##*.}"
EOF
cat >"$T/bin/loginctl" <<'EOF'
#!/bin/bash
[ "$*" = "show-session 15 -p LockedHint -p Active -p Type" ] || { echo "fake loginctl: unexpected: $*" >&2; exit 1; }
[ -e "$FK/loginctl" ] || { echo "Failed to get session: No session '15' known" >&2; exit 1; }
cat "$FK/loginctl"
EOF
cat >"$T/bin/xset" <<'EOF'
#!/bin/bash
[ "$*" = q ] && [ "$DISPLAY" = :0 ] && [ "${XAUTHORITY:-}" = "$FK/xauth" ] || { echo "fake xset: unexpected: $* DISPLAY=$DISPLAY XAUTHORITY=${XAUTHORITY:-}" >&2; exit 1; }
cat "$FK/xset"
EOF
cat >"$T/bin/xrandr" <<'EOF'
#!/bin/bash
[ "$*" = --current ] || { echo "fake xrandr: '$*' would probe the outputs again" >&2; exit 1; }
[ "$DISPLAY" = :0 ] && [ "${XAUTHORITY:-}" = "$FK/xauth" ] || { echo "fake xrandr: DISPLAY=$DISPLAY" >&2; exit 1; }
cat "$FK/xrandr"
EOF
chmod +x "$T/bin"/*

mkproc() { # PID PPID COMM [VAR=value...]: a process of this user in the fake /proc
    local d=$FK/proc/$1 comm=${3:0:15} # the kernel keeps 15 characters
    mkdir -p "$d"
    echo "$comm" >"$d/comm"
    printf 'Name:\t%s\nPPid:\t%s\n' "$comm" "$2" >"$d/status"
    echo "$1 ($comm) S $2 $(printf '0 %.0s' {1..17})$((1000 + $1))" >"$d/stat"
    printf '%s\0' "$comm" >"$d/cmdline"
    shift 3
    if [ $# -gt 0 ]; then printf '%s\0' "$@"; fi >"$d/environ"
}
base() { # someone is at the keyboard: input 12 s ago, unlocked, monitor on, one output, nothing else running
    rm -rf "$FK"
    mkdir -p "$FK/proc" "$T/locks/who"
    mkproc 100 1 plasmashell "DBUS_SESSION_BUS_ADDRESS=unix:path=$FK/bus" DISPLAY=:0 "XAUTHORITY=$FK/xauth" XDG_SESSION_ID=15
    mkproc 110 1 steam DISPLAY=:0
    mkproc 111 110 steamwebhelper DISPLAY=:0
    mkproc 120 1 dolphin DISPLAY=:0
    echo '   uint32 12300' >"$FK/GetSessionIdleTime"
    echo '   boolean false' >"$FK/GetActive"
    printf '   array [\n   ]\n' >"$FK/ListInhibitions"
    printf 'LockedHint=no\nActive=yes\nType=x11\n' >"$FK/loginctl"
    printf 'DPMS (Display Power Management Signaling):\n  Standby: 0    Suspend: 0    Off: 0\n  DPMS is Enabled\n  Monitor is On\n' >"$FK/xset"
    printf 'Screen 0: minimum 320 x 200, current 1920 x 1080, maximum 16384 x 16384\nDisplayPort-2 connected primary 1920x1080+0+0 (normal left inverted right x axis y axis) 598mm x 336mm\n   1920x1080     60.00*+\nHDMI-A-0 disconnected (normal left inverted right x axis y axis)\n' >"$FK/xrandr"
}
idle() { echo "   uint32 $(($1 * 1000 + 300))" >"$FK/GetSessionIdleTime"; }
run() { # presence.sh ARGS, faked: what it prints in $out, its errors in $err, its exit status in $rc
    out=$(env PATH="$T/bin:$PATH" PRESENCE_PROC="$FK/proc" PRESENCE_SYS="$FK/sys" PRESENCE_NOW="${AT:-$NOW}" PRESENCE_STATE_DIR="$T/state" \
        CLAUDE_LOCK_DIR="$T/locks" PRESENCE_TIMEOUT_S="${TO:-2}" bash "$S" "$@" 2>"$T/err")
    rc=$?
    err=$(cat "$T/err")
}
first() { head -1 <<<"$out"; }
line() { sed -n "s/^$1: //p" <<<"$out"; }

base; run status
check "input 12 s ago: present" "[ \"\$(first)\" = present ]"
check "the idle line says the value (12 s, 12300 ms)" "[ \"\$(line idle)\" = '12 s (org.freedesktop.ScreenSaver GetSessionIdleTime 12300 ms)' ]"
check "present: display :0, no long suites" "[ \"\$(line display)\" = :0 ] && [ \"\$(line 'long suites')\" = 'no (present)' ]"
check "locked says no with both readings" "[ \"\$(line locked)\" = 'no (loginctl session 15 LockedHint=no; screensaver active=false)' ]"
check "the Steam client and Dolphin (files) are not their apps" "[ \"\$(line 'their apps')\" = none ]"
check "outputs name the active one" "[ \"\$(line outputs)\" = '1 active of 1 connected on :0: DisplayPort-2 1920x1080+0+0' ]"
check "status writes nothing (no state folder made)" "[ ! -e '$T/state' ] && [ \$rc = 0 ]"

rm -rf "$FK"; mkdir -p "$FK/proc"; mkproc 700 1 kwin_wayland DISPLAY=:1; printf 'kwin_wayland\0--virtual\0--xwayland\0' >"$FK/proc/700/cmdline"; run status
check "only the A/B runner's kwin --virtual and no session of theirs: away, display xvfb, the why says so" "[ \"\$(first)\" = away ] && [ \"\$(line display)\" = xvfb ] && grep -q '^why: no desktop session of theirs runs (none of plasmashell kwin_x11 kwin_wayland ksmserver runs as uid' <<<\"\$out\""
base; mkproc 700 1 kwin_wayland DISPLAY=:1; printf 'kwin_wayland\0--virtual\0' >"$FK/proc/700/cmdline"; run status
check "their plasmashell beside the runner's kwin --virtual: their session decides (present on :0)" "[ \"\$(first)\" = present ] && [ \"\$(line display)\" = :0 ]"
base; idle 299; run status
check "idle 299 s: still present (under 300)" "[ \"\$(first)\" = present ]"
base; idle 300; run status
check "idle 300 s: unknown, the line names 300 and 1200" "[ \"\$(first)\" = unknown ] && [ \"\$(line why)\" = 'idle 300 s is between 300 s (present) and 1200 s (away)' ]"
check "unknown: display xvfb (their display only while they are here), no long suites" "[ \"\$(line display)\" = xvfb ] && [ \"\$(line 'long suites')\" = 'no (unknown)' ]"
base; idle 1199; run status
check "idle 1199 s: unknown" "[ \"\$(first)\" = unknown ]"
base; idle 1200; run status
check "idle 1200 s: away" "[ \"\$(first)\" = away ] && grep -q '^why: no input for 1200 s' <<<\"\$out\""
check "away: display xvfb, long suites yes" "[ \"\$(line display)\" = xvfb ] && [ \"\$(line 'long suites')\" = yes ]"

base; printf 'LockedHint=yes\nActive=yes\n' >"$FK/loginctl"; run status
check "locked with input 12 s ago: away, locked yes" "[ \"\$(first)\" = away ] && [ \"\$(line why)\" = 'the session is locked' ] && grep -q '^locked: yes (loginctl session 15 LockedHint=yes' <<<\"\$out\""
base; rm "$FK/loginctl"; echo '   boolean true' >"$FK/GetActive"; run status
check "loginctl fails, screensaver active: away, loginctl's error shown" "[ \"\$(first)\" = away ] && grep -q \"^locked: yes (loginctl exit 1: Failed to get session: No session '15' known; screensaver active=true)\" <<<\"\$out\""
base; sed -i 's/Monitor is On/Monitor is Off/' "$FK/xset"; run status
check "monitor off (DPMS): away" "[ \"\$(first)\" = away ] && [ \"\$(line why)\" = 'the monitor is off (DPMS)' ]"
base; sed -i 's/ primary 1920x1080+0+0//' "$FK/xrandr"; run status
check "no active output on :0: away, the count says 0 of 1" "[ \"\$(first)\" = away ] && [ \"\$(line outputs)\" = '0 active of 1 connected on :0' ]"
base; printf 'LockedHint=no\nActive=no\n' >"$FK/loginctl"; run status
check "the session is not in front (another VT): away" "[ \"\$(first)\" = away ] && [ \"\$(line why)\" = 'session 15 is not the one in front of its seat' ]"

base; idle 1500
printf '   array [\n      struct {\n         string "firefox"\n         string "Playing video"\n      }\n   ]\n' >"$FK/ListInhibitions"
run status
check "idle 1500 s with a video holding the screen on: unknown, names it" "[ \"\$(first)\" = unknown ] && [ \"\$(line why)\" = 'no input for 1500 s, but firefox (Playing video) holds the screen on' ]"

base; idle 1500; mkproc 200 120 0100aaaabbbb0000 DISPLAY=:0; run status
check "their recompiled game with idle 1500 s (a pad): present" "[ \"\$(first)\" = present ] && [ \"\$(line 'their apps')\" = '0100aaaabbbb000 pid 200' ]"
base; mkproc 210 110 reaper DISPLAY=:0 SteamAppId=1145360; printf 'reaper\0SteamLaunch\0AppId=1145360\0--\0game\0' >"$FK/proc/210/cmdline"; idle 4000; run status
check "a Steam game (reaper) names its AppId and makes them present" "[ \"\$(first)\" = present ] && [ \"\$(line 'their apps')\" = 'steam AppId=1145360 (reaper pid 210)' ]"

base; mkproc 300 1 claude DISPLAY=:0; mkproc 301 300 bash DISPLAY=:0 CLAUDECODE=1; mkproc 302 301 eden-cli DISPLAY=:0 CLAUDECODE=1; idle 10; run status
check "an agent's emulator on :0 with idle 10 s: unknown (it resets the clock)" "[ \"\$(first)\" = unknown ] && grep -q '^why: idle 10 s may be an agent.s app' <<<\"\$out\""
check "the agent's emulator is listed as an agent's, not theirs" "[ \"\$(line 'their apps')\" = none ] && [ \"\$(line 'agent apps on :0')\" = 'eden-cli pid 302, CLAUDECODE in its environment' ]"
idle 100; run status
check "the same with idle 100 s (over the 35 s tickle): present" "[ \"\$(first)\" = present ]"
base; mkproc 400 1 tmux DISPLAY=:0; mkproc 401 400 bash DISPLAY=:0; : >"$T/locks/who/401"; mkproc 402 401 flock DISPLAY=:0; mkproc 403 402 0100aaaabbbb0000 DISPLAY=:0; idle 5; run status
check "a game under a lock.sh with no agent variable is an agent's run" "[ \"\$(first)\" = unknown ] && [ \"\$(line 'agent apps on :0')\" = '0100aaaabbbb000 pid 403, under lock.sh pid 401' ]"
rm -f "$T/locks/who/401"
base; mkproc 300 1 claude DISPLAY=:0; mkproc 401 300 bash DISPLAY=:0 CLAUDECODE=1; echo 'a person watches: the title screen' >"$T/locks/who/401"
mkproc 402 401 0100aaaabbbb0000 DISPLAY=:0 CLAUDECODE=1; idle 1500; run status
check "a game under a lock.sh labelled 'a person watches...' is theirs, though an agent started it: present" "[ \"\$(first)\" = present ] && [ \"\$(line 'their apps')\" = '0100aaaabbbb000 pid 402 (lock.sh pid 401: a person watches: the title screen)' ] && [ \"\$(line 'agent apps on :0')\" = none ]"
echo 'the forest, watched' >"$T/locks/who/401"; LOCK_WATCHED='the forest' run status
check "LOCK_WATCHED sets the label prefix, as in lock.sh" "[ \"\$(first)\" = present ] && grep -q '^their apps: 0100aaaabbbb000 pid 402 (lock.sh pid 401: the forest, watched)' <<<\"\$out\""
rm -f "$T/locks/who/401"
base; mkproc 500 1 grok DISPLAY=:0; mkproc 501 500 python3 DISPLAY=:0; mkproc 502 501 retroarch DISPLAY=:0; idle 5; run status
check "a game under grok is an agent's run" "[ \"\$(line 'agent apps on :0')\" = 'retroarch pid 502, under grok pid 500' ]"
base; mkproc 600 1 0100aaaabbbb0000 DISPLAY=:78; idle 1500; run status
check "an unmarked game on another display is not theirs: away, long suites yes" "[ \"\$(first)\" = away ] && [ \"\$(line 'their apps')\" = none ] && [ \"\$(line 'long suites')\" = yes ]"
base; mkproc 650 1 0100aaaabbbb0000 DISPLAY=:78 WAYLAND_DISPLAY=wayland-9; idle 1500; run status
check "an unmarked game on another compositor (WAYLAND_DISPLAY wayland-9, not theirs) is not theirs: away" "[ \"\$(first)\" = away ] && [ \"\$(line 'their apps')\" = none ]"
base; printf 'WAYLAND_DISPLAY=wayland-1\0' >>"$FK/proc/100/environ"
mkproc 660 1 retroarch WAYLAND_DISPLAY=wayland-1; idle 1500; run status
check "their native Wayland game on their compositor's wayland-1 (no DISPLAY): present" "[ \"\$(first)\" = present ] && [ \"\$(line 'their apps')\" = 'retroarch pid 660' ]"
base; mkproc 600 1 0100aaaabbbb0000 DISPLAY=:78; idle 1500
mkproc 610 1 claude DISPLAY=:0; mkproc 611 610 0100aaaabbbb0000 DISPLAY=:78 CLAUDECODE=1
printf '   array [\n      struct {\n         string "SDL Application"\n         string "Playing a game"\n      }\n   ]\n' >"$FK/ListInhibitions"; run status
check "a held screen with an agent's game on an Xvfb: unknown, and the why names that game" "[ \"\$(first)\" = unknown ] && grep -q \"^why: no input for 1500 s, but SDL Application (Playing a game) holds the screen on (an agent's game runs elsewhere and may be the one holding it: 0100aaaabbbb000 pid 611 on :78)\" <<<\"\$out\""
base; mkproc 620 1 retroarch DISPLAY=:0.0; idle 1500; run status
check "their game on :0.0 is on :0" "[ \"\$(first)\" = present ] && [ \"\$(line 'their apps')\" = 'retroarch pid 620' ]"
base; mkproc 700 1 obs DISPLAY=:0; idle 1500; run status
check "away with their OBS open: long suites no, naming it" "[ \"\$(first)\" = away ] && [ \"\$(line 'long suites')\" = 'no (away, but their obs pid 700 runs)' ]"

base; echo 5 >"$FK/dbus_sleep"; TO=0.3; t0=$(date +%s%N); run status; t=$((($(date +%s%N) - t0) / 1000000)); TO=
check "a hung session bus costs one timeout ($t ms, under 2000)" "[ $t -lt 2000 ]"
check "the idle line says it timed out after 0.3 s" "[ \"\$(line idle)\" = 'unread (dbus-send timed out after 0.3 s)' ]"
check "the bus is not asked again, and says why" "grep -q 'screensaver unread (not asked: the session bus did not answer GetSessionIdleTime in 0.3 s)' <<<\"\$out\""
check "with the bus hung and nothing else deciding: unknown" "[ \"\$(first)\" = unknown ] && [ \"\$(line why)\" = 'the idle time is unread and nothing else decides' ]"
base; cp "$T/bin/xset" "$T/xset.real"; printf '#!/bin/bash\nexec sleep 5\n' >"$T/bin/xset"; TO=0.3; t0=$(date +%s%N); run status; t=$((($(date +%s%N) - t0) / 1000000)); TO=
mv "$T/xset.real" "$T/bin/xset"
check "a hung X server costs one timeout ($t ms, under 2000), xrandr is not asked" "[ $t -lt 2000 ] && [ \"\$(line monitor)\" = 'unread (xset timed out after 0.3 s)' ] && [ \"\$(line outputs)\" = 'unread (not asked: :0 did not answer xset in 0.3 s)' ]"
base; rm "$FK/GetSessionIdleTime"; run status
check "no idle service: both names' errors shown" "grep -q '^idle: unread (dbus-send exit 1: Error org.freedesktop.DBus.Error.ServiceUnknown: The name org.freedesktop.ScreenSaver was not provided by any .service files; dbus-send exit 1: Error .*org.kde.screensaver' <<<\"\$out\""
drm() { # NAME STATUS ENABLED DPMS: a connector in the fake /sys/class/drm
    mkdir -p "$FK/sys/class/drm/$1"; echo "$2" >"$FK/sys/class/drm/$1/status"
    echo "$3" >"$FK/sys/class/drm/$1/enabled"; echo "$4" >"$FK/sys/class/drm/$1/dpms"
}
wayland() { printf 'LockedHint=no\nActive=yes\nType=wayland\n' >"$FK/loginctl"; } # the session is a Wayland one
base; wayland; drm card1-DP-2 connected enabled Off; drm card1-DP-3 connected disabled Off; drm card1-HDMI-A-1 disconnected disabled Off; run status
check "Wayland, the one enabled output's DRM dpms Off: away, read from DRM, not from X" "[ \"\$(first)\" = away ] && [ \"\$(line why)\" = 'the monitor is off (DPMS)' ] && [ \"\$(line outputs)\" = '1 enabled of 2 connected (DRM): DP-2 dpms Off' ]"
base; wayland; drm card1-DP-2 connected enabled On; run status
check "Wayland, DRM dpms On with input 12 s ago: present, monitor on from DRM" "[ \"\$(first)\" = present ] && [ \"\$(line monitor)\" = 'on (DRM dpms of an enabled output)' ]"
base; wayland; run status
check "Wayland with no DRM connector readable: the screen is unread, not away" "[ \"\$(first)\" = present ] && [ \"\$(line outputs)\" = \"unread (no DRM connector in $FK/sys/class/drm)\" ]"
base; printf 'LockedHint=no\nActive=yes\nType=wayland\n' >"$FK/loginctl"; rm "$FK/GetSessionIdleTime"
echo 'Error org.freedesktop.DBus.Error.NotSupported: GetSessionIdleTime is not supported on this platform' >"$FK/GetSessionIdleTime.err"; run status
check "unknown in a Wayland session with no idle time: display xvfb, not their screen" "[ \"\$(line display)\" = xvfb ] && [ \"\$(line 'long suites')\" = 'no (unknown)' ]"
check "a Wayland session whose compositor has no idle time: not available, and the why says so" "grep -q '^idle: not available (Wayland session 15: dbus-send exit 1: Error org.freedesktop.DBus.Error.NotSupported' <<<\"\$out\" && [ \"\$(first)\" = unknown ] && [ \"\$(line why)\" = 'the idle time is not available in a Wayland session and nothing else decides' ]"
base; rm -r "$FK/proc/100"; run status
check "no desktop session: away (no runs on a login screen), the lines say what is missing" "[ \"\$(first)\" = away ] && grep -q '^idle: unread (no session bus: none of plasmashell kwin_x11 kwin_wayland ksmserver runs as uid' <<<\"\$out\""
base; mkproc 900 1 plasmashell "DBUS_SESSION_BUS_ADDRESS=unix:path=/old/bus" DISPLAY=:0 "XAUTHORITY=$FK/xauth" XDG_SESSION_ID=15
echo "900 (plasmashell) S 1 $(printf '0 %.0s' {1..17})1" >"$FK/proc/900/stat"; run status # older, higher pid (pids wrap)
check "two plasmashells: the one started last is used, not the higher pid" "[ \"\$(first)\" = present ] && grep -q 'plasmashell pid 100' <<<\"\$out\""

base; run set away
check "set away: 12 h" "[ \$rc = 0 ] && grep -q '^set: away, said 2026-11-02 00:00 (0 s ago), until 2026-11-02 12:00 (12 h 0 min left)' <<<\"\$out\""
run status
check "the person's word away wins over input 12 s ago, and the signals still show" "[ \"\$(first)\" = away ] && [ \"\$(line why)\" = \"the person's word\" ] && [ \"\$(line signals)\" = 'present (input 12 s ago (present under 300 s))' ]"
check "away by the person's word: xvfb, long suites yes" "[ \"\$(line display)\" = xvfb ] && [ \"\$(line 'long suites')\" = yes ]"
AT=$((NOW + 43199)) run status
check "away by the person's word still holds at 11 h 59 min" "[ \"\$(first)\" = away ] && [ \"\$(line why)\" = \"the person's word\" ]"
AT=$((NOW + 86400)) run status
check "a forgotten away word has ended a day later: the signals decide (input 12 s ago, present)" "[ \"\$(first)\" = present ] && grep -q '^word: away, said 2026-11-02 00:00 (24 h 0 min ago), ended 2026-11-02 12:00 (12 h 0 min ago), so the signals decide' <<<\"\$out\""
mkdir -p "$T/state"; printf 'state=away\nset=%s\nuntil=never\n' "$NOW" >"$T/state/state"; run status
check "a word file from before, with until=never, still reads" "[ \"\$(first)\" = away ] && grep -q 'until they say otherwise' <<<\"\$out\""
run set present
check "set present: 2 h" "grep -q '^set: present, said 2026-11-02 00:00 (0 s ago), until 2026-11-02 02:00 (2 h 0 min left)' <<<\"\$out\""
idle 5000; AT=$((NOW + 7199)) run status
check "present by the person's word at 1 h 59 min, idle 5000 s" "[ \"\$(first)\" = present ]"
AT=$((NOW + 7200)) run status
check "at 2 h the person's word has ended: the signals decide (away), the word line says when it ended" "[ \"\$(first)\" = away ] && grep -q '^word: present, said 2026-11-02 00:00 (2 h 0 min ago), ended 2026-11-02 02:00 (0 s ago), so the signals decide' <<<\"\$out\""
run set away 1.5
check "set away 1.5: until 01:30" "grep -q 'until 2026-11-02 01:30 (1 h 30 min left)' <<<\"\$out\""
run clear
check "clear drops it and says what it was" "[ \$rc = 0 ] && grep -q '^clear: dropped the person.s word: away, said' <<<\"\$out\" && [ ! -e '$T/state/state' ]"
run clear
check "clear with no word says so" "[ \$rc = 0 ] && grep -q '^clear: no word to drop' <<<\"\$out\""
mkdir -p "$T/state"; printf 'state=maybe\nset=1\nuntil=never\n' >"$T/state/state"; base; run status
check "a broken word file is shown with its values, on stderr too, and the signals decide" "[ \"\$(first)\" = present ] && grep -q '^word: unreadable: .* has state=maybe set=1 until=never' <<<\"\$out\" && grep -q '^presence: unreadable: .* has state=maybe' <<<\"\$err\""
rm "$T/state/state"

for bad in "set maybe" "set present 0" "set present -1" "set away abc" "set present 1 2" "set" "status now" "clear all" "nope"; do
    run $bad
    check "refused with its error: $bad (exit $rc)" "[ \$rc = 2 ] && [ -z \"\$out\" ] && grep -q '^presence: ' <<<\"\$err\""
done
run set present abc
check "a bad HOURS names the value" "grep -q \"HOURS 'abc' is not a number of hours above 0\" <<<\"\$err\""
check "nothing was written by the refused sets" "[ ! -e '$T/state/state' ]"

rm -r "$T"
[ "$fail" = 0 ] && echo "presence: passed" || { echo "presence: FAILED"; exit 1; }
