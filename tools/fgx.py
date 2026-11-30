#!/usr/bin/env python3
"""fgx.py: where a recompiled game's CPU time goes, from `perf script -F comm,pid,tid,time,period,event,ip,sym,dso`.

  fgx.py srcmap BINARY SRC MAPDIR
      MAPDIR/symtab.tsv: address, size, name and source file of every function of BINARY (`llvm-nm -S -l`);
      MAPDIR/srcmap.tsv: name -> source files, those and the inlined ones' definitions in SRC/src (a function
      defined at column 0)
  fgx.py report PROG[=CODE] MAPDIR TEXT TASKS_START TASKS_END PRESENTS OUTDIR
      TASKS_START and TASKS_END are taskstat.py's /proc reads before and after the window, or - for both: then the
      split is of the samples' user cycles alone (G cycles, M cycles a present), with no kernel time
      PROG is the runtime's basename as perf names its DSO (the copy's program), its game code PROG_code.so, or CODE
      when given (a run through the runner's --game: the runtime is the runner, the code the game's). Writes
      OUTDIR/roles.tsv, all.folded, runtime.folded, palette.map (flamegraph.pl --cp colours by category),
      split.tsv, top-runtime.tsv, libc-callers.tsv and report.md
  fgx.py compile TEXT OUTDIR
      Where an LLVM compile's time goes (the runtime JIT's compile threads, or a harness that calls the same
      functions): every sample by its phase, the innermost frame of COMPILE_PHASES in its stack (snx_ir_new_jit is
      setup, snx_ir_emit lift, ir_clean_function or LLVMRunPassesOnFunction lift's clean, snx_ir_module_optimize or
      LLVMRunPasses opt, LLVMTargetMachineEmitToMemoryBuffer codegen, snx_ir_free and the disposes free; a
      __wrap_NAME frame, a -Wl,--wrap interposer, counts as NAME); a sample whose stack reaches none is "(no phase)". Writes OUTDIR/compile.folded (rooted at the phase, from its frame
      down; a run of unnamed frames of one library is one frame), palette.map (phase roots, our code, LLVM, LLVM with
      no symbol, system libraries), phases.tsv, self.tsv (an unnamed leaf counted in its nearest named caller, the
      leaf's library named), inclusive.tsv (each function once a sample, by phase) and report.md

Categories. A sample's category is its leaf's; a leaf in a system library (libc, libm, libstdc++, ld.so, SDL, X11,
xcb) takes the category of the first frame out of them (memcpy called by the texture upload counts as the Vulkan
renderer), and keeps "system library" only when no frame out of them is known; so do the runtime's own memcpy and
the like (PASS) and the code linked into it with no source under src/ (SDL, xxHash). Code the JIT made (a memfd
mapping) is "game code (JIT)". The runtime's frames go by the source
file of their function (CATS, first match wins): an out-of-line frame by its address (the runtime's load address is
the one every uniquely named function's samples agree on), so two static functions of one name in two files are told
apart; an inlined frame by its name (srcmap.tsv), or, when several files define it, by the one its container is in,
else "runtime: other" when those files are of two categories. Kernel time is not sampled (perf_event_paranoid=2: user mode only),
so CPU seconds come from /proc (taskstat.py before and after the window): a role's user seconds are split by its
cycle shares, its system seconds are the kernel's. Thread roles are fg.py's: the entry function in the runtime the
thread's stacks reach, "game" for a thread with game code in its stacks, "main" for the process's first thread, and a
thread a library named (Mesa's) keeps its name."""
import bisect
import collections
import os
import re
import subprocess
import sys

HEAD = re.compile(r"^(\S.*?)\s+(\d+)(?:/(\d+))?\s+(?:\[\d+\]\s+)?([\d.]+):\s+(\d+)\s+(\S+):\s*$")
# perf script of a record with no -g or --call-graph: the comm padded, the ip and symbol on the header line
NO_CHAIN = re.compile(r"^\s*\S.*?\s+\d+(?:/\d+)?\s+(?:\[\d+\]\s+)?[\d.]+:\s+\d+\s+\S+:\s+[0-9a-f]+\s")
FRAME = re.compile(r"^\s+([0-9a-f]+)\s+(.*?)\s+\((.*)\)\s*$")
ENTRIES = ("main", "gpu_thread", "rec_thread", "release_thread", "pipe_worker", "pf_load_thread", "audio_clock",
           "worker", "ww_scanner", "thread_resume_main", "thread_main", "kicker", "display_thread",
           "power_watch_thread", "pf_check_worker", "pf_unit_worker", "trap_thread", "trap_signal_thread")
