#!/bin/sh
# Gate test of tools/check-silent.py: a fake tree with one place of each kind and the ones beside them that say so,
# then the exceptions file. Offline, under a second. Its work folder is under XDG_RUNTIME_DIR (or ~/.cache), not /tmp.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
tool="$here/check-silent.py"
work=$(mktemp -d -p "${XDG_RUNTIME_DIR:-$HOME/.cache}" check-silent.XXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src/nx/gpu" "$work/src/common/settings"
cat >"$work/src/nx/gpu/m.c" <<'EOF'
/* a comment: gmem_read(a, b, 4); is no call */
static u32 word(u64 a) {
    u8 b[4] = {0};
    gmem_read(a, b, 4);
    return ld32(b);
}
static u32 word_said(u64 a) {
    u8 b[4] = {0};
    if (gmem_read(a, b, 4) < 0) LOG("gpu: no memory at %llx: it reads as 0\n", a);
    return ld32(b);
}
static int factor(u32 v) {
    switch (v) {
        case 1: return 2;
        default: return 1;
    }
}
static const char* name(u32 v) {
    switch (v) {
        case 1: return "one";
        default: return "?";
    }
}
static int checked(u32 v) {
    switch (v) {
        case 1: return 2;
        default:
            LOG("gpu: factor %u is none of 1: drawn as 1\n", v);
            return 1;
    }
}
static int refused(u32 v) {
    switch (v) {
        case 1: return 2;
        default: return SNX_RC_INVALID;
    }
}
static void text(void) { LOG("a default: break; in a message\n"); }
EOF
cat >"$work/src/common/settings/s.c" <<'EOF'
static void take(Settings* s, int v) {
    if (v > 16) v = 16;
    s->scale = v;
}
static void take_said(Settings* s, int v) {
    if (v > 16) {
        WARN("settings: scale=%d is over 16: it keeps 16\n", v);
        v = 16;
    }
    s->scale = v;
}
static void saved(FILE* f, const Settings* s) {
    fwrite(s, sizeof *s, 1, f);
    if (fwrite(s, sizeof *s, 1, f) != 1) WARN("settings: not written\n");
}
EOF
fail() { echo "FAIL: $*" >&2; exit 1; }
empty="$work/none.except"
: >"$empty"
out=$(python3 "$tool" --except "$empty" "$work")
printf '%s\n' "$out" | grep -qP '^dropped-result\tsrc/nx/gpu/m.c:4\tword\tgmem_read\(a, b, 4\);  \[an unmapped page reads as zeros\]$' ||
    fail "the read whose answer is dropped, line 4: $out"
printf '%s\n' "$out" | grep -qP 'm.c:9\t' && fail "a read whose answer is tested is no finding: $out"
printf '%s\n' "$out" | grep -qP 'm.c:1\t' && fail "a comment was read as a call: $out"
printf '%s\n' "$out" | grep -qP '^quiet-default\tsrc/nx/gpu/m.c:15\tfactor\tswitch \(v\) default: return 1$' || fail "the quiet default: $out"
printf '%s\n' "$out" | grep -qP '\t(name|checked|refused|text)\t' &&
    fail "a default that names, says or refuses is no finding, nor is a message's text: $out"
printf '%s\n' "$out" | grep -qP '^quiet-clamp\tsrc/common/settings/s.c:2\ttake\tif \(v > 16\) v = 16;$' || fail "the quiet clamp: $out"
printf '%s\n' "$out" | grep -qP '\ttake_said\t' && fail "a clamp that says so is no finding: $out"
printf '%s\n' "$out" | grep -qP '^dropped-result\tsrc/common/settings/s.c:13\tsaved\tfwrite' || fail "the dropped fwrite: $out"
[ "$(printf '%s\n' "$out" | wc -l)" = 4 ] || fail "4 findings, got: $out"
# the count by area, and --strict
count=$(python3 "$tool" --except "$empty" --count "$work")
printf '%s\n' "$count" | grep -qP '^nx/gpu\t1\t1\t0\t2$' || fail "nx/gpu's row: $count"
printf '%s\n' "$count" | grep -qP '^all\t2\t1\t1\t4$' || fail "the total: $count"
status=0
python3 "$tool" --except "$empty" --strict "$work" >/dev/null || status=$?
[ "$status" = 1 ] || fail "--strict with findings left should exit 1, got $status"
# an exception takes its function's findings out, one for the whole file too, and a stale line is said
printf 'quiet-default\tsrc/nx/gpu/m.c\tfactor\t1 is the factor of every value the format leaves free\ndropped-result\tsrc/common/settings/s.c\t*\tthe test keeps it\nquiet-clamp\tsrc/nx/gpu/m.c\tgone\tnothing there\n' >"$work/some.except"
out=$(python3 "$tool" --except "$work/some.except" "$work" 2>"$work/stderr")
printf '%s\n' "$out" | grep -qP '\tfactor\t|\tsaved\t' && fail "excepted findings are still listed: $out"
[ "$(printf '%s\n' "$out" | wc -l)" = 2 ] || fail "2 findings left, got: $out"
grep -q 'some.except:3: no quiet-clamp finding in src/nx/gpu/m.c, gone, any more' "$work/stderr" || fail "the stale line: $(cat "$work/stderr")"
python3 "$tool" --except "$work/some.except" --all "$work" 2>/dev/null | grep -qP '^excepted\tsrc/nx/gpu/m.c:15\tfactor\t' ||
    fail "--all marks the excepted"
printf 'quiet-default\tsrc/nx/gpu/m.c\tfactor\n' >"$work/bad.except"
status=0
python3 "$tool" --except "$work/bad.except" "$work" >/dev/null 2>"$work/stderr" || status=$?
[ "$status" != 0 ] && grep -q 'bad.except:1: 3 fields' "$work/stderr" || fail "a line of 3 fields is refused with its place"
# a commit read without checking it out
git -C "$work" init -q && git -C "$work" add -A &&
    git -C "$work" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm t
sed -i 's/    gmem_read(a, b, 4);/    if (gmem_read(a, b, 4) < 0) return 0;/' "$work/src/nx/gpu/m.c"
python3 "$tool" --except "$empty" --rev HEAD --rule dropped-result --area nx/gpu "$work" | grep -qP 'm.c:4\tword\t' ||
    fail "--rev read the commit, not the disk"
python3 "$tool" --except "$empty" --rule dropped-result --area nx/gpu "$work" | grep -q . && fail "the disk has no dropped read left"
echo "PASS check-silent.py"
