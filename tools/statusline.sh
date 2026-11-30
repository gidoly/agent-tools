#!/usr/bin/env bash
# statusline.sh: Claude Code's status line (settings.json, statusLine.command). It prints one line: the model, the
# context used, the 5-hour and 7-day quota, then the task line an agent keeps, the builds and tests running, who holds
# the machine's locks, and a bot's mode line, each only when it is there. It also saves the JSON Claude Code sends it,
# so an agent or a bot can read its own quota: STATUSLINE_DIR/statusline.json for the session that updated last, and
# statusline-<session_id>.json for each session (removed after 7 days without an update). The rate limits only come
# on a Pro or Max plan, after the session's first answer.
#
#   STATUSLINE_DIR        where the JSON goes (default $CLAUDE_CONFIG_DIR/usage, else ~/.claude/usage)
#   STATUSLINE_PROGRESS   a one-line file an agent writes its task to (default ~/.local/state/claude-progress/line);
#                         shown while it is under 6 hours old
#   STATUSLINE_BUILD_OUT  a folder whose */*/build.log written in the last minute show their ninja [N/M] or ctest
#                         N/M Test as a percent (none by default)
#   STATUSLINE_LOCK       the machine lock (default lock.sh beside this script): its `line`, when it answers in 1 s
#   STATUSLINE_BOT_LINE   a one-line file a bot writes its mode to; shown while it is under 15 minutes old
set -u
here=$(dirname "$(readlink -f "$0")")
dir=${STATUSLINE_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/usage}
state=${XDG_STATE_HOME:-}
[[ $state == /* ]] || state=$HOME/.local/state
mkdir -p "$dir"
input=$(cat)
# Only valid JSON is saved, so a broken input never replaces the last good one
if printf '%s' "$input" | jq -e . >/dev/null 2>&1; then
    # The Claude Code process that runs this line (the nearest claude above it): a bot follows its session by this
    # pid when a /clear or a resume changes the session id. The parent pid is read past the comm, which may hold spaces
    pid=$PPID
    while [[ $pid =~ ^[0-9]+$ && $pid -gt 1 && $(cat "/proc/$pid/comm" 2>/dev/null) != claude ]]; do
        stat=$(cat "/proc/$pid/stat" 2>/dev/null) || { pid=0; break; }
        rest=${stat##*) }
        read -r _ pid _ <<<"$rest"
    done
    if [[ $pid =~ ^[0-9]+$ && $pid -gt 1 ]]; then
        input=$(printf '%s' "$input" | jq -c --argjson p "$pid" '. + {claude_pid: $p}')
    fi
    printf '%s' "$input" >"$dir/statusline.json.tmp" && mv "$dir/statusline.json.tmp" "$dir/statusline.json"
    session=$(printf '%s' "$input" | jq -r '.session_id // empty')
    if [[ $session =~ ^[A-Za-z0-9_-]+$ ]]; then
        printf '%s' "$input" >"$dir/statusline-$session.json.tmp" && mv "$dir/statusline-$session.json.tmp" "$dir/statusline-$session.json"
    fi
    find "$dir" -maxdepth 1 -type f -name 'statusline-*.json' -mtime +7 -delete
fi

line=$(printf '%s' "$input" | jq -r '
  (.model.display_name // "?") as $m0
  | (if .context_window.used_percentage == null then $m0 else "\($m0) | ctx \(.context_window.used_percentage)%" end) as $m
  | (.rate_limits.five_hour // null) as $h
  | (.rate_limits.seven_day // null) as $d
  | if $h == null and $d == null then "\($m) | quota: no data"
    elif $h == null then "\($m) | 7d \($d.used_percentage // "?" | tostring)%"
    else "\($m) | 5h \($h.used_percentage // "?" | tostring)%"
         + (if $d == null then "" else " | 7d \($d.used_percentage // "?" | tostring)%" end)
    end' 2>/dev/null) || line="statusline: invalid json"

progress=${STATUSLINE_PROGRESS:-$state/claude-progress/line}
[ -s "$progress" ] && [ -n "$(find "$progress" -mmin -360 2>/dev/null)" ] && line="$line | $(head -c 120 "$progress" | tr -d '\n')"
if [ -n "${STATUSLINE_BUILD_OUT:-}" ]; then
    for f in $(find "$STATUSLINE_BUILD_OUT" -mindepth 3 -maxdepth 3 -name build.log -mmin -1 2>/dev/null | head -4); do
        b=$(basename "$(dirname "$(dirname "$f")")" | cut -c1-16)
        p=$(tail -c 6000 "$f" | grep -aoE '^\[[0-9]+/[0-9]+\]|^ *[0-9]+/[0-9]+ Test' | tail -1 | grep -oE '[0-9]+/[0-9]+')
        [ -n "$p" ] && [ "${p#*/}" -gt 0 ] && line="$line | $b $p ($((${p%/*} * 100 / ${p#*/}))%)"
    done
fi
lock=${STATUSLINE_LOCK:-$here/lock.sh}
[ -x "$lock" ] && machine=$(timeout 1 "$lock" line 2>/dev/null) && [ -n "$machine" ] && line="$line | $machine"
bot=${STATUSLINE_BOT_LINE:-}
[ -n "$bot" ] && [ -s "$bot" ] && [ -n "$(timeout 1 find "$bot" -mmin -15 2>/dev/null)" ] \
    && mode=$(timeout 1 head -c 100 "$bot" | tr -d '\n') && [ -n "$mode" ] && line="$line | $mode"
printf '%s\n' "$line"
