#!/bin/bash
# test-fgx.sh: fgx.py's roles, categories, libc attribution, /proc split and folded output on a small made-up
# perf script text (no perf, no game), and its compile mode's phases, folded stacks, self and inclusive tables on
# another. Exit 0 when every check holds.
set -u
A=$(dirname "$(realpath "$0")")
D=$(mktemp -d)
trap '[ -n "${KEEP:-}" ] && echo "kept $D" || rm -r "$D"' EXIT
P=game-fg
mkdir -p "$D/map"
cat > "$D/map/symtab.tsv" <<'M'
0000000000001000	0000000000000100	main	nx/runtime/main.c
0000000000002000	0000000000000100	thread_main	nx/hle/kernel/thread.c
0000000000002100	0000000000000100	svc_wait	nx/hle/kernel/svc.c
0000000000003000	0000000000000200	gpu_thread	nx/gpu/gpu.c
0000000000004000	0000000000000100	tex_check	nx/gpu/vk/texture.c
0000000000004100	0000000000000100	tex_upload	nx/gpu/vk/texture.c
0000000000006000	0000000000000100	same_name	nx/gpu/vk/a.c
0000000000006100	0000000000000100	vk_fn	nx/gpu/vk/a.c
0000000000007000	0000000000000100	same_name	nx/hle/services/b.c
0000000000008000	0000000000000100	memcpy	-
M
cat > "$D/map/srcmap.tsv" <<'M'
gpu_thread	nx/gpu/gpu.c
main	nx/runtime/main.c
same_name	nx/gpu/vk/a.c,nx/hle/services/b.c
svc_wait	nx/hle/kernel/svc.c
tex_check	nx/gpu/vk/texture.c
tex_upload	nx/gpu/vk/texture.c
thread_main	nx/hle/kernel/thread.c
M
# the runtime is loaded at 0x555500000000: each frame's ip is inside its function there
cat > "$D/script.txt" <<S
$P 100/100 1.0: 1000 cycles:u:
	    555500001010 main ($D/$P)

$P 100/101 1.1: 4000 cycles:u:
	    7f0000001000 fn_71001000 ($D/${P}_code.so)
	    555500002010 thread_main ($D/$P)

$P 100/101 1.2: 1000 cycles:u:
	    555500002110 svc_wait ($D/$P)
	    7f0000001000 fn_71001000 ($D/${P}_code.so)
	    555500002010 thread_main ($D/$P)

$P 100/101 1.25: 2000 cycles:u:
	    7e0000000100 [unknown] (/memfd:snx-jit-code (deleted))
	    555500002010 thread_main ($D/$P)

$P 100/102 1.3: 3000 cycles:u:
	    555500004010 tex_check ($D/$P)
	    555500003010 gpu_thread ($D/$P)

$P 100/102 1.4: 2000 cycles:u:
	    7f1000004000 __memmove_avx_unaligned_erms (/usr/lib64/libc.so.6)
	    555500008010 memcpy ($D/$P)
	    555500004110 tex_upload ($D/$P)
	    555500004110 tex_check (inlined)
	    555500003010 gpu_thread ($D/$P)

$P 100/102 1.5: 5000 cycles:u:
	    7f2000005000 radv_CmdDraw (/usr/lib64/libvulkan_radeon.so)
	    555500003010 gpu_thread ($D/$P)

$P 100/102 1.6: 500 cycles:u:
	    555500006010 same_name ($D/$P)
	    555500003010 gpu_thread ($D/$P)

$P 100/102 1.7: 500 cycles:u:
	    555500003020 same_name (inlined)
	    555500003020 gpu_thread ($D/$P)

$P 100/102 1.8: 1000 cycles:u:
	    555500006110 same_name (inlined)
	    555500006110 vk_fn ($D/$P)
	    555500003010 gpu_thread ($D/$P)

S
printf '# 100.0\n100\t%s\t1.00\t0.10\n101\t%s\t2.00\t0.50\n102\t%s\t3.00\t1.00\n' $P $P $P > "$D/t0.txt"
printf '# 110.0\n100\t%s\t1.10\t0.10\n101\t%s\t3.00\t1.00\n102\t%s\t5.00\t2.00\n' $P $P $P > "$D/t1.txt"
python3 -I "$A/fgx.py" report $P "$D/map" "$D/script.txt" "$D/t0.txt" "$D/t1.txt" 600 "$D/out" > "$D/stdout" || {
    echo "FAIL fgx.py exited $?"; exit 1; }
