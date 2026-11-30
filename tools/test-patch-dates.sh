#!/bin/bash
# Gate test for tools/patch-dates.py, in a throwaway repository with fixed dates (about a second).
set -u
TOOL=${PATCH_DATES:-$(dirname "$(readlink -f "$0")")/patch-dates.py}
R=$(mktemp -d "${TMPDIR:-/tmp}/patch-dates-test.XXXXXX")
trap 'rm -rf "$R"' EXIT
fails=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
g() { git -C "$R" -c user.name=AO55 -c user.email=AO55@reden-emu.dev -c commit.gpgsign=false "$@"; }
at() { export GIT_AUTHOR_DATE="$1 -0300" GIT_COMMITTER_DATE="$1 -0300"; }   # epoch seconds
cdate() { git -C "$R" log -1 --format=%ct "$1"; }
adate() { git -C "$R" log -1 --format=%at "$1"; }
pd() { python3 "$TOOL" --repo "$R" "$@" >"$R.out" 2>&1; }
T0=1760000000 T1=1760001000 T2=1760002000 T3=1760003000 T4=1760004000 T5=1760005000 T6=1760006000
T7=1760007000 T8=1760008000 T9=1760009000 T10=1760010000 T11=1760011000

git init -q -b main "$R"
printf '1\n2\n3\n4\n5\n' > "$R/a.txt"; printf 'list: x\n' > "$R/list.txt"
at $T0; g add -A; g commit -q -m "base"
g switch -q -c feature
at $T1; sed -i 's/^2$/two/' "$R/a.txt"; g commit -q -am "A" -m "Change-Id: I$(printf 'a%.0s' {1..40})"
at $T2; sed -i 's/^list: x$/list: x b/' "$R/list.txt"; g commit -q -am "B" -m "Change-Id: I$(printf 'b%.0s' {1..40})"
g switch -q main
at $T3; echo c > "$R/c.txt"; g add c.txt; g commit -q -m "M1"
g switch -q feature

# 1. a clean rebase: both commits get back the dates of their change
at $T4; g rebase -q main feature
check "a clean rebase sets the committer date to now" "$(cdate feature)" "$T4"
tree=$(git -C "$R" rev-parse 'feature^{tree}'); msg=$(git -C "$R" log -2 --format=%B feature)
pd main feature
check "after it, A has its own date again" "$(cdate feature~1)" "$T1"
check "and B too" "$(cdate feature)" "$T2"
check "the author date is untouched" "$(adate feature~1) $(adate feature)" "$T1 $T2"
check "the tree is the same" "$(git -C "$R" rev-parse 'feature^{tree}')" "$tree"
check "the messages are the same, Change-Id included" "$(git -C "$R" log -2 --format=%B feature)" "$msg"
check "the commits still sit on main" "$(git -C "$R" rev-parse feature~2)" "$(git -C "$R" rev-parse main)"
check "the checked-out branch's work tree is clean" "$(git -C "$R" status --porcelain)" ""

# 2. a second run changes nothing
tip=$(git -C "$R" rev-parse feature)
pd main feature
check "a second run leaves the branch alone" "$(git -C "$R" rev-parse feature)" "$tip"

# 3. a conflict resolved by hand is a change: B keeps the date of its resolution, A its own
g switch -q main
at $T5; sed -i 's/^list: x$/list: x m/' "$R/list.txt"; g commit -q -am "M2"
g switch -q feature
at $T6
g rebase -q main feature >/dev/null 2>&1
printf 'list: x m b\n' > "$R/list.txt"; g add list.txt; GIT_EDITOR=true g rebase --continue >/dev/null 2>&1
check "the rebase went through" "$(git -C "$R" rev-list --count main..feature)" "2"
pd main feature
check "A, clean, has its own date" "$(cdate feature~1)" "$T1"
check "B, resolved, has the date of the resolution" "$(cdate feature)" "$T6"
grep -q "its own change" "$R.out" && ok "the report says B's change is its own" || bad "the report names B's change"

