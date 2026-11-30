#!/bin/bash
# Gate test of the repository's own text: no title ID in any tracked file (code, tests, docs), as the README's rules
# say. A token shaped like one (16 hex digits from 010 or 04) is refused unless it is the made-up one tests use,
# 0100aaaabbbb0000 (or its first 15 digits, a process name as the kernel cuts it). Its own refusal is checked on a
# made-up file first, so a grep that matches nothing cannot pass it.
set -u
cd "$(dirname "$(readlink -f "$0")")/.." || exit 1
re='\b0(10|4)[0-9A-Fa-f]{13}[0-9A-Fa-f]?\b'
find_ids() { grep -nIoE "$re" "$@" 2>/dev/null | grep -viE ':0100aaaabbbb0{3,4}$'; }
probe=$(mktemp); trap 'rm -f "$probe"' EXIT
printf 'a real-shaped one: 0100%s5000\nthe made-up one: 0100aaaabbbb0000 and 0100aaaabbbb000\n' ABCD1234 >"$probe"
[ "$(find_ids "$probe" | wc -l)" = 1 ] || { echo "FAIL the check finds a real-shaped ID and passes the made-up one"; exit 1; }
echo "ok   the check finds a real-shaped ID and passes the made-up one"
hits=$(git ls-files -z | xargs -0 grep -nIoE "$re" 2>/dev/null | grep -viE ':0100aaaabbbb0{3,4}$')
if [ -n "$hits" ]; then
    echo "FAIL a title ID in the repository (use 0100aaaabbbb0000 in a test, a game's tag elsewhere):"
    echo "$hits" | sed 's/^/     | /'
    echo "test-no-title-ids: FAILED"; exit 1
fi
echo "ok   no title ID in $(git ls-files | wc -l) tracked files"
echo "test-no-title-ids: all ok"