fails=0
check() { # check DESCRIPTION COMMAND...: the command must succeed
    local what=$1; shift
    if "$@"; then echo "ok   $what"; else echo "FAIL $what"; fails=$((fails + 1)); fi
}
val() { awk -F'\t' -v k="$1" '$1==k{print $2}' "$D/out/split.tsv"; }
near() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a-b<0.001 && b-a<0.001)}'; }
# game thread 101: 1.0 user s split 4000:1000 game code : HLE kernel, 0.5 sys s kernel
check "game code gets 4/7 of the game thread's user second" near "$(val 'game code')" "$(awk 'BEGIN{print 4/7}')"
check "a JIT memfd leaf is game code (JIT)" near "$(val 'game code (JIT)')" "$(awk 'BEGIN{print 2/7}')"
check "a runtime leaf under game code is the runtime's (svc_wait: HLE kernel)" \
    near "$(val 'runtime: HLE kernel (threads, sync, svc)')" "$(awk 'BEGIN{print 1/7}')"
# gpu thread 102: 2.0 user s over 12000 cycles: tex_check 3000 + memmove under tex_upload 2000 + same_name out of
# line at a.c's address 500 + same_name inlined in vk_fn (a.c) 1000 = Vulkan renderer; same_name inlined in
# gpu_thread (gpu.c, neither of its files) is runtime: other
check "memmove under tex_upload, same_name at a.c's address and inlined in a.c count as the Vulkan renderer" \
    near "$(val 'runtime: Vulkan renderer')" "$(awk 'BEGIN{print 2.0*6500/12000}')"
check "a radv leaf counts as the Vulkan driver" near "$(val 'Vulkan driver')" "$(awk 'BEGIN{print 2.0*5000/12000}')"
check "an inlined name of two categories, in a third file, is runtime: other" near "$(val 'runtime: other')" \
    "$(awk 'BEGIN{print 2.0*500/12000}')"
check "main, by its address, is main.c's: runtime core" near "$(val 'runtime: runtime core')" 0.1
check "the load address is found" grep -q 'Runtime load address 0x555500000000' "$D/out/report.md"
check "top-runtime names same_name's file by its address" grep -q $'^same_name\tnx/gpu/vk/a.c\t' "$D/out/top-runtime.tsv"
check "kernel is the system seconds of /proc" near "$(val kernel)" 1.5
check "roles: main, game, gpu_thread" grep -q $'^101\t.*\tgame\t' "$D/out/roles.tsv"
check "the gpu thread's role is its entry" grep -q $'^102\t.*\tgpu_thread\t' "$D/out/roles.tsv"
check "folded stacks root at the role, outermost first" grep -qx 'gpu_thread;gpu_thread;tex_check;tex_upload;memcpy;__memmove_avx_unaligned_erms 2000' "$D/out/all.folded"
check "runtime.folded keeps only runtime leaves" bash -c "! grep -q radv_CmdDraw '$D/out/runtime.folded' && grep -q tex_check '$D/out/runtime.folded'"
check "top-runtime lists tex_check first with its file and category" grep -q $'^tex_check\tnx/gpu/vk/texture.c\truntime: Vulkan renderer\t' "$D/out/top-runtime.tsv"
check "palette colours a driver frame red" grep -qx 'radv_CmdDraw->rgb(220,60,60)' "$D/out/palette.map"
check "libc-callers names tex_upload, past the runtime's own memcpy" grep -q $'^__memmove_avx_unaligned_erms\ttex_upload\truntime: Vulkan renderer\t' "$D/out/libc-callers.tsv"
check "ms a present: 1.5 kernel s over 600 presents is 2.5 ms" grep -q $'^kernel\t1.500\t.*\t2.500$' "$D/out/split.tsv"
# a run through the runner's --game: the runtime's DSO is the runner (scarletnx), the game code the game's own
sed "s#($D/$P)#($D/scarletnx)#" "$D/script.txt" > "$D/game.txt"
python3 -I "$A/fgx.py" report "scarletnx=${P}_code.so" "$D/map" "$D/game.txt" "$D/t0.txt" "$D/t1.txt" 600 "$D/out-game" > /dev/null
gval() { awk -F'\t' -v k="$1" '$1==k{print $2}' "$D/out-game/split.tsv"; }
check "PROG=CODE: the game's code DSO named apart from the runner's, 4/7 of the game thread" near "$(gval 'game code')" "$(awk 'BEGIN{print 4/7}')"
check "PROG=CODE: the runner's frames are the runtime's (svc_wait: HLE kernel)" \
    near "$(gval 'runtime: HLE kernel (threads, sync, svc)')" "$(awk 'BEGIN{print 1/7}')"
