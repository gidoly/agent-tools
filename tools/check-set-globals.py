#!/usr/bin/env python3
"""check-set-globals.py: the file-scope static variables of a C file that are written and never read.

The CI's clang stops the build on one (-Werror,-Wunused-but-set-global: "variable 'answers' set but not used"), and the
clang this machine builds with (22) has no such warning, so a test's counter that nothing asserts passes here and
breaks every job there (#1804's audio tests, #1866's hook_install). This reads the text, not the AST: a candidate is a
`static` variable declared at column 0, of a type that is not const, whose every other use in its file is a write:
`x = ...`, `x += ...` (any assignment operator), `x++`, `++x`, `x--`, `--x`, the same through `x[...]`. A use the
compiler counts as a read and this takes for a write (`a[x++]`) is a false candidate: read the line.

A read inside an `#if` that names a platform (`#ifndef _WIN32`, `#ifdef __APPLE__`...) is no read where that platform
is left out: a variable set outside such a block and read only inside it is named too, with the block's line (#2916's
checker: read under `#ifndef _WIN32`, set for every platform, and the Windows jobs stopped on it). Reads in every
branch of an `#if ... #else` count as reads everywhere.

    tools/check-set-globals.py --base origin/main WORKTREE    # the .c files WORKTREE changed since BASE, uncommitted too
    tools/check-set-globals.py FILE.c...                      # these files

Prints one line per candidate, FILE:LINE: NAME is set and never read (N writes). Exit 0 none, 1 some, 2 bad usage.
"""

import re
import subprocess
import sys
from pathlib import Path

DECL = re.compile(r'^static\s+(?!const\b)(?!inline\b)(?:volatile\s+|unsigned\s+|signed\s+|struct\s+)*[A-Za-z_]\w*'
                  r'(?:\s*\*+\s*|\s+)([^;(){}]*);', re.M)
ASSIGN = re.compile(r'\s*(?:=(?!=)|\+=|-=|\*=|/=|%=|&=|\|=|\^=|<<=|>>=|\+\+|--)')
DIRECTIVE = re.compile(r'^[ \t]*#[ \t]*(ifdef|ifndef|if|elifdef|elifndef|elif|else|endif)\b([^\n]*)', re.M)
PLATFORM = re.compile(r'\b(?:_WIN32|_WIN64|_MSC_VER|__MINGW32__|__MINGW64__|__CYGWIN__|__APPLE__|__MACH__|__linux__|'
                      r'__ANDROID__|__FreeBSD__|__OpenBSD__|__NetBSD__|__unix__|__EMSCRIPTEN__|__HAIKU__)\b')


def condition(word, rest):
    """A branch's condition as (negated, what it tests), so `#ifndef _WIN32` and `#if !defined(_WIN32)` are one."""
    c = re.sub(r'\s+', '', rest)
    neg = word in ('ifndef', 'elifndef')
    if word in ('ifdef', 'ifndef', 'elifdef', 'elifndef'):
        c = f'defined({c})'
    while c.startswith('!'):
        neg, c = not neg, c[1:]
    c = re.sub(r'^defined([A-Za-z_]\w*)$', r'defined(\1)', c)
    if c.startswith('(') and c.endswith(')') and c.count('(') == 1:
        c = c[1:-1]
    return neg, c


def platform_branches(text):
    """Where each line of text sits among the #if groups that name a platform: per line, the conditions of those
    enclosing it; per condition, the directive that opens its branch; and the conditions of each group that ends
    with an #else, which together hold everywhere."""
    lines, stack, groups, at = [], [], [], 0
    for m in DIRECTIVE.finditer(text):
        lines.extend([tuple(stack)] * text.count('\n', at, m.start()))
        at = m.start()
        word, rest = m.group(1), m.group(2).strip()
        if word.startswith('if'):
            groups.append({'keys': [condition(word, rest)], 'text': [f'#{word} {rest}'], 'else': False,
                           'platform': bool(PLATFORM.search(rest))})
            stack.append((len(groups) - 1, 0))
        elif stack and word == 'endif':
            stack.pop()
        elif stack:
            g, b = stack.pop()
            group = groups[g]
            if word == 'else' and len(group['keys']) == 1:
                neg, c = group['keys'][0]
                group['keys'].append((not neg, c))
            elif word == 'else':
                group['keys'].append((False, 'else of ' + ' '.join(group['text'])))
            else:
                group['keys'].append(condition(word, rest))
            group['text'].append(f'#{word} {rest}'.strip())
            group['else'] |= word == 'else'
            group['platform'] |= bool(PLATFORM.search(rest))
            stack.append((g, b + 1))
    lines.extend([tuple(stack)] * (text.count('\n', at) + 1))
    shown, whole = {}, []
    for group in groups:
        if group['platform']:
            for key, directive in zip(group['keys'], group['text']):
                shown.setdefault(key, directive)
            if group['else']:
                whole.append(set(group['keys']))
    where = [frozenset(groups[g]['keys'][b] for g, b in line if groups[g]['platform']) for line in lines]
    return where, shown, whole


