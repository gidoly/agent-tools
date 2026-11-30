#!/usr/bin/env python3
"""Rewrite every local #include "x.h" of a ScarletNX checkout's src/, tests/ and tools/ to the file's path from src/.

    tools/qualify-includes.py [--check] [--build DIR] REPO

Lizzie's cleanup (src/ the only include root, no per-target include dirs): "memory.h" becomes "3ds/common/memory.h".
Each include is resolved to the file the compiler reads today, never guessed:
  1. beside the including file (a quoted include's first place), as "memory.h" or "../runtime/interface.h";
  2. else the one file of src/ whose path is the include or ends with "/" + it ("runtime/platform/vpad.h").
  3. two files of src/ for it: with --build, the one the compiler read, from that build tree's ninja dependencies
     (every unit compiling the file, or including it, read the same one); else, or with none or both read, it is
     ambiguous: nothing is written, they are listed, and the exit is 2.
A file beside it that is not under src/ (a test's or a tool's own header) stays as it is; so does an include no file of src/ is
(generated headers, third-party ones, system ones).

Deterministic, and a second run changes nothing, so it can run again after a rebase of a branch that conflicted.
--check writes nothing and exits 1 when a file would change. Gate test: tools/test-qualify-includes.sh.
"""
import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

SUFFIXES = {'.c', '.h', '.cpp', '.hpp', '.inc', '.S', '.s', '.m', '.rc'}
INCLUDE = re.compile(r'^([ \t]*#[ \t]*include[ \t]*)"([^"\n]+)"', re.MULTILINE)


def sources(root):
    """The files to rewrite, in a fixed order"""
    found = []
    for top in ('src', 'tests', 'tools'):
        for path in sorted((root / top).rglob('*')) if (root / top).is_dir() else ():
            if path.is_file() and path.suffix in SUFFIXES:
                found.append(path)
    return found


def compiled(build):
    """What each file of a build was read with: {source or header: [the dependencies of each unit reading it]}"""
    real = {}

    def at(base, name):  # the same path whatever links lead to it, as the sources are walked
        key = os.path.join(base, name)
        if key not in real:
            real[key] = Path(os.path.realpath(key))
        return real[key]

    units = {}
    for entry in json.loads((build / 'compile_commands.json').read_text(encoding='utf-8')):
        out = entry.get('output')
        if out:
            units[at(entry['directory'], out)] = at(entry['directory'], entry['file'])
    deps, target = {}, None
    listing = subprocess.run(['ninja', '-C', str(build), '-t', 'deps'], capture_output=True, text=True, check=True)
    for line in listing.stdout.splitlines():
        if line and not line[0].isspace():
            target = at(str(build), line.split(':', 1)[0])
            deps[target] = set()
        elif line.strip() and target:
            deps[target].add(at(str(build), line.strip()))
    reads = {}
    for unit, source in units.items():
        read = deps.get(unit)
        if read is None:
            continue
        for path in read | {source}:
            reads.setdefault(path, []).append(read)
    return reads


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--check', action='store_true', help='write nothing; exit 1 when a file would change')
    parser.add_argument('--build', type=Path, help='a build tree of REPO (ninja), to tell two files of a name apart')
    parser.add_argument('repo', type=Path)
    args = parser.parse_args()
    root = args.repo.resolve()
    src = root / 'src'
    if not src.is_dir():
        sys.exit(f'{root}: no src/')
    # every file of src/, by each tail of its path: "a/b/c.h" under "c.h", "b/c.h" and "a/b/c.h"
    tails = {}
    for path in sorted(src.rglob('*')):
        if path.is_file():
            parts = path.relative_to(src).parts
            for i in range(len(parts)):
                tails.setdefault('/'.join(parts[i:]), []).append(path)
    reads = compiled(args.build.resolve()) if args.build else {}
    changed, rewritten, kept, ambiguous = {}, 0, 0, []
    for path in sources(root):
        with open(path, encoding='utf-8', newline='') as f:  # its line ends as they are
            text = f.read()

        def qualify(match):
            nonlocal rewritten, kept
            name = match.group(2)
            beside = Path(os.path.normpath(path.parent / name))
            if beside.is_file():
                target = beside
            else:
                found = tails.get(name.replace('\\', '/'), [])
                if len(found) > 1 and reads.get(path):
                    # the one every unit reading this file read too
                    read = [p for p in found if all(p in units for units in reads[path])]
                    if len(read) == 1:
                        found = read
                if len(found) > 1:
                    line = text.count('\n', 0, match.start()) + 1
                    places = ', '.join(p.relative_to(root).as_posix() for p in found)
                    ambiguous.append(f'{path.relative_to(root).as_posix()}:{line}: "{name}" is {places}')
                    return match.group(0)
                target = found[0] if found else None
            if target is None or not target.is_relative_to(src):
                kept += 1
                return match.group(0)
            qualified = target.relative_to(src).as_posix()
            if qualified != name:
                rewritten += 1
            return f'{match.group(1)}"{qualified}"'

        new = INCLUDE.sub(qualify, text)
        if new != text:
            changed[path] = new
    if ambiguous:
        print('ambiguous includes, nothing written:', file=sys.stderr)
        for line in ambiguous:
            print('  ' + line, file=sys.stderr)
        return 2
    for path in sorted(changed):
        print(path.relative_to(root).as_posix())
        if not args.check:
            with open(path, 'w', encoding='utf-8', newline='') as f:
                f.write(changed[path])
    print(f'{len(changed)} files, {rewritten} includes qualified, {kept} left (not a file of src/)', file=sys.stderr)
    return 1 if args.check and changed else 0


if __name__ == '__main__':
    sys.exit(main())