check "PROG=CODE: a thread with the game's code in its stacks is a game thread" grep -q $'^101\t.*\tgame\t' "$D/out-game/roles.tsv"
# a runtime that names its threads (ScarletNX: "GPU renderer", "guest"): each row of roles.tsv has its own thread's name
sed "s#^$P 100/102 #GPU renderer 100/102 #" "$D/script.txt" > "$D/named.txt"
python3 -I "$A/fgx.py" report $P "$D/map" "$D/named.txt" "$D/t0.txt" "$D/t1.txt" 600 "$D/out-named" > /dev/null
check "roles.tsv: a named thread's row has its own name, and its role is that name" \
    grep -q $'^102\tGPU renderer\tGPU renderer\t' "$D/out-named/roles.tsv"
check "roles.tsv: the other threads' rows keep the process's name" grep -q $'^101\t'"$P"$'\tgame\t' "$D/out-named/roles.tsv"
# a function that LTO promoted has a ".llvm.N" suffix, a hash that changes from build to build: two builds must give
# it one name, so that a comparison of the two puts its samples in one row and one colour
mkdir -p "$D/map-lto"
sed 's#\ttex_check\t#\ttex_check.llvm.123456789\t#' "$D/map/symtab.tsv" > "$D/map-lto/symtab.tsv"
cp "$D/map/srcmap.tsv" "$D/map-lto/"
sed 's# tex_check (# tex_check.llvm.987654321 (#' "$D/script.txt" > "$D/lto.txt"
python3 -I "$A/fgx.py" report $P "$D/map-lto" "$D/lto.txt" "$D/t0.txt" "$D/t1.txt" 600 "$D/out-lto" > /dev/null
check "a .llvm.N suffix: the function keeps its name, file and category in top-runtime" \
    grep -q $'^tex_check\tnx/gpu/vk/texture.c\truntime: Vulkan renderer\t' "$D/out-lto/top-runtime.tsv"
check "a .llvm.N suffix: the folded stacks are those of the build with no suffix" cmp -s "$D/out/all.folded" "$D/out-lto/all.folded"
# perf record with no --call-graph: perf script pads the comm and puts the ip on the header line
printf ' %s 100/101 1.1:       4000 cycles:u:      7f0000001000 fn_71001000 (%s)\n' $P "$D/${P}_code.so" > "$D/nochain.txt"
python3 -I "$A/fgx.py" report $P "$D/map" "$D/nochain.txt" "$D/t0.txt" "$D/t1.txt" 600 "$D/out-nochain" 2> "$D/nochain.err"
rc=$?
check "a perf script with no call chains is refused, naming --call-graph" bash -c \
    "[ $rc -ne 0 ] && grep -q 'no call chains: record with --call-graph' '$D/nochain.err'"
# the threads as ScarletNX names them: the process's first thread keeps the process's name, 15 hex digits (the made-up
# title ID cut as the kernel cuts it), two guest threads, a guest thread the game named "main", and "GPU renderer"
H=0100aaaabbbb000
mkdir -p "$D/names"
cat > "$D/names/script.txt" <<S
$H 200/200 2.0: 1000 cycles:u:
	    555500001010 main ($D/$P)

guest 200/201 2.1: 4000 cycles:u:
	    7f0000001000 fn_71001000 ($D/${P}_code.so)
	    555500002010 thread_main ($D/$P)

guest 200/202 2.2: 4000 cycles:u:
	    7f0000001000 fn_71001000 ($D/${P}_code.so)
	    555500002010 thread_main ($D/$P)

main 200/203 2.3: 4000 cycles:u:
	    7f0000001000 fn_71001000 ($D/${P}_code.so)
	    555500002010 thread_main ($D/$P)

GPU renderer 200/204 2.4: 3000 cycles:u:
	    555500004010 tex_check ($D/$P)
	    555500003010 gpu_thread ($D/$P)

S
printf '# 100.0\n200\t%s\t1.00\t0.10\n201\tguest\t1\t0\n202\tguest\t1\t0\n203\tmain\t1\t0\n204\tGPU renderer\t1\t0\n205\t%s\t1\t0\n' $H $H > "$D/names/t0.txt"
printf '# 110.0\n200\t%s\t1.10\t0.10\n201\tguest\t2\t0\n202\tguest\t2\t0\n203\tmain\t2\t0\n204\tGPU renderer\t2\t0\n205\t%s\t1.5\t0\n' $H $H > "$D/names/t1.txt"
mkdir -p "$D/names/out"
python3 -I "$A/fgx.py" report $P "$D/map" "$D/names/script.txt" "$D/names/t0.txt" "$D/names/t1.txt" 600 "$D/names/out" \
    > "$D/names/out/stdout" 2>&1