def read_where_set(reads, writes, shown, whole):
    """The directive of the first read's platform branch when some write sits where no read does, else None. Reads
    under a condition and under its opposite, or in every branch of an #if that ends with #else, count as reads
    outside them."""
    reads = [set(r) for r in reads]
    held = set().union(*reads)
    whole = whole + [{k, (not k[0], k[1])} for k in held if (not k[0], k[1]) in held]
    for keys in whole:
        if keys <= held:
            reads = [r - keys for r in reads]
    if any(not r for r in reads) or all(any(r <= w for r in reads) for w in writes):
        return None
    return shown[min(reads[0])]


def strip(text):
    """The text with comments and the insides of string and character literals blanked, line breaks kept."""
    out, i, n = [], 0, len(text)
    while i < n:
        two = text[i:i + 2]
        if two == '/*':
            j = text.find('*/', i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r'[^\n]', ' ', text[i:j]))
            i = j
        elif two == '//':
            j = text.find('\n', i)
            j = n if j < 0 else j
            out.append(' ' * (j - i))
            i = j
        elif text[i] in '"\'':
            q, j = text[i], i + 1
            while j < n and text[j] != q and text[j] != '\n':
                j += 2 if text[j] == '\\' else 1
            out.append(q + ' ' * (j - i - 1) + (q if j < n and text[j] == q else ''))
            i = j + 1
        else:
            out.append(text[i])
            i += 1
    return ''.join(out)


def names(declarators):
    """The variables a declaration's declarators name: `a, b = 0, c[4]` gives a, b and c."""
    found, depth, part = [], 0, ''
    for ch in declarators + ',':
        if ch in '([{':
            depth += 1
        elif ch in ')]}':
            depth -= 1
        if ch == ',' and depth == 0:
            # the name is the last word before the subscripts and the initializer: `long long seen[2] = {0}`
            m = re.search(r'([A-Za-z_]\w*)\s*$', re.sub(r'\[[^\]]*\]', '', part.split('=')[0]))
            if m:
                found.append(m.group(1))
            part = ''
        else:
            part += ch
    return found


def after_subscripts(text, i):
    """The index past any [..] groups that start at i."""
    while i < len(text) and text[i] == '[':
        depth = 0
        while i < len(text):
            depth += {'[': 1, ']': -1}.get(text[i], 0)
            i += 1
            if depth == 0:
                break
    return i


def candidates(path):
    """(line, name, writes, None) for a variable never read; (line, name, writes, (directive, its line)) for one
    read only inside a platform's #if and set outside it."""
    text = strip(Path(path).read_text(encoding='utf-8', errors='replace'))
    where, shown, whole = platform_branches(text)
    found = []
    for decl in DECL.finditer(text):
        for name in names(decl.group(1)):
            writes, reads, read_lines = [], [], []
            for use in re.finditer(r'\b%s\b' % re.escape(name), text):
                if decl.start() <= use.start() < decl.end():
                    continue
                line = text.count('\n', 0, use.start())
                before = text[:use.start()].rstrip()
                if ASSIGN.match(text, after_subscripts(text, use.end())) or before.endswith(('++', '--')):
                    writes.append(where[line])
                else:
                    reads.append(where[line])
                    read_lines.append(line + 1)
            at = text.count('\n', 0, decl.start()) + 1
            if writes and not reads:
                found.append((at, name, len(writes), None))
            elif writes:
                block = read_where_set(reads, writes, shown, whole)
                if block:
                    found.append((at, name, len(writes), (block, read_lines[0])))
    return found


def main(argv):
    base, args = None, argv[1:]
    if args[:1] == ['--base']:
        if len(args) != 3:
            print(__doc__, file=sys.stderr)
            return 2
        base, tree = args[1], Path(args[2])
        diff = subprocess.run(['git', '-C', str(tree), 'diff', '--name-only', '--diff-filter=d', base, '--', '*.c'],
                              capture_output=True, text=True)
        if diff.returncode:
            print(f'check-set-globals: git diff against {base} in {tree} failed: {diff.stderr.strip()}', file=sys.stderr)
            return 2
        files = [tree / f for f in diff.stdout.split('\n') if f]
    elif args and not args[0].startswith('-'):
        files = [Path(a) for a in args]
    else:
        print(__doc__, file=sys.stderr)
        return 2
    bad = 0
    for f in files:
        if not f.is_file():
            print(f'check-set-globals: {f} is not a file', file=sys.stderr)
            return 2
        for line, name, writes, block in candidates(f):
            many = f'{writes} write{"s" if writes != 1 else ""}'
            if block:
                print(f'{f}:{line}: {name} is read only under {block[0]} (line {block[1]}) and set outside it ({many}):'
                      ' where that block is left out, it is set and never read')
            else:
                print(f'{f}:{line}: {name} is set and never read ({many})')
            bad += 1
    print(f'{bad} candidate(s) in {len(files)} file(s)', file=sys.stderr)
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
