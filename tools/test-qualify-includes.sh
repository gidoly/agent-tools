#!/usr/bin/env bash
# Gate test of tools/qualify-includes.py on a throwaway checkout: an include beside its file, one up a folder, a tail of
# a path, a test's own header and a generated one left, line ends kept, --check, a second run changing nothing, a name
# of two files refused (nothing written), and the same name told apart by a build's ninja dependencies.
set -euo pipefail
tool=$(cd "$(dirname "$0")" && pwd)/qualify-includes.py
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() {
    echo "FAIL: $1" >&2
    exit 1
}
r=$work/repo
mkdir -p "$r/src/3ds/common" "$r/src/nx/runtime/platform" "$r/src/common/runtime" "$r/src/common/cpu" "$r/tests"
: >"$r/src/3ds/common/memory.h"
: >"$r/src/nx/runtime/platform/vpad.h"
: >"$r/src/common/runtime/interface.h"
: >"$r/tests/own.h"
printf '#include "memory.h"\n#include <memory.h>\n' >"$r/src/3ds/common/memory.c"
printf '#include "common/memory.h"\n#  include   "../3ds/common/memory.h"\n' >"$r/src/3ds/board.c"
printf '#include "../runtime/interface.h"\r\n#include "gui_themes.h"\r\n' >"$r/src/common/cpu/cpu.h"
printf '#include "runtime/platform/vpad.h"\n#include "own.h"\n#include "../src/3ds/board.c"\n' >"$r/tests/vpad.c"
mkdir -p "$r/tools/swipc"
printf '#include "common/memory.h"\n' >"$r/tools/swipc/swipc.c"

# --check: what would change, nothing written, exit 1
before=$(cat "$r/src/3ds/board.c")
set +e
python3 -I "$tool" --check "$r" >"$work/out" 2>"$work/err"
code=$?
set -e
[ $code = 1 ] || fail "--check exit $code, want 1"
[ "$(cat "$r/src/3ds/board.c")" = "$before" ] || fail "--check wrote"
grep -qx "src/3ds/board.c" "$work/out" || fail "--check does not list board.c"

python3 -I "$tool" "$r" >"$work/out" 2>"$work/err" || fail "the run failed: $(cat "$work/err")"
[ "$(cat "$r/src/3ds/common/memory.c")" = $'#include "3ds/common/memory.h"\n#include <memory.h>' ] ||
    fail "beside: $(cat "$r/src/3ds/common/memory.c")"
[ "$(cat "$r/src/3ds/board.c")" = $'#include "3ds/common/memory.h"\n#  include   "3ds/common/memory.h"' ] ||
    fail "tail and ../: $(cat "$r/src/3ds/board.c")"
[ "$(cat "$r/src/common/cpu/cpu.h")" = $'#include "common/runtime/interface.h"\r\n#include "gui_themes.h"\r' ] ||
    fail "CRLF or generated: $(od -c "$r/src/common/cpu/cpu.h" | head -3)"
[ "$(cat "$r/tests/vpad.c")" = $'#include "nx/runtime/platform/vpad.h"\n#include "own.h"\n#include "3ds/board.c"' ] ||
    fail "tests: $(cat "$r/tests/vpad.c")"
[ "$(cat "$r/tools/swipc/swipc.c")" = '#include "3ds/common/memory.h"' ] || fail "tools: $(cat "$r/tools/swipc/swipc.c")"
grep -q "5 files, 7 includes qualified, 2 left" "$work/err" || fail "summary: $(cat "$work/err")"

# a second run, and --check, change nothing
python3 -I "$tool" --check "$r" >"$work/out" 2>"$work/err" || fail "--check after the run: $(cat "$work/out")"
[ ! -s "$work/out" ] || fail "a second run would change $(cat "$work/out")"