# (path prefix under src/, category), first match wins
CATS = (
    ("nx/gpu/shader/", "runtime: shader translator"),
    ("nx/gpu/vk/", "runtime: Vulkan renderer"),
    ("nx/gpu/nvn/", "runtime: GPU front end (NVN)"),
    ("nx/gpu/video/", "runtime: video decode"),
    ("nx/gpu/", "runtime: GPU front end (methods, state, textures)"),
    ("nx/hle/services/audio", "runtime: audio (HLE)"),
    ("nx/hle/kernel/", "runtime: HLE kernel (threads, sync, svc)"),
    ("nx/hle/svc/", "runtime: HLE kernel (threads, sync, svc)"),
    ("nx/hle/", "runtime: HLE services"),
    ("nx/memory/", "runtime: guest memory, write tracking"),
    ("common/memory/", "runtime: guest memory, write tracking"),
    ("common/cpu/", "runtime: CPU runtime (block dispatch, JIT, helpers)"),
    ("nx/runtime/arm.", "runtime: CPU runtime (block dispatch, JIT, helpers)"),
    ("nx/runtime/rtapi.", "runtime: CPU runtime (block dispatch, JIT, helpers)"),
    ("nx/runtime/guest_jit.", "runtime: CPU runtime (block dispatch, JIT, helpers)"),
    ("nx/runtime/nce/", "runtime: CPU runtime (block dispatch, JIT, helpers)"),
    ("nx/runtime/platform/", "runtime: platform (window, input, threads)"),
    ("nx/runtime/", "runtime: runtime core"),
    ("common/", "runtime: common"),
    ("", "runtime: other"),
)
DRIVER = re.compile(r"^(libvulkan_radeon\.so|libvulkan\.so|libVkLayer|libdrm|libLLVM|libgallium|libvulkan_)")
SYSLIB = re.compile(r"^(libc\.so|libm\.so|libstdc\+\+|libgcc_s|ld-linux|libSDL3|libX11|libxcb|libXext|libpthread|"
                    r"libz\.so|libzstd|liblzma|libudev|libdbus|libjemalloc|libmimalloc)")
# the runtime's own copies of the C library's functions, and code with no source under src/ (SDL, xxHash, OpenSSL
# linked in), count as their caller's, as a system library does
PASS = {"memcpy", "memmove", "memset", "memcmp", "strlen", "strcmp", "strncmp", "bcmp"}
LLVM_SUFFIX = re.compile(r"\.llvm\.\d+$")
JIT = re.compile(r"^memfd:snx-jit")  # the game's blocks the JIT compiled at run time
COLORS = {  # flamegraph.pl palette.map colours by category
    "game code": "rgb(70,130,180)",
    "game code (JIT)": "rgb(40,90,160)",
    "game (unsymbolized)": "rgb(120,160,200)",
    "Vulkan driver": "rgb(220,60,60)",
    "system library": "rgb(160,160,160)",
    "kernel": "rgb(255,200,0)",
    "runtime: shader translator": "rgb(150,90,200)",
    "runtime: Vulkan renderer": "rgb(240,140,40)",
    "runtime: GPU front end (NVN)": "rgb(250,180,90)",
    "runtime: GPU front end (methods, state, textures)": "rgb(230,170,60)",
    "runtime: video decode": "rgb(200,120,160)",
    "runtime: audio (HLE)": "rgb(90,180,120)",
    "runtime: HLE kernel (threads, sync, svc)": "rgb(60,170,90)",
    "runtime: HLE services": "rgb(110,200,110)",
    "runtime: guest memory, write tracking": "rgb(200,90,90)",
    "runtime: CPU runtime (block dispatch, JIT, helpers)": "rgb(90,140,230)",
    "runtime: platform (window, input, threads)": "rgb(180,180,90)",
    "runtime: runtime core": "rgb(170,200,80)",
    "runtime: common": "rgb(150,190,150)",
    "runtime: other": "rgb(190,190,140)",
    "role": "rgb(230,230,230)",
}
TOP = 10


def lines(path):
    if path.endswith(".zst"):
        p = subprocess.Popen(["zstdcat", path], stdout=subprocess.PIPE, text=True, errors="replace")
        yield from p.stdout
        if p.wait():
            sys.exit(f"fgx.py: zstdcat {path} failed")
    else:
        with open(path, errors="replace") as f:
            yield from f


class Sample:
    __slots__ = ("comm", "pid", "tid", "time", "period", "frames")

    def __init__(self, comm, pid, tid, period, time=0.0):
        self.comm, self.pid, self.tid, self.period, self.frames, self.time = comm, pid, tid, period, [], time


