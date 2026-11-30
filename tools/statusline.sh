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
#   STATUSLINE_BOT_LINE   one-line files bots write their mode to, a colon between two; each shown while it is under
#                         15 minutes old
#   STATUSLINE_USAGE      a short JSON for bots that report the quota (default ~/.local/state/claude/usage.json):
#                         updated, session_id, model, rate_limits, context_used_percentage, cost_usd, duration_ms
#   STATUSLINE_DETAIL     1 for two lines: the model, the folder, the git branch (* with tracked changes) and the
#                         account label; then a context bar, the session's time and cost, the lines added and removed,
#                         the 5-hour quota when above 0, and the task, builds, lock and bots
#   STATUSLINE_ACCOUNT    a label for the account, shown on the first of those lines only; it is written to no file
#   STATUSLINE_WEEK       1 shows the 7-day quota on the detail lines too, after the 5-hour one
#   STATUSLINE_COLOR      1 colors the detail lines: the model bold, the branch magenta, the context green, yellow from
#                         50% and red from 75%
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
    usage=${STATUSLINE_USAGE:-$state/claude/usage.json}
    mkdir -p "$(dirname "$usage")" && printf '%s' "$input" | jq -c '{updated: (now | floor), session_id, model: .model.display_name,
        rate_limits, context_used_percentage: .context_window.used_percentage, cost_usd: .cost.total_cost_usd,
        duration_ms: .cost.total_duration_ms}' >"$usage.tmp" && mv "$usage.tmp" "$usage"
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

more=""
progress=${STATUSLINE_PROGRESS:-$state/claude-progress/line}
[ -s "$progress" ] && [ -n "$(find "$progress" -mmin -360 2>/dev/null)" ] && more="$more | $(head -c 120 "$progress" | tr -d '\n')"
if [ -n "${STATUSLINE_BUILD_OUT:-}" ]; then
    for f in $(find "$STATUSLINE_BUILD_OUT" -mindepth 3 -maxdepth 3 -name build.log -mmin -1 2>/dev/null | head -4); do
        b=$(basename "$(dirname "$(dirname "$f")")" | cut -c1-16)
        p=$(tail -c 6000 "$f" | grep -aoE '^\[[0-9]+/[0-9]+\]|^ *[0-9]+/[0-9]+ Test' | tail -1 | grep -oE '[0-9]+/[0-9]+')
        [ -n "$p" ] && [ "${p#*/}" -gt 0 ] && more="$more | $b $p ($((${p%/*} * 100 / ${p#*/}))%)"
    done
fi
lock=${STATUSLINE_LOCK:-$here/lock.sh}
[ -x "$lock" ] && machine=$(timeout 1 "$lock" line 2>/dev/null) && [ -n "$machine" ] && more="$more | $machine"
IFS=: read -r -a bots <<<"${STATUSLINE_BOT_LINE:-}"
for bot in "${bots[@]}"; do
    [ -n "$bot" ] && [ -s "$bot" ] && [ -n "$(timeout 1 find "$bot" -mmin -15 2>/dev/null)" ] \
        && mode=$(timeout 1 head -c 100 "$bot" | tr -d '\n') && [ -n "$mode" ] && more="$more | $mode"
done
[ "${STATUSLINE_DETAIL:-0}" = 1 ] || { printf '%s\n' "$line$more"; exit 0; }
# The detail layout, two lines: the model, the folder, the branch and the account; then the context bar, the time,
# the cost, the lines and the 5-hour quota when it is above 0, then what was added above (the task, builds, lock, bots)
c0="" cb="" cm="" cc=""
if [ "${STATUSLINE_COLOR:-0}" = 1 ]; then c0=$'\e[0m' cb=$'\e[1m' cm=$'\e[35m'; fi
color_of() { # PERCENT: green under 50, yellow under 75, red from 75
    [ "${STATUSLINE_COLOR:-0}" = 1 ] || return 0
    awk -v p="$1" 'BEGIN { printf "%s", (p >= 75 ? "\033[31m" : p >= 50 ? "\033[33m" : "\033[32m") }'
}
cwd=$(printf '%s' "$input" | jq -r '.workspace.current_dir // .cwd // empty' 2>/dev/null)
where=""
if [ -n "$cwd" ] && [ -d "$cwd" ]; then
    where=$(basename "$cwd")
    branch=$(timeout 1 git -C "$cwd" symbolic-ref --short HEAD 2>/dev/null || timeout 1 git -C "$cwd" rev-parse --short HEAD 2>/dev/null) && {
        timeout 1 git -C "$cwd" diff --quiet 2>/dev/null && timeout 1 git -C "$cwd" diff --cached --quiet 2>/dev/null || branch="$branch*"
        where="$where $cm$branch$c0"
    }
fi
model=$(printf '%s' "$input" | jq -r '.model.display_name // "?"' 2>/dev/null)
printf '%s\n' "$cb$model$c0${where:+ | $where}${STATUSLINE_ACCOUNT:+ | $STATUSLINE_ACCOUNT}"
pct=$(printf '%s' "$input" | jq -r '.context_window.used_percentage // empty' 2>/dev/null)
cc=$(color_of "${pct:-0}")
detail=$(printf '%s' "$input" | jq -r --arg cc "$cc" --arg c0 "$c0" --arg week "${STATUSLINE_WEEK:-0}" '
  def dur: (. // 0) / 1000 | floor | if . >= 3600 then "\(. / 3600 | floor)h\(. % 3600 / 60 | floor)m"
           else "\(. / 60 | floor)m\(. % 60)s" end;
  (.context_window.used_percentage // null) as $c
  | [ (if $c == null then "ctx ?" else
         $cc + "[" + ("#" * (($c / 10) | floor)) + ("-" * (10 - (($c / 10) | floor))) + "] \($c)%" + $c0 end),
      (.cost.total_duration_ms | dur),
      (if .cost.total_cost_usd == null then empty else "$\(.cost.total_cost_usd * 100 | round / 100)" end),
      "+\(.cost.total_lines_added // 0) -\(.cost.total_lines_removed // 0)",
      (.rate_limits.five_hour.used_percentage // 0 | if . > 0 then "5h \(.)%" else empty end),
      (if $week == "1" and .rate_limits.seven_day.used_percentage != null then "7d \(.rate_limits.seven_day.used_percentage)%"
       else empty end) ] | join(" | ")' 2>/dev/null) || exit 0
printf '%s\n' "$detail$more"