# 4. an amend that changes a line is a change; a clean rebase after it keeps the amend's date
g switch -q -c solo main~1
at $T7; echo s > "$R/s.txt"; g add s.txt; g commit -q -m "S" -m "Change-Id: I$(printf 'c%.0s' {1..40})"
export GIT_COMMITTER_DATE="$T8 -0300"; echo s2 > "$R/s.txt"; g commit -q -a --amend --no-edit
at $T9; g rebase -q main solo
pd main solo
check "an amended commit, rebased clean, has the amend's date" "$(cdate solo)" "$T8"
check "and its author date is the first one" "$(adate solo)" "$T7"

# 5. a commit without a Change-Id is left as it is
g switch -q -c plain main
at $T10; echo p > "$R/p.txt"; g add p.txt; g commit -q -m "P, no trailer"
at $T11; g switch -q main; echo q > "$R/q.txt"; g add q.txt; g commit -q -m "M3"; g rebase -q main plain
tip=$(git -C "$R" rev-parse plain)
pd main plain
check "no Change-Id: the commit is not rewritten" "$(git -C "$R" rev-parse plain)" "$tip"
grep -q "no Change-Id" "$R.out" && ok "the report says why" || bad "the report says why"

# 6. a dry run moves no ref
g switch -q feature
at $T11; g rebase -q main feature >/dev/null 2>&1 || { printf 'list: x m b\n' > "$R/list.txt"; g add list.txt; GIT_EDITOR=true g rebase --continue >/dev/null 2>&1; }
tip=$(git -C "$R" rev-parse feature)
python3 "$TOOL" --dry-run --repo "$R" main feature >/dev/null 2>&1
check "a dry run moves no ref" "$(git -C "$R" rev-parse feature)" "$tip"

# 7. merge commits are refused
g switch -q -c merged main~1
at $T11; echo m > "$R/m.txt"; g add m.txt; g commit -q -m "X" -m "Change-Id: I$(printf 'd%.0s' {1..40})"
g merge -q --no-edit main >/dev/null 2>&1
if python3 "$TOOL" --repo "$R" main~1 merged >/dev/null 2>&1; then bad "a merge in the range is refused"; else ok "a merge in the range is refused"; fi

# 8. --rebased-by: before the sign-off of our commit, a paragraph of its own on another author's
#    commit without trailers; dates as before; a second run adds nothing
g switch -q -c rb main
at $T11; echo r > "$R/r.txt"; g add r.txt
g commit -q -F - <<'MSG'
[x] ours

intent

Change-Id: Ieeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
Signed-off-by: AO55 <AO55@reden-emu.dev>
MSG
echo o > "$R/o.txt"; g add o.txt
GIT_AUTHOR_NAME=Other GIT_AUTHOR_EMAIL=o@x g commit -q -m "[y] theirs"
RB="AO55 <AO55@reden-emu.dev>"
pd --rebased-by "$RB" main rb
check "ours: Rebased-by sits before the sign-off" "$(git -C "$R" log -1 --format=%B rb~1 | sed -n '5,7p')" \
    "Change-Id: Ieeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
Rebased-by: $RB
Signed-off-by: AO55 <AO55@reden-emu.dev>"
check "theirs: Rebased-by is a paragraph of its own" "$(git -C "$R" log -1 --format=%B rb)" "[y] theirs

Rebased-by: $RB"
check "the author of theirs is untouched" "$(git -C "$R" log -1 --format=%an rb)" "Other"
check "ours keeps its date" "$(cdate rb~1)" "$T11"
tip=$(git -C "$R" rev-parse rb)
pd --rebased-by "$RB" main rb
check "a second run adds nothing" "$(git -C "$R" rev-parse rb)" "$tip"