def parse(path):
    """Samples, their frames (sym, dso basename) leaf first; an inlined frame's dso is its container's."""
    cur = None
    for line in lines(path):
        if not line.strip():
            if cur:
                yield fix(cur)
            cur = None
            continue
        if not line[0].isspace():
            m = HEAD.match(line)
            if not m:
                sys.exit(f"fgx.py: unknown sample header: {line!r}")
            if cur:
                yield fix(cur)
            pid, tid = (int(m.group(2)), int(m.group(3))) if m.group(3) else (None, int(m.group(2)))
            cur = Sample(m.group(1), pid, tid, int(m.group(5)), float(m.group(4)))
            continue
        f = FRAME.match(line)
        if not (f and cur):
            if NO_CHAIN.match(line):
                sys.exit(f"fgx.py: {path}: a sample with its ip on the header line, so perf recorded no call chains: "
                         f"record with --call-graph dwarf (or fp): {line!r}")
            sys.exit(f"fgx.py: unknown line in a sample: {line!r}")
        dso = f.group(3)
        if dso == "[unknown]" and len(f.group(1)) == 16 and f.group(1).startswith("ffff"):
            dso = "[kernel]"
        sym = plain(re.sub(r"\+0x[0-9a-f]+$", "", f.group(2)))
        cur.frames.append((sym, dso if dso in ("inlined",) or dso.startswith("[") else os.path.basename(dso),
                           int(f.group(1), 16)))
    if cur:
        yield fix(cur)


def fix(s):
    """Frames as (sym, dso, ip, inlined): an inlined frame takes the DSO and ip of the next frame out that is not."""
    out, pending = [], []
    for sym, dso, ip in s.frames:
        if dso == "inlined":
            pending.append(sym)
            continue
        out += [(p, dso, ip, True) for p in pending] + [(sym, dso, ip, False)]
        pending = []
    s.frames = out + [(p, "[unknown]", 0, True) for p in pending]
    return s


def load_srcmap(path):
    m = {}
    with open(path) as f:
        for line in f:
            name, files = line.rstrip("\n").split("\t")
            m[name] = files.split(",")
    return m


def plain(name):
    """a function's name with no ".llvm.N" suffix: LLVM gives a static function that LTO or ThinLTO promotes a hash of
    its module, which changes from build to build, so one function in two builds would have two names"""
    return LLVM_SUFFIX.sub("", name)


def load_symtab(path):
    out = []
    with open(path) as f:
        for line in f:
            a, n, name, fl = line.rstrip("\n").split("\t")
            out.append((int(a, 16), int(n, 16), plain(name), fl))
    out.sort()
    return out


def src_category(files):
    cats = {next(c for p, c in CATS if fl.startswith(p)) for fl in files}
    return cats.pop() if len(cats) == 1 else "runtime: other"


class Classifier:
    def __init__(self, prog, srcmap, symtab, code=None):
        self.prog, self.code, self.srcmap, self.cache = prog, code or prog + "_code.so", srcmap, {}
        self.symtab, self.addrs, self.base = symtab, [e[0] for e in symtab], None
        self.unique = {}
        names = collections.Counter(e[2] for e in symtab)
        for a, n, name, fl in symtab:
            if names[name] == 1 and n:
                self.unique[name] = (a, n)

    def find_base(self, samples):
        """The runtime's load address: the one every out-of-line frame of a uniquely named function agrees on."""
        lo, hi = None, None
        for s in samples:
            for sym, dso, ip, inl in s.frames:
                if dso != self.prog or inl or sym not in self.unique:
                    continue
                a, n = self.unique[sym]
                lo = ip - a - n + 1 if lo is None else max(lo, ip - a - n + 1)
                hi = ip - a if hi is None else min(hi, ip - a)
        if lo is None:
            return None
        if lo > hi:
            sys.exit(f"fgx.py: the runtime's frames agree on no load address ({lo:#x} > {hi:#x})")
        base = hi & ~0xFFF
        if base < lo:
            sys.exit(f"fgx.py: no page-aligned load address in [{lo:#x}, {hi:#x}]")
        self.base = base
        return base

    def where(self, sym, ip, inl):
        """(name, source file) of a runtime frame: by address when it is out of line and its symbol is the one perf
        named, else by name ("?" for a name two files define)."""
        if not inl and self.base is not None:
            i = bisect.bisect_right(self.addrs, ip - self.base) - 1
            if i >= 0:
                a, n, name, fl = self.symtab[i]
                if name == sym.split("(")[0] and ip - self.base < a + max(n, 1):
                    return name, fl
        k = sym.split("(")[0]
        files = self.srcmap.get(k, [])
        if len(files) > 1 and inl and self.base is not None:  # one of them is its container's file: that one
            i = bisect.bisect_right(self.addrs, ip - self.base) - 1
            if i >= 0 and self.symtab[i][3] in files:
                return k, self.symtab[i][3]
        return k, files[0] if len(files) == 1 else "?" if files else "-"

    def frame(self, sym, dso, ip=0, inl=True):
        """A frame's category, None for a system library's (the caller decides)."""
        if dso == self.code:
            return "game code"
        if JIT.match(dso):
            return "game code (JIT)"
        if dso == self.prog:
            name, fl = self.where(sym, ip, inl)
            if name in PASS or fl == "-":
                return None
            if fl not in ("?", "-"):
                return next(c for p, c in CATS if fl.startswith(p))
            if name not in self.cache:
                self.cache[name] = src_category(self.srcmap[name]) if name in self.srcmap else "runtime: other"
            return self.cache[name]
        if dso == "[kernel]":
            return "kernel"
        if DRIVER.match(dso):
            return "Vulkan driver"
        if SYSLIB.match(dso):
            return None
        if dso.startswith("["):  # [unknown], [anon], JIT or AOT code with no symbol
            return "unknown"
        return "system library"  # any other shared library

    def sample(self, s, role):
        for sym, dso, ip, inl in s.frames:
            c = self.frame(sym, dso, ip, inl)
            if c == "unknown":
                return "game (unsymbolized)" if role == "game" else "system library"
            if c:
                return c
        return "system library"