check "names: the process's first thread is \"process\"" grep -q $'^200\tprocess\tprocess\t' "$D/names/out/roles.tsv"
check "names: a guest thread named main keeps \"main\", apart from the first thread" grep -q $'^203\tmain\tmain\t' "$D/names/out/roles.tsv"
check "names: guest threads with game code are \"game\", GPU renderer keeps its name" bash -c \
    "grep -q \$'^201\tguest\tgame\t' '$D/names/out/roles.tsv' && grep -q \$'^204\tGPU renderer\tGPU renderer\t' '$D/names/out/roles.tsv'"
check "names: no output of the report holds the 15 hex digits (a thread with no samples included)" \
    bash -c "! grep -rqi '$H' '$D/names/out'"
# no /proc files (- for both): the split is of the samples' user cycles, and the report says so
python3 -I "$A/fgx.py" report $P "$D/map" "$D/script.txt" - - 600 "$D/out-noproc" > "$D/noproc.out" 2>&1; rc=$?
nval() { awk -F'\t' -v k="$1" '$1==k{print $2}' "$D/out-noproc/split.tsv"; }
check "no /proc files: exit 0, and the report says the split is of the samples alone" bash -c \
    "[ $rc = 0 ] && grep -q 'No /proc files (TASKS_START and TASKS_END are -): the split is of the samples alone' '$D/out-noproc/report.md'"
check "no /proc files: the roles in G user cycles, no sys seconds, and no kernel row" bash -c \
    "grep -q '| role | threads | user G cycles | sys s |' '$D/out-noproc/report.md' && ! grep -q '^kernel' '$D/out-noproc/split.tsv'"
check "no /proc files: the Vulkan renderer's share is its cycles over all (6500 of 20000)" \
    grep -q $'^runtime: Vulkan renderer\t0.000\t0.3250\t' "$D/out-noproc/split.tsv"
python3 -I "$A/fgx.py" report $P "$D/map" "$D/script.txt" - "$D/t1.txt" 600 "$D/out-half" > "$D/half.out" 2>&1; rc=$?
check "one /proc file and - is refused" bash -c "[ $rc != 0 ] && grep -q 'or - for both' '$D/half.out'"
python3 -I - "$A" "$D/script.txt" > "$D/times" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import fgx
print(" ".join(f"{s.time:g}" for s in fgx.parse(sys.argv[2])))
PY
check "parse keeps each sample's time" grep -qx '1 1.1 1.2 1.25 1.3 1.4.*' "$D/times"

# compile mode: one sample per phase, a cut stack, a run of unnamed LLVM frames, an unnamed leaf
C=cc-prof
L=/usr/lib/llvm/22/lib64/libLLVM.so.22.1
cat > "$D/compile.txt" <<S
$C 200/200 2.0: 4000 cycles:u:
	    7f0000000100 [unknown] ($L)
	    7f0000000200 llvm::SelectionDAGISel::runOnMachineFunction(llvm::MachineFunction&) ($L)
	    7f0000000300 [unknown] ($L)
	    7f0000000400 LLVMTargetMachineEmitToMemoryBuffer ($L)
	    555500001100 compile_unit ($D/$C)
	    555500001000 main ($D/$C)

$C 200/200 2.1: 2000 cycles:u:
	    7f0000000500 llvm::InstCombinerImpl::run() ($L)
	    7f0000000600 [unknown] ($L)
	    7f0000000700 [unknown] ($L)
	    7f0000000800 LLVMRunPassesOnFunction ($L)
	    555500001200 __wrap_LLVMRunPassesOnFunction ($D/$C)
	    555500001300 ir_clean_function ($D/$C)
	    555500001400 __wrap_ir_clean_function ($D/$C)
	    555500001500 snx_ir_emit ($D/$C)
	    555500001100 compile_unit ($D/$C)
	    555500001000 main ($D/$C)

$C 200/200 2.2: 1000 cycles:u:
	    555500001600 emit_add ($D/$C)
	    555500001500 snx_ir_emit ($D/$C)
	    555500001100 compile_unit ($D/$C)

$C 200/200 2.3: 1000 cycles:u:
	    7f0000000900 llvm::RAGreedy::selectOrSplit(llvm::LiveInterval const&) ($L)
	    7f0000000a00 [unknown] ($L)