# 9. --from: someone else's branch rebased seamless. Each commit takes its original's committer and message; only
#    the one whose conflict was resolved gets Rebased-by; the tree stays; a second run changes nothing
g switch -q -c their main
export GIT_AUTHOR_NAME=Other GIT_AUTHOR_EMAIL=o@x GIT_COMMITTER_NAME=Kim GIT_COMMITTER_EMAIL=k@x
at $T1; echo t1 > "$R/t1.txt"; git -C "$R" add t1.txt; git -C "$R" -c commit.gpgsign=false commit -q -m "[t] clean one"
at $T2; printf 'list: x m b t\n' > "$R/list.txt"; git -C "$R" -c commit.gpgsign=false commit -q -am "[t] touches the list"
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
old=$(git -C "$R" rev-parse their)
g switch -q main
at $T3; printf 'list: x m b main\n' > "$R/list.txt"; g commit -q -am "M4"
g switch -q their
at $T9
g rebase -q main their >/dev/null 2>&1
printf 'list: x m b main t\n' > "$R/list.txt"; g add list.txt; GIT_EDITOR=true g rebase --continue >/dev/null 2>&1
check "the rebase made AO55 the committer" "$(git -C "$R" log -1 --format=%cn their)" "AO55"
tree=$(git -C "$R" rev-parse 'their^{tree}')
pd --from "$old" --rebased-by "$RB" main their
check "the clean one: its original's committer and date" "$(git -C "$R" log -1 --format='%cn %ce %ct' their~1)" "Kim k@x $T1"
check "the clean one: its message byte for byte, no trailer" "$(git -C "$R" log -1 --format=%B their~1)" "[t] clean one"
check "the resolved one: its original's committer and date" "$(git -C "$R" log -1 --format='%cn %ce %ct' their)" "Kim k@x $T2"
check "the resolved one: Rebased-by, a paragraph of its own" "$(git -C "$R" log -1 --format=%B their)" "[t] touches the list

Rebased-by: $RB"
check "the authors are untouched" "$(git -C "$R" log -2 --format='%an %at' their | tr '\n' ' ')" "Other $T2 Other $T1 "
check "the tree is the same" "$(git -C "$R" rev-parse 'their^{tree}')" "$tree"
check "the commits still sit on main" "$(git -C "$R" rev-parse their~2)" "$(git -C "$R" rev-parse main)"
tip=$(git -C "$R" rev-parse their)
pd --from "$old" --rebased-by "$RB" main their
check "a second run changes nothing" "$(git -C "$R" rev-parse their)" "$tip"
at $T10; echo n > "$R/n.txt"; g add n.txt; g commit -q -m "[t] new here"
if pd --from "$old" main their; then bad "a commit with no original stops it"; else ok "a commit with no original stops it"; fi

# 10. a stop of a rebase committed by hand (`git commit -F`, as a hook-valid message needs) writes the time of the
#     stop as the author date; the first version's comes back, and the committer date stays the resolution's
g switch -q -c stop main~1
at $T7; printf 'list: x m b s\n' > "$R/list.txt"; g commit -q -am "St" -m "Change-Id: I$(printf 'f%.0s' {1..40})"
at $T10
g rebase -q main stop >/dev/null 2>&1
printf 'list: x m b main s\n' > "$R/list.txt"; g add list.txt
git -C "$R" log -1 --format=%B stop > "$R.msg"; g commit -q -F "$R.msg"; GIT_EDITOR=true g rebase --continue >/dev/null 2>&1
check "the commit at the stop has the stop's author date" "$(adate stop)" "$T10"
pd main stop
check "the author date is the first version's again" "$(adate stop)" "$T7"
check "the committer date is the resolution's" "$(cdate stop)" "$T10"
tip=$(git -C "$R" rev-parse stop)
pd main stop
check "a second run changes nothing" "$(git -C "$R" rev-parse stop)" "$tip"