def tidy(sym, dso):
    if sym == "[unknown]":
        return f"[{dso}]" if not dso.startswith("[") else dso
    if "(anonymous namespace)" not in sym:
        sym = sym.split("(")[0]
    return sym.replace(";", ":").replace('"', "").replace("'", "")


HEX_NAME = re.compile(r"[0-9A-Fa-f]{15,}")


def thread_name(comm):
    """a thread's name as the outputs show it: a name of 15 or more hex digits is the process's own (a title ID, cut
    to 15 characters by the kernel), which never goes into a report, a table or a chart: "process" in its place"""
    return "process" if HEX_NAME.fullmatch(comm) else comm


def roles(samples, prog, code=None):
    """tid -> role, as fg.py's roles; the process's first thread is "process", apart from a thread named "main"."""
    code = code or prog + "_code.so"
    comm, game, entry, leader = {}, collections.Counter(), {}, set()
    for s in samples:
        comm[s.tid] = s.comm
        if s.tid == s.pid:
            leader.add(s.tid)
        if any(f[1] == code for f in s.frames):
            game[s.tid] += 1
        e = next((f[0] for f in reversed(s.frames) if f[1] == prog and f[0] in ENTRIES), None)
        entry.setdefault(s.tid, collections.Counter())[e or "-"] += 1
    proc = collections.Counter(comm.values()).most_common(1)[0][0] if comm else ""
    out = {}
    for tid in comm:
        known = [e for e, _ in entry[tid].most_common() if e != "-"]
        if tid in leader:
            out[tid] = "process"
        elif comm[tid] != proc:
            out[tid] = thread_name(comm[tid]).replace(";", ":")
        elif game[tid]:
            out[tid] = "game"
        elif known:
            out[tid] = known[0]
        else:
            out[tid] = "(no entry reached)"
    return out, entry


def tasks(path):
    out = {}
    with open(path) as f:
        for line in f:
            if not line.startswith("#"):
                tid, comm, ut, st = line.rstrip("\n").split("\t")
                out[int(tid)] = (comm, float(ut), float(st))
    return out


def pct(n, d):
    return f"{100.0 * n / d:.1f}" if d else "-"


def table(out, head, rows):
    out.append("| " + " | ".join(head) + " |")
    out.append("|" + "|".join("---" for _ in head) + "|")
    for r in rows:
        out.append("| " + " | ".join(str(c) for c in r) + " |")
    out.append("")


