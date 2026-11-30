#!/bin/bash
# Gate test of check-set-globals.py: a C file with every kind of static it reads, the candidates it names and the
# ones it leaves, the --base form over a git tree, and the refusals. Under a second.
set -u -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
t=$(mktemp -d)
trap 'rm -r -- "$t"' EXIT
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

cat > "$t/a.c" <<'C'
/* answers = 1; a comment's use is no use */
static unsigned copies, answers;
static unsigned long long seen[2], kept[2];
static int flag = 0;
static const int limit = 4;
static char* name;
static unsigned read_later;
static int helper(int x) { return x + limit; }
static void run(void) {
    copies++;
    answers++;
    seen[0] = 1, seen[1] = 2;
    kept[0] = 3;
    flag |= 2;
    name = "answers = flag";
    read_later += 1;
}
int main(void) {
    run();
    return copies == 1 && kept[0] == 3 && name && helper(read_later) ? 0 : 1;
}
C
out=$(python3 "$here/check-set-globals.py" "$t/a.c" 2> "$t/err")
rc=$?
check "candidates give exit 1" '[ $rc -eq 1 ]'
check "a counter only incremented is named, with its line" 'grep -q "a.c:2: answers is set and never read (1 write)" <<< "$out"'
check "an array only assigned is named" 'grep -q "a.c:3: seen is set and never read (2 writes)" <<< "$out"'
check "a flag only or-ed is named" 'grep -q "a.c:4: flag is set and never read (1 write)" <<< "$out"'
check "three candidates, no other" '[ "$(wc -l <<< "$out")" -eq 3 ]'
check "the count goes to stderr" 'grep -q "3 candidate(s) in 1 file(s)" "$t/err"'

sed -i 's/copies == 1/copies == 1 \&\& answers == 1 \&\& seen[1] == 2 \&\& flag/' "$t/a.c"
python3 "$here/check-set-globals.py" "$t/a.c" > "$t/out" 2> "$t/err"
check "every one read: exit 0 and nothing printed" '[ $? -eq 0 ] && [ ! -s "$t/out" ]'

# a read only inside a platform's #if is no read where that platform is left out: the Windows jobs stop on it
cat > "$t/p.c" <<'C'
#include <stdio.h>
static int secret, same, both, apart, debug_only, inside;
#define SNX_DEBUG 0
int main(void) {
    secret = 1;
    same = 1;
    both = 1;
    apart = 1;
    debug_only = 1;
#ifndef _WIN32
    inside = 1;
#endif
#ifndef _WIN32
    if (secret) puts("readable");
#endif
#if !defined(_WIN32)
    if (inside) puts("inside");
#endif
#ifdef _WIN32
    if (both) puts("windows");
#else
    if (both) puts("elsewhere");
#endif
#if defined(_WIN32)
    if (apart) puts("windows");
#endif
#if !defined(_WIN32)
    if (apart) puts("elsewhere");
#endif
#if SNX_DEBUG
    if (debug_only) puts("debug");
#endif
    return same;
}
C
out=$(python3 "$here/check-set-globals.py" "$t/p.c" 2> /dev/null)
rc=$?
check "a read only under #ifndef _WIN32 of a value set outside it is named, with the block and its line" \
    '[ $rc -eq 1 ] && grep -q "p.c:2: secret is read only under #ifndef _WIN32 (line 14) and set outside it (1 write)" <<< "$out"'
check "one set and read under the same condition, written two ways, is not" '! grep -q " inside " <<< "$out"'
check "reads in both branches of an #ifdef ... #else are not" '! grep -q " both " <<< "$out"'
check "reads under a condition and under its opposite, apart, are not" '! grep -q " apart " <<< "$out"'
check "an #if that names no platform is not a platform" '! grep -q " debug_only " <<< "$out"'
check "one candidate in it, no other" '[ "$(wc -l <<< "$out")" -eq 1 ]'

# no signing: a commit that signs opens a passphrase dialog on the screen
git -C "$t" init -q && git -C "$t" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m base
printf 'static int lost;\nvoid f(void) { lost = 1; }\n' > "$t/b.c"
printf 'static int lost;\nvoid f(void) { lost = 1; }\n' > "$t/c.h"
git -C "$t" add b.c c.h
out=$(python3 "$here/check-set-globals.py" --base HEAD "$t" 2> /dev/null)
check "--base reads the .c files changed since it, staged ones too" '[ $? -eq 1 ] && grep -q "b.c:1: lost is set and never read" <<< "$out"'
check "and no other file" '[ "$(wc -l <<< "$out")" -eq 1 ]'

python3 "$here/check-set-globals.py" > /dev/null 2>&1
check "no argument is exit 2" '[ $? -eq 2 ]'
python3 "$here/check-set-globals.py" "$t/none.c" > /dev/null 2> "$t/err"
check "a missing file is exit 2, named" '[ $? -eq 2 ] && grep -q "none.c is not a file" "$t/err"'
python3 "$here/check-set-globals.py" --base nope "$t" > /dev/null 2> "$t/err"
check "a base git does not know is exit 2, named" '[ $? -eq 2 ] && grep -q "git diff against nope" "$t/err"'

echo "$fails failed"
[ "$fails" -eq 0 ]
