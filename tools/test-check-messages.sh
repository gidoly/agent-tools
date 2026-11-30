#!/bin/sh
# Gate test of tools/check-messages.py: a fake tree with one message of each kind, read from disk and from a commit.
# Offline, under a second.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
tool="$here/check-messages.py"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src/a" "$work/po"
cat >"$work/src/a/m.c" <<'EOF'
/* a comment: WARN("left as it was\n") is no message */
static void f(const char* path, int n) {
    WARN("settings: %s=%d is not a number: left as it was\n", path, n);
    WARN_LIMIT(4, "gpu: a copy of %u lines is ignored\n", n);
    LOG("vulkan: %s: kept, Save keeps it\n", path);
    snx_error("Cannot read prod.keys");
    snx_error("Cannot read %s: %s", path, "why");
    fprintf(stderr, "scarletnx: a message "
                    "in two pieces of %s\n", path);
    snprintf(error, size, "cannot start a compile thread");
    LOG("blocks=%" PRIu64 " in %s\n", n, path);
}
EOF
cat >"$work/po/x.pot" <<'EOF'
msgid "ESC: as it was"
msgstr ""
EOF
fail() { echo "FAIL: $*" >&2; exit 1; }
status=0
out=$(python3 "$tool" "$work") || status=$?
[ "$status" = 1 ] || fail "a vague message should exit 1, got $status"
printf '%s\n' "$out" | grep -qP '^vague\tsrc/a/m.c:3\tWARN\t' || fail "WARN's left as it was at line 3: $out"
printf '%s\n' "$out" | grep -qP '^vague\tsrc/a/m.c:4\tWARN_LIMIT\t' || fail "WARN_LIMIT's ignored at line 4: $out"
printf '%s\n' "$out" | grep -qP '^vague\tpo/x.pot:1\tmsgid\tESC: as it was$' || fail "the pot's msgid: $out"
printf '%s\n' "$out" | grep -qP 'm.c:5\t' && fail "keeps (where a thing goes) is not vague: $out"
printf '%s\n' "$out" | grep -qP 'm.c:1\t' && fail "a comment was read as a message: $out"
printf '%s\n' "$out" | grep -qP '^no-subject\tsrc/a/m.c:6\tsnx_error\tCannot read prod.keys$' || fail "no-subject: $out"
printf '%s\n' "$out" | grep -qP 'm.c:7\t' && fail "a message with a conversion has a subject: $out"
printf '%s\n' "$out" | grep -qP '^no-subject\tsrc/a/m.c:10\tsnprintf\(error\)\t' || fail "the error buffer: $out"
all=$(python3 "$tool" --all "$work")
printf '%s\n' "$all" | grep -qP '\tfprintf\tscarletnx: a message in two pieces of %s\\n$' || fail "joined literals: $all"
printf '%s\n' "$all" | grep -qP '\tLOG\tblocks=%%PRIu64 in %s\\n$' || fail "a PRIu64 between literals: $all"
[ "$(printf "%s\n" "$all" | wc -l)" = 9 ] || fail "9 messages, got: $all"
# a commit read without checking it out, and a tree with nothing vague exits 0
git -C "$work" init -q && git -C "$work" add -A &&
    git -C "$work" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm t
sed -i 's/left as it was/it keeps 3/; s/is ignored/is over 64 MiB: nothing is written/' "$work/src/a/m.c"
rm "$work/po/x.pot"
status=0
python3 "$tool" --rev HEAD "$work" | grep -qP '^vague\tsrc/a/m.c:3\t' || fail "--rev read the commit, not the disk"
python3 "$tool" --rule vague "$work" >/dev/null || status=$?
[ "$status" = 0 ] || fail "nothing vague should exit 0, got $status"
echo "PASS check-messages.py"