def cmd_srcmap(binary, src, mapdir):
    names = collections.defaultdict(set)
    nm = subprocess.run(["llvm-nm", "-S", "-l", "--defined-only", binary], capture_output=True, text=True, check=True)
    os.makedirs(mapdir, exist_ok=True)
    with open(os.path.join(mapdir, "symtab.tsv"), "w") as o:
        for line in nm.stdout.splitlines():
            p = line.split()
            if len(p) >= 4 and p[2] in "tTwW":
                fl = p[4].split("/src/", 1)[1].rsplit(":", 1)[0] if len(p) >= 5 and "/src/" in p[4] else "-"
                o.write(f"{p[0]}\t{p[1]}\t{plain(p[3])}\t{fl}\n")
                if fl != "-":
                    names[plain(p[3])].add(fl)
    define = re.compile(r"^(?!\s|#|/|\*|}|typedef|struct\s+\w+\s*{)[^;=(]*?\b([A-Za-z_]\w*)\s*\([^;]*$")
    for root, _, files in os.walk(os.path.join(src, "src")):
        for fn in files:
            if not fn.endswith((".c", ".h", ".inc")):
                continue
            path = os.path.join(root, fn)
            rel = os.path.relpath(path, os.path.join(src, "src"))
            with open(path, errors="replace") as f:
                for line in f:
                    m = define.match(line)
                    if m and m.group(1) not in ("if", "for", "while", "switch", "return", "sizeof"):
                        names[m.group(1)].add(rel)
    with open(os.path.join(mapdir, "srcmap.tsv"), "w") as o:
        for k in sorted(names):
            o.write(f"{k}\t{','.join(sorted(names[k]))}\n")


