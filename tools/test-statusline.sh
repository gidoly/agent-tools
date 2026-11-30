#!/bin/bash
# Gate test of statusline.sh: the line from a sample of Claude Code's JSON, the JSON saved (the last one and one per
# session), a broken input saved nowhere, the progress line while fresh and not once stale, a build's percent, the
# lock's line and a bot's mode line. No network, no Claude Code, about a second.
set -u
H=$(dirname "$(readlink -f "$0")")
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
printf '#!/bin/sh\necho "cpu free | gpu free"\n' >"$T/lock"; chmod +x "$T/lock"
run() { STATUSLINE_DIR=$T/usage STATUSLINE_PROGRESS=$T/progress STATUSLINE_LOCK=${LOCK:-$T/nolock} STATUSLINE_BUILD_OUT=$T/out \
    STATUSLINE_BOT_LINE=$T/bot bash "$H/statusline.sh"; }
json='{"session_id":"s1","model":{"display_name":"Opus"},"context_window":{"used_percentage":12},"rate_limits":{"five_hour":{"used_percentage":30},"seven_day":{"used_percentage":50}}}'
out=$(printf '%s' "$json" | run)
check "the model, the context and both quotas" '[ "$out" = "Opus | ctx 12% | 5h 30% | 7d 50%" ]'
check "the JSON saved as the last one and as its session's" '[ "$(jq -r .session_id "$T/usage/statusline.json")" = s1 ] && [ -s "$T/usage/statusline-s1.json" ]'
out=$(printf '%s' '{"model":{"display_name":"Opus"}}' | run)
check "no rate limits yet: says so" '[ "$out" = "Opus | quota: no data" ]'
out=$(printf '%s' '{"model":{"display_name":"Opus"},"rate_limits":{"seven_day":{"used_percentage":7}}}' | run)
check "only the 7-day quota" '[ "$out" = "Opus | 7d 7%" ]'
printf '%s' "$json" | run >/dev/null
out=$(printf 'not json' | run)
check "a broken input: said, and the last good JSON kept" '[ "$out" = "statusline: invalid json" ] && [ "$(jq -r .session_id "$T/usage/statusline.json")" = s1 ]'
echo "porting the status line" >"$T/progress"
out=$(printf '%s' "$json" | run)
check "a fresh progress line is shown" '[[ $out == *"| porting the status line" ]]'
touch -d '7 hours ago' "$T/progress"
out=$(printf '%s' "$json" | run)
check "a progress line over 6 hours old is not" '[[ $out != *porting* ]]'
mkdir -p "$T/out/main/abc"; printf '[12/48] Building C object x.o\n' >"$T/out/main/abc/build.log"
out=$(printf '%s' "$json" | run)
check "a build running shows its step as a percent" '[[ $out == *"| main 12/48 (25%)"* ]]'
out=$(printf '%s' "$json" | LOCK=$T/lock run)
check "the lock's line" '[[ $out == *"| cpu free | gpu free"* ]]'
echo "home" >"$T/bot"
out=$(printf '%s' "$json" | run)
check "a fresh bot line is shown" '[[ $out == *"| home" ]]'
touch -d '20 minutes ago' "$T/bot"
out=$(printf '%s' "$json" | run)
check "a bot line over 15 minutes old is not" '[[ $out != *"| home"* ]]'
[ $fail = 0 ] && echo "statusline: passed"
exit $fail