# one name, two files of src/, none beside: refused, nothing written
mkdir -p "$r/src/gnuabi/network" "$r/src/nx/network" "$r/src/gnuabi/abi"
: >"$r/src/gnuabi/network/network.h"
: >"$r/src/nx/network/network.h"
printf '#include "network/network.h"\n#include "memory.h"\n' >"$r/src/gnuabi/abi/syscalls.c"
set +e
python3 -I "$tool" "$r" >"$work/out" 2>"$work/err"
code=$?
set -e
[ $code = 2 ] || fail "ambiguous: exit $code, want 2"
grep -q 'src/gnuabi/abi/syscalls.c:1: "network/network.h" is src/gnuabi/network/network.h, src/nx/network/network.h' \
    "$work/err" || fail "ambiguous not listed: $(cat "$work/err")"
grep -q '"memory.h"' "$r/src/gnuabi/abi/syscalls.c" || fail "an ambiguous run wrote"

# a build's dependencies tell them apart: the unit read gnuabi's
b=$work/build
mkdir -p "$b" "$work/bin"
cat >"$b/compile_commands.json" <<EOF
[{"directory": "$b", "file": "$r/src/gnuabi/abi/syscalls.c", "output": "obj/syscalls.c.o", "command": "cc"}]
EOF
cat >"$work/bin/ninja" <<EOF
#!/bin/sh
printf 'obj/syscalls.c.o: #deps 2, deps mtime 1 (VALID)\n    $r/src/gnuabi/network/network.h\n    ../repo/src/3ds/common/memory.h\n\n'
EOF
chmod +x "$work/bin/ninja"
PATH=$work/bin:$PATH python3 -I "$tool" --build "$b" "$r" >"$work/out" 2>"$work/err" ||
    fail "--build: $(cat "$work/err")"
[ "$(cat "$r/src/gnuabi/abi/syscalls.c")" = $'#include "gnuabi/network/network.h"\n#include "3ds/common/memory.h"' ] ||
    fail "--build picked: $(cat "$r/src/gnuabi/abi/syscalls.c")"
# compiled twice, one unit reading gnuabi's alone and one both: the one they all read
printf '#include "network/network.h"\n' >"$r/src/gnuabi/abi/syscalls.c"
cat >"$b/compile_commands.json" <<EOF
[{"directory": "$b", "file": "$r/src/gnuabi/abi/syscalls.c", "output": "obj/syscalls.c.o", "command": "cc"},
 {"directory": "$b", "file": "$r/src/gnuabi/abi/syscalls.c", "output": "obj/other.c.o", "command": "cc"}]
EOF
cat >"$work/bin/ninja" <<EOF
#!/bin/sh
printf 'obj/syscalls.c.o: #deps 1, deps mtime 1 (VALID)\n    $r/src/gnuabi/network/network.h\n\n'
printf 'obj/other.c.o: #deps 2, deps mtime 1 (VALID)\n    $r/src/gnuabi/network/network.h\n    $r/src/nx/network/network.h\n\n'
EOF
PATH=$work/bin:$PATH python3 -I "$tool" --build "$b" "$r" >"$work/out" 2>"$work/err" ||
    fail "two units: $(cat "$work/err")"
[ "$(cat "$r/src/gnuabi/abi/syscalls.c")" = '#include "gnuabi/network/network.h"' ] ||
    fail "two units picked: $(cat "$r/src/gnuabi/abi/syscalls.c")"
# a unit that read both, alone, is still refused
printf '#include "network/network.h"\n' >"$r/src/gnuabi/abi/syscalls.c"
cat >"$b/compile_commands.json" <<EOF
[{"directory": "$b", "file": "$r/src/gnuabi/abi/syscalls.c", "output": "obj/syscalls.c.o", "command": "cc"}]
EOF
cat >"$work/bin/ninja" <<EOF
#!/bin/sh
printf 'obj/syscalls.c.o: #deps 2, deps mtime 1 (VALID)\n    $r/src/gnuabi/network/network.h\n    $r/src/nx/network/network.h\n\n'
EOF
set +e
PATH=$work/bin:$PATH python3 -I "$tool" --build "$b" "$r" >"$work/out" 2>"$work/err"
code=$?
set -e
[ $code = 2 ] || fail "a unit reading both: exit $code, want 2"
echo "qualify-includes: all checks passed"