def cmd_report(prog, mapdir, text, start, end, presents, outdir):
    os.makedirs(outdir, exist_ok=True)
    prog, _, code = prog.partition("=")
    cls = Classifier(prog, load_srcmap(os.path.join(mapdir, "srcmap.tsv")),
                     load_symtab(os.path.join(mapdir, "symtab.tsv")), code or None)
    samples = list(parse(text))
    if not samples:
        sys.exit("fgx.py: no samples")
    base = cls.find_base(samples)
    role, entry = roles(samples, prog, code or None)
    total = sum(s.period for s in samples)
    by_role, role_cat = collections.Counter(), collections.defaultdict(collections.Counter)
    rt_self, rt_cat, rt_incl = collections.Counter(), {}, collections.Counter()
    rt_role = collections.defaultdict(collections.Counter)
    libc = collections.Counter()
    folded, rfolded, palette = collections.Counter(), collections.Counter(), {}
    for s in samples:
        r = role[s.tid]
        c = cls.sample(s, r)
        by_role[r] += s.period
        role_cat[r][c] += s.period
        if s.frames:
            sym, dso, ip, inl = s.frames[0]
            if dso == prog:
                k = cls.where(sym, ip, inl)
                rt_self[k] += s.period
                rt_cat[k] = c
                rt_role[k][r] += s.period
            elif SYSLIB.match(dso):
                caller = next((f for f in s.frames if cls.frame(*f) is not None), ("-", "-", 0, True))
                libc[(tidy(sym, dso), tidy(caller[0], caller[1]), c)] += s.period
        seen = set()
        for sym, dso, ip, inl in s.frames:
            if dso == prog and sym not in ENTRIES:
                k = cls.where(sym, ip, inl)
                if k not in seen:
                    seen.add(k)
                    rt_incl[k] += s.period
        names = [tidy(f[0], f[1]) for f in reversed(s.frames)]
        for f, n in zip(reversed(s.frames), names):
            if n not in palette:
                fc = cls.frame(*f)
                palette[n] = COLORS.get(fc if fc not in (None, "unknown") else "system library", COLORS["system library"])
        palette.setdefault(r, COLORS["role"])
        st = ";".join([r] + names)
        folded[st] += s.period
        if s.frames and s.frames[0][1] == prog:
            rfolded[st] += s.period
    for name, f in (("all.folded", folded), ("runtime.folded", rfolded)):
        with open(os.path.join(outdir, name), "w") as o:
            for k in sorted(f):
                o.write(f"{k} {f[k]}\n")
    with open(os.path.join(outdir, "palette.map"), "w") as o:
        for k in sorted(palette):
            o.write(f"{k}->{palette[k]}\n")
    # CPU seconds by role from /proc, split by cycles; with no /proc files ("-"), the samples' user cycles alone
    if (start == "-") != (end == "-"):
        sys.exit("fgx.py: give both TASKS_START and TASKS_END, or - for both (the samples alone)")
    no_proc = start == "-"
    a, b = ({}, {}) if no_proc else (tasks(start), tasks(end))
    cpu = collections.defaultdict(lambda: [0.0, 0.0, 0])
    if no_proc:  # G user cycles by role, from the samples
        for tid, r in role.items():
            cpu[r][2] += 1
        for r, v in by_role.items():
            cpu[r][0] = v / 1e9
    for tid, (comm, ut, stt) in b.items():
        u0, s0 = a.get(tid, (comm, 0.0, 0.0))[1:]
        rr = role.get(tid, "(no samples) " + thread_name(comm))
        cpu[rr][0] += ut - u0
        cpu[rr][1] += stt - s0
        cpu[rr][2] += 1
    comm = {s.tid: thread_name(s.comm) for s in samples}
    with open(os.path.join(outdir, "roles.tsv"), "w") as o:
        o.write("# tid\tcomm\trole\tentries seen (samples)\n")
        for tid in sorted(role):
            o.write(f"{tid}\t{comm[tid]}\t{role[tid]}\t"
                    + " ".join(f"{e}:{n}" for e, n in entry[tid].most_common()) + "\n")
    cats = list(COLORS)[:-1]
    split = collections.Counter()  # category -> CPU seconds
    for r, (u, stt, _) in cpu.items():
        rc = role_cat.get(r)
        rt = by_role.get(r, 0)
        if rc and rt:
            for c, v in rc.items():
                split[c] += u * v / rt
        elif u:
            split["(threads with no samples)"] += u
        if not no_proc:
            split["kernel"] += stt
    secs = sum(split.values())
    if secs <= 0:
        if no_proc:
            sys.exit("fgx.py: the samples hold no cycles: nothing to split")
        sys.exit(f"fgx.py: the threads of {start} and {end} used no CPU time in the window, or none of them is in the "
                 f"samples ({len(cpu)} threads read, {len(by_role)} roles sampled): nothing to split")
    frames = int(presents)
    with open(os.path.join(outdir, "split.tsv"), "w") as o:
        o.write("# category\tcpu_s\tshare\tms_per_present\n")
        for c, v in split.most_common():
            o.write(f"{c}\t{v:.3f}\t{v / secs:.4f}\t{1000 * v / frames:.3f}\n")
    rt_total = sum(rt_self.values())
    with open(os.path.join(outdir, "top-runtime.tsv"), "w") as o:
        o.write("# function\tfile\tcategory\tself_share_of_all\tself_share_of_runtime\tinclusive_share_of_all\t"
                "main role\n")
        for k, v in rt_self.most_common(60):
            o.write(f"{k[0]}\t{k[1]}\t{rt_cat[k]}\t{v / total:.5f}\t{v / rt_total:.5f}\t{rt_incl[k] / total:.5f}\t"
                    f"{rt_role[k].most_common(1)[0][0]}\n")
        o.write("# inclusive, the 40 with the most\n")
        for k, v in rt_incl.most_common(40):
            o.write(f"#incl\t{k[0]}\t{k[1]}\t{v / total:.5f}\n")
    with open(os.path.join(outdir, "libc-callers.tsv"), "w") as o:
        o.write("# leaf\tcaller\tcategory\tshare_of_all\n")
        for (lf, caller, c), v in libc.most_common(40):
            o.write(f"{lf}\t{caller}\t{c}\t{v / total:.5f}\n")
    # report.md
    if no_proc:
        unit, per, how = "G cycles", "M cycles a present", "user cycles of the samples"
        first = (f"{len(samples)} samples, {total / 1e9:.2f} G user cycles, {frames} presents: "
                 f"{1000 * secs / frames:.2f} M user cycles a present. No /proc files (TASKS_START and TASKS_END are -): "
                 f"the split is of the samples alone, with no kernel time and no CPU seconds.")
    else:
        unit, per, how = "CPU s", "ms a present", "CPU seconds; kernel from /proc"
        first = (f"{len(samples)} samples, {total / 1e9:.2f} G user cycles; {secs:.2f} CPU s in the window "
                 f"(/proc, kernel included), {frames} presents: {1000 * secs / frames:.2f} CPU ms a present.")
    out = [first,
           f"Runtime load address {base:#x}" if base is not None else "Runtime load address unknown: names only", ""]
    out.append(f"### Split by category ({how})")
    out.append("")
    table(out, ("category", unit, "%", per),
          [(c, f"{v:.2f}", pct(v, secs), f"{1000 * v / frames:.2f}") for c, v in split.most_common()])
    out.append(f"### Roles ({'G user cycles of the samples' if no_proc else 'CPU s from /proc'}; % of the role's user "
               "cycles by category)")
    out.append("")
    rows = []
    for r, (u, stt, k) in sorted(cpu.items(), key=lambda x: -(x[1][0] + x[1][1])):
        if u + stt < 0.05:
            continue
        rc, rt = role_cat.get(r, {}), by_role.get(r, 0)
        top = ", ".join(f"{c.replace('runtime: ', 'rt ')} {pct(v, rt)}" for c, v in rc.most_common(3)) if rt else "-"
        core = "-" if no_proc else f"{100 * (u + stt) / float(end_time(start, end)):.0f}"
        rows.append((r, k, f"{u:.2f}", "-" if no_proc else f"{stt:.2f}", core, top))
    table(out, ("role", "threads", "user G cycles" if no_proc else "user s", "sys s", "% of one core",
                "top categories of its user cycles"), rows)
    out.append(f"### Runtime: the {TOP} functions with the most self time")
    out.append("")
    table(out, ("function", "file", "category", "% of all cycles", "% of runtime", "inclusive %", "thread"),
          [(f"`{k[0]}`", k[1], rt_cat[k].replace("runtime: ", ""), pct(v, total), pct(v, rt_total),
            pct(rt_incl[k], total), rt_role[k].most_common(1)[0][0]) for k, v in rt_self.most_common(TOP)])
    out.append("### System library leaves by caller (top 8)")
    out.append("")
    table(out, ("leaf", "caller", "counted as", "% of all"),
          [(f"`{lf}`", f"`{caller}`", c.replace("runtime: ", "rt "), pct(v, total))
           for (lf, caller, c), v in libc.most_common(8)])
    with open(os.path.join(outdir, "report.md"), "w") as o:
        o.write("\n".join(out) + "\n")
    print(out[0])