$C 200/200 2.4: 1000 cycles:u:
	    7f1000000100 cfree (/usr/lib64/libc.so.6)
	    7f0000000b00 llvm::LLVMContextImpl::~LLVMContextImpl() ($L)
	    7f0000000c00 LLVMContextDispose ($L)
	    555500001700 snx_ir_free ($D/$C)
	    555500001100 compile_unit ($D/$C)

$C 200/200 2.5: 1000 cycles:u:
	    7f0000000d00 llvm::X86TargetMachine::X86TargetMachine() ($L)
	    7f0000000e00 LLVMCreateTargetMachine ($L)
	    555500001800 new_ir ($D/$C)
	    555500001100 compile_unit ($D/$C)

$C 200/200 2.6: 1000 cycles:u:
	    7f0000000f00 llvm::GVNPass::run() ($L)
	    7f0000001000 [unknown] ($L)
	    555500001900 __wrap_LLVMRunPasses ($D/$C)

S
python3 -I "$A/fgx.py" compile "$D/compile.txt" "$D/cc" > "$D/cc.stdout" || { echo "FAIL fgx.py compile exited $?"; exit 1; }
share() { awk -F'\t' -v k="$1" '$1==k{print $3}' "$D/cc/phases.tsv"; }
check "compile: codegen is 4000 of 11000 cycles" near "$(share codegen)" "$(awk 'BEGIN{print 4/11}')"
check "compile: ir_clean_function inside snx_ir_emit is lift: clean" near "$(share 'lift: clean')" "$(awk 'BEGIN{print 2/11}')"
check "compile: snx_ir_emit alone is lift: emit" near "$(share 'lift: emit')" "$(awk 'BEGIN{print 1/11}')"
check "compile: LLVMContextDispose under snx_ir_free is setup: free" near "$(share 'setup: free')" "$(awk 'BEGIN{print 1/11}')"
check "compile: new_ir is setup: new" near "$(share 'setup: new')" "$(awk 'BEGIN{print 1/11}')"
check "compile: a stack cut before any phase frame is (no phase)" near "$(share '(no phase)')" "$(awk 'BEGIN{print 1/11}')"
check "compile: folded roots at the phase, from its frame down, a run of unnamed frames as one" \
    grep -qx 'lift: clean;LLVMRunPassesOnFunction;\[libLLVM.so.22.1\];llvm::InstCombinerImpl::run 2000' "$D/cc/compile.folded"
check "compile: a cut stack keeps all it has under (no phase)" \
    grep -qx '(no phase);\[libLLVM.so.22.1\];llvm::RAGreedy::selectOrSplit 1000' "$D/cc/compile.folded"
check "compile: an unnamed leaf counts in its nearest named caller, its library named" \
    grep -q $'^llvm::SelectionDAGISel::runOnMachineFunction\tlibLLVM.so.22.1\t4000\t0.36364\tcodegen$' "$D/cc/self.tsv"
check "compile: a named leaf counts as itself" grep -q $'^emit_add\t-\t1000\t' "$D/cc/self.tsv"
check "compile: inclusive by phase, the phase frame included" \
    grep -q $'^lift: clean\tLLVMRunPassesOnFunction\t2000\t0.18182\t1.00000$' "$D/cc/inclusive.tsv"
check "compile: frames above the phase frame are not counted" bash -c "! grep -q $'\tcompile_unit\t' '$D/cc/inclusive.tsv'"
check "compile: palette colours LLVM, an unnamed LLVM frame, our code and a phase root" bash -c \
    "grep -qxF 'llvm::InstCombinerImpl::run->rgb(240,170,80)' '$D/cc/palette.map' && grep -qxF '[libLLVM.so.22.1]->rgb(250,210,150)' '$D/cc/palette.map' && grep -qxF 'emit_add->rgb(80,140,210)' '$D/cc/palette.map' && grep -qxF 'codegen->rgb(230,140,60)' '$D/cc/palette.map'"
# only the codegen sample's leaf is unnamed (the cut ones' unnamed frames are callers): 4000 of 11000
check "compile: the report says the unnamed-leaf share" grep -q '^7 samples, 0.000 G user cycles; 36.4% of them with an unnamed leaf' "$D/cc/report.md"
check "compile: a stack cut at a --wrap interposer takes the wrapped function's phase" \
    grep -qx 'opt;__wrap_LLVMRunPasses;\[libLLVM.so.22.1\];llvm::GVNPass::run 1000' "$D/cc/compile.folded"
[ $fails -eq 0 ] && echo "all checks pass" || { echo "$fails checks fail"; exit 1; }