# 11. --from with copies: OLD merged a rebased copy of its own commits in again (the same author, author date and
#     subject, another committer date). A commit whose change is a copy's takes the oldest such copy; one whose change
#     is none of theirs takes the newest copy, and Rebased-by
g switch -q -c copies-base main
at $T1; printf 'p\nq\n' > "$R/k.txt"; g add k.txt; g commit -q -m "K0"
export GIT_AUTHOR_NAME=Other GIT_AUTHOR_EMAIL=o@x GIT_COMMITTER_NAME=Kim GIT_COMMITTER_EMAIL=k@x
git -C "$R" switch -q -c side1 copies-base
export GIT_AUTHOR_DATE="$T2 -0300" GIT_COMMITTER_DATE="$T2 -0300"
echo x > "$R/x.txt"; git -C "$R" add x.txt; git -C "$R" -c commit.gpgsign=false commit -q -m "[c] same change"
export GIT_AUTHOR_DATE="$T3 -0300" GIT_COMMITTER_DATE="$T3 -0300"
printf 'p z\nq\n' > "$R/k.txt"; git -C "$R" -c commit.gpgsign=false commit -q -am "[c] adapted later"
x1=$(git -C "$R" rev-parse side1~1) z1=$(git -C "$R" rev-parse side1)
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
g switch -q -c copies-main copies-base
at $T4; printf 'p\nq m\n' > "$R/k.txt"; g commit -q -am "K1"
export GIT_COMMITTER_NAME=Kim GIT_COMMITTER_EMAIL=k@x
git -C "$R" switch -q -c side2 copies-main
export GIT_COMMITTER_DATE="$T5 -0300"
git -C "$R" -c commit.gpgsign=false cherry-pick -x "$x1" >/dev/null
export GIT_AUTHOR_NAME=Other GIT_AUTHOR_EMAIL=o@x GIT_AUTHOR_DATE="$T3 -0300" GIT_COMMITTER_DATE="$T6 -0300"
printf 'p z2\nq m\n' > "$R/k.txt"; git -C "$R" -c commit.gpgsign=false commit -q -am "[c] adapted later" -m "copy 2"
x2=$(git -C "$R" rev-parse side2~1) z2=$(git -C "$R" rev-parse side2)
git -C "$R" switch -q side1
export GIT_COMMITTER_DATE="$T7 -0300"
git -C "$R" -c commit.gpgsign=false merge -q --no-edit -X theirs side2 >/dev/null 2>&1
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE
check "OLD holds two copies of each" "$(git -C "$R" rev-list --no-merges --count side1 --not copies-main)" "4"
g switch -q -c copies-new copies-main
at $T9; g cherry-pick "$x1" >/dev/null
printf 'p z3\nq m\n' > "$R/k.txt"; g add k.txt
GIT_AUTHOR_NAME=Other GIT_AUTHOR_EMAIL=o@x GIT_AUTHOR_DATE="$T3 -0300" g commit -q -m "[c] adapted later"
pd --from side1 --rebased-by "$RB" copies-main copies-new
check "the same change: the oldest copy's committer and date" "$(git -C "$R" log -1 --format='%cn %ct' copies-new~1)" \
    "Kim $T2"
check "the same change: the oldest copy's message, not the cherry-pick's" "$(git -C "$R" log -1 --format=%B copies-new~1)" \
    "[c] same change"
check "no copy's change: the newest copy's committer and date" "$(git -C "$R" log -1 --format='%cn %ct' copies-new)" \
    "Kim $T6"
check "no copy's change: the newest copy's message and Rebased-by" "$(git -C "$R" log -1 --format=%B copies-new)" \
    "[c] adapted later

copy 2

Rebased-by: $RB"
grep -q "the oldest of the copies" "$R.out" && grep -q "the newest of the copies" "$R.out" && ok "the report names the copies" ||
    bad "the report names the copies"

echo "$fails failure(s)"
[ $fails -eq 0 ]