def end_time(start, end):
    def t(p):
        with open(p) as f:
            return float(f.readline().split()[1])
    return max(t(end) - t(start), 1e-9)


# fgx.py compile: a compile's phases, by the innermost of these frames in a sample's stack. The LLVM C functions are
# there for a stack cut before it reaches ours (a deep code generation stack outgrows perf's dump)
COMPILE_PHASES = {
    "snx_ir_new_jit": "setup: new", "snx_ir_new": "setup: new", "snx_ir_new_target": "setup: new",
    "new_ir": "setup: new", "LLVMCreateTargetMachine": "setup: new", "LLVMContextCreate": "setup: new",
    "LLVMGetHostCPUFeatures": "setup: new", "LLVMGetHostCPUName": "setup: new", "LLVMGetTargetFromTriple": "setup: new",
    "LLVMGetDefaultTargetTriple": "setup: new", "LLVMCreateTargetDataLayout": "setup: new",
    "snx_ir_emit": "lift: emit",
    "ir_promote_registers": "lift: promote",
    "ir_clean_function": "lift: clean", "LLVMRunPassesOnFunction": "lift: clean",
    "finish_unit": "lift: finish",
    "snx_ir_module_optimize": "opt", "LLVMRunPasses": "opt", "LLVMVerifyModule": "opt",
    "LLVMParseBitcodeInContext2": "opt", "LLVMLinkModules2": "opt",
    "LLVMTargetMachineEmitToMemoryBuffer": "codegen", "llvm::legacy::PassManagerImpl::run": "codegen",
    "snx_ir_free": "setup: free", "LLVMContextDispose": "setup: free", "LLVMDisposeModule": "setup: free",
    "LLVMDisposeTargetMachine": "setup: free", "LLVMDisposeMemoryBuffer": "setup: free",
}
COMPILE_COLORS = {
    "setup: new": "rgb(200,200,90)", "setup: free": "rgb(170,170,110)", "lift: emit": "rgb(70,130,180)",
    "lift: promote": "rgb(90,160,210)", "lift: clean": "rgb(120,180,230)", "lift: finish": "rgb(150,190,220)",
    "opt": "rgb(90,180,120)", "codegen": "rgb(230,140,60)", "(no phase)": "rgb(200,200,200)",
    "our code": "rgb(80,140,210)", "LLVM": "rgb(240,170,80)", "LLVM, no symbol": "rgb(250,210,150)",
    "system library": "rgb(160,160,160)", "unknown": "rgb(190,190,190)",
}


def frame_kind(sym, dso):
    if dso.startswith("libLLVM"):
        return "LLVM" if sym != "[unknown]" else "LLVM, no symbol"
    if SYSLIB.match(dso):
        return "system library"
    if dso.startswith("["):
        return "unknown"
    return "our code"


def compile_phase(s):
    """(phase, index of its frame) of a sample, the innermost frame of COMPILE_PHASES; ("(no phase)", None)."""
    for i, (sym, _dso, _ip, _inl) in enumerate(s.frames):
        name = sym.split("(")[0]
        # a -Wl,--wrap interposer stands for the function it wraps: the frame a stack cut by a large LLVM frame (the
        # pass builder's, the pass manager's) still reaches
        p = COMPILE_PHASES.get(name[7:] if name.startswith("__wrap_") else name)
        if p:
            return p, i
    return "(no phase)", None


def cmd_compile(text, outdir):
    os.makedirs(outdir, exist_ok=True)
    samples = list(parse(text))
    if not samples:
        sys.exit("fgx.py: no samples")
    total = sum(s.period for s in samples)
    by_phase, folded, palette = collections.Counter(), collections.Counter(), {}
    self_named, self_where = collections.Counter(), collections.defaultdict(collections.Counter)
    incl = collections.Counter()  # (phase, name) -> cycles, each name once a sample
    unnamed_leaf = 0
    for s in samples:
        phase, at = compile_phase(s)
        by_phase[phase] += s.period
        frames = s.frames if at is None else s.frames[:at + 1]
        names, last = [], None
        for sym, dso, _ip, _inl in reversed(frames):  # outermost first
            n = tidy(sym, dso)
            if n == last and sym == "[unknown]":
                continue
            names.append(n)
            last = n
            palette.setdefault(n, COMPILE_COLORS[frame_kind(sym, dso)])
        palette.setdefault(phase, COMPILE_COLORS[phase])
        folded[";".join([phase] + names)] += s.period
        if s.frames:
            leaf = s.frames[0]
            if leaf[0] == "[unknown]":
                unnamed_leaf += s.period
            named = next((f for f in s.frames if f[0] != "[unknown]"), None)
            key = (tidy(named[0], named[1]) if named else "[nothing named]",
                   os.path.basename(leaf[1]) if leaf[0] == "[unknown]" else "")
            self_named[key] += s.period
            self_where[key][phase] += s.period
        seen = set()
        for sym, dso, _ip, _inl in frames:
            n = tidy(sym, dso)
            if sym != "[unknown]" and n not in seen:
                seen.add(n)
                incl[(phase, n)] += s.period
    with open(os.path.join(outdir, "compile.folded"), "w") as o:
        for k in sorted(folded):
            o.write(f"{k} {folded[k]}\n")
    with open(os.path.join(outdir, "palette.map"), "w") as o:
        for k in sorted(palette):
            o.write(f"{k}->{palette[k]}\n")
    with open(os.path.join(outdir, "phases.tsv"), "w") as o:
        o.write("# phase\tcycles\tshare\n")
        for p, v in by_phase.most_common():
            o.write(f"{p}\t{v}\t{v / total:.5f}\n")
    with open(os.path.join(outdir, "self.tsv"), "w") as o:
        o.write("# function (an unnamed leaf's nearest named caller)\tunnamed leaf in\tcycles\tshare\tmain phase\n")
        for k, v in self_named.most_common():
            o.write(f"{k[0]}\t{k[1] or '-'}\t{v}\t{v / total:.5f}\t{self_where[k].most_common(1)[0][0]}\n")
    with open(os.path.join(outdir, "inclusive.tsv"), "w") as o:
        o.write("# phase\tfunction\tcycles\tshare_of_all\tshare_of_phase\n")
        for (p, n), v in sorted(incl.items(), key=lambda x: (x[0][0], -x[1])):
            o.write(f"{p}\t{n}\t{v}\t{v / total:.5f}\t{v / by_phase[p]:.5f}\n")
    out = [f"{len(samples)} samples, {total / 1e9:.3f} G user cycles; {pct(unnamed_leaf, total)}% of them with an "
           f"unnamed leaf (a library's static function), counted below in its nearest named caller.", ""]
    out.append("### Phases (the innermost phase frame of each stack)")
    out.append("")
    table(out, ("phase", "% of cycles"), [(p, pct(v, total)) for p, v in by_phase.most_common()])
    out.append(f"### The {TOP * 2} functions with the most self time")
    out.append("")
    table(out, ("function", "unnamed leaf in", "%", "phase"),
          [(f"`{k[0]}`", k[1] or "-", pct(v, total), self_where[k].most_common(1)[0][0])
           for k, v in self_named.most_common(TOP * 2)])
    for p, pv in by_phase.most_common():
        rows = sorted(((n, v) for (q, n), v in incl.items() if q == p), key=lambda x: -x[1])[:TOP]
        out.append(f"### {p}: inclusive, the {TOP} with the most ({pct(pv, total)}% of all)")
        out.append("")
        table(out, ("function", "% of all", "% of the phase"), [(f"`{n}`", pct(v, total), pct(v, pv)) for n, v in rows])
    with open(os.path.join(outdir, "report.md"), "w") as o:
        o.write("\n".join(out) + "\n")
    print(out[0])


def main():
    a = sys.argv[1:]
    if len(a) == 4 and a[0] == "srcmap":
        cmd_srcmap(*a[1:])
    elif len(a) == 8 and a[0] == "report":
        cmd_report(*a[1:])
    elif len(a) == 3 and a[0] == "compile":
        cmd_compile(*a[1:])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
