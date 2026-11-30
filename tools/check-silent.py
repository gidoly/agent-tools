#!/usr/bin/env python3
"""check-silent.py: the places a ScarletNX tree goes on in silence where something did not hold.

Reads every C file under src/ of REPO (or of REV in it, with --rev) and lists three kinds of quiet path, each a place
where the code takes a zero, a default or nothing with no log line, warning or error beside it (ScarletNX's rule:
errors always show, with the value in effect and the one given):

  dropped-result  a call whose answer says it failed, made as a statement so the answer is lost: the guest memory reads
                  and writes of the GPU (an unmapped page reads as zero and takes no write, and the call says -1), and
                  the C library's reads, writes, seeks and renames (API below, each with what is lost). A remove is
                  not one of them: it is the cleanup of a file a failure left, and has nobody to tell
  quiet-default   a switch's default that only breaks, returns nothing or returns a number, NULL or a constant, with no
                  message: a value the switch has no case for is taken as some other. A default that returns a string
                  (a name for a log) or a constant that names a failure is not listed
  quiet-clamp     in a file that reads settings or options (its path says so), a value put back inside its range or
                  swapped for another with no message: `if (v > MOST) v = MOST;`

A finding is a place to read, not a verdict: the three rules cannot tell a default that is the format's own from one
that hides a bad value. A finding judged right as it is goes in the exceptions file (--except, default
tools/check-silent.except beside this tool): one line each, tab-separated, `rule<TAB>file<TAB>function<TAB>why`, which
takes every finding of that rule in that function out; `*` as the function takes the whole file. A line of the file that
matches no finding any more is said on stderr, so the list does not rot.

Prints one line per finding, tab-separated: rule, file:line, function, the statement. --rule keeps one rule, --area one
area (the first folder under src/, and the second under src/nx/); --count prints the findings left by area and rule
instead; --all lists the excepted ones too, marked. Exit 0; with --strict, 1 when a finding is left.

    tools/check-silent.py scarletnx                       # the checkout
    tools/check-silent.py --rev origin/main --count scarletnx
    tools/check-silent.py --rule dropped-result --area nx/gpu scarletnx
"""

import argparse
import importlib.util
import re
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location('check_messages', HERE / 'check-messages.py')
check_messages = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check_messages)

# the calls whose result says they failed, and what is lost when it is dropped
API = {
    'gmem_read': 'an unmapped page reads as zeros',
    'gmem_write': 'an unmapped page takes no write',
    'gmem_write_cb': 'an unmapped page takes no write',
    'fread': 'a short read leaves the rest of the buffer as it was',
    'fwrite': 'a short write loses data',
    'fseek': 'the next read or write is somewhere else',
    'pread': 'a short read leaves the rest of the buffer as it was',
    'pwrite': 'a short write loses data',
    'read': 'a short read leaves the rest of the buffer as it was',
    'write': 'a short write loses data',
    'ftruncate': 'the file keeps its old length',
    'rename': 'the old file stays where it was',
}
# what counts as saying so: a log, a warning, an error, or the end of the program
SAYS = re.compile(
    r'\b(WARN\w*|INFO|LOG\w*|ERR|ERROR|fatal\w*|snx_error|fail|die|panic|warn_once|warning|say|f?printf|f?puts|'
    r'abort|assert|SNX_ASSERT|unreachable|__builtin_unreachable|__builtin_trap|snx_log\w*|log_\w+|\w*unimpl\w*|'
    r'\w*stub\w*|\w*unsupported\w*|\w*complain\w*)\s*\('
)
DROPPED = re.compile(r'(?:(?<=[;{}])|(?<=\belse))\s*(' + '|'.join(API) + r')\s*\(')
DEFAULT = re.compile(r'(?<![\w.>])default\s*:')
# a constant that names a failure is a value the caller is told with
FAILURE_NAME = re.compile(r'ERR|RC_|RESULT|INVALID|UNDEFINED|UNKNOWN|UNSUPPORTED|NONE|BAD|FAIL|REFUSE|NOT_', re.I)
QUIET_RETURN = re.compile(r'return(?:\s+\(?\s*(-?\s*(?:0[xX][0-9a-fA-F]+|\d+)[uUlL]*|NULL|false|true|[A-Z][A-Z0-9_]*)\s*\)?)?')
CLAMP = re.compile(
    r'\bif\s*\(\s*(\w+(?:(?:->|\.)\w+)*)\s*(?:<=?|>=?)\s*[^;{}()]+\)\s*\1\s*=\s*([^;{}]+);'
)
SETTINGS_PATH = re.compile(r'(settings|config|option|ini|args|cmdline|prefs)', re.I)
FUNCTION = re.compile(r'(?:^|\n)[A-Za-z_][^\n;{}()]*?\b([A-Za-z_]\w*)\s*\([^;{}]*\)\s*(?:\w+\s*)*$')


def area_of(name):
    parts = name.split('/')
    return '/'.join(parts[1:3]) if parts[1] == 'nx' and len(parts) > 3 else parts[1]


def functions(clean):
    """(start, end, name) of every top-level braced body that follows a function's header."""
    out, depth, start, name = [], 0, 0, None
    last = 0
    for m in re.finditer(r'[{}]', clean):
        if m.group() == '{':
            if depth == 0:
                head = FUNCTION.search(clean[last : m.start()])
                name = head.group(1) if head else None
                start = m.start()
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                if name:
                    out.append((start, m.end(), name))
                last = m.end()
            depth = max(depth, 0)
    return out


def statement_end(clean, at):
    """The index after the statement or the braced block that starts at at."""
    i, n = at, len(clean)
    while i < n and clean[i].isspace():
        i += 1
    if i < n and clean[i] == '{':
        depth = 0
        while i < n:
            if clean[i] == '{':
                depth += 1
            elif clean[i] == '}':
                depth -= 1
                if depth == 0:
                    return i + 1
            i += 1
        return n
    depth = 0
    while i < n:
        c = clean[i]
        if c in '({':
            depth += 1
        elif c in ')}':
            depth -= 1
        elif c == ';' and depth <= 0:
            return i + 1
        i += 1
    return n


def statement_end_paren(clean, at):
    """The index after the parenthesis that closes the one opened just before at."""
    depth, i, n = 1, at, len(clean)
    while i < n and depth:
        depth += clean[i] == '('
        depth -= clean[i] == ')'
        i += 1
    return i


def default_body(clean, at):
    """The text of a default's statements: up to the next label of its switch or the switch's end."""
    depth, i, n = 0, at, len(clean)
    while i < n:
        c = clean[i]
        if c == '{':
            depth += 1
        elif c == '}':
            if depth == 0:
                break
            depth -= 1
        elif depth == 0 and clean.startswith('case', i) and not (clean[i - 1].isalnum() or clean[i - 1] == '_'):
            if not (clean[i + 4].isalnum() or clean[i + 4] == '_'):
                break
        i += 1
    return clean[at:i]


def one_line(text):
    return re.sub(r'\s+', ' ', text).strip()[:120]


def findings(name, text):
    clean = check_messages.strip_comments(text)
    # string contents blanked too: a word of a message is no code
    code = re.sub(r'"(?:[^"\\\n]|\\.)*"', lambda m: '"' + ' ' * (len(m.group()) - 2) + '"', clean)
    out = []
    for start, end, function in functions(code):
        body = code[start:end]
        for m in DROPPED.finditer(body):
            at = start + m.start(1)
            stop = statement_end(code, at)
            out.append(('dropped-result', at, function, one_line(clean[at:stop]) + '  [' + API[m.group(1)] + ']'))
        for m in DEFAULT.finditer(body):
            at = start + m.start()
            inner = default_body(code, start + m.end())
            if SAYS.search(inner):
                continue
            statements = [s.strip() for s in inner.split(';') if s.strip()]
            quiet = True
            for s in statements:
                if s == 'break' or re.fullmatch(r'\(void\)\s*\w+', s):
                    continue
                r = QUIET_RETURN.fullmatch(s)
                if not r or (r.group(1) and FAILURE_NAME.search(r.group(1))):
                    quiet = False
                    break
            if quiet:
                # the switch it ends: the last one opened before it in the function
                over = None
                for over in re.finditer(r'\bswitch\s*\(', body[: m.start()]):
                    pass
                of = one_line(clean[start + over.start() : statement_end_paren(code, start + over.end())]) if over else 'switch'
                out.append(('quiet-default', at, function, of + ' default: ' + '; '.join(statements)))
        if SETTINGS_PATH.search(name):
            for m in CLAMP.finditer(body):
                at = start + m.start()
                # said in the statement before or after it counts: the message often follows the clamp
                near = code[max(start, at - 200) : min(end, start + m.end() + 200)]
                if SAYS.search(near):
                    continue
                out.append(('quiet-clamp', at, function, one_line(clean[at : start + m.end()])))
    out.sort(key=lambda f: f[1])
    return [(rule, f'{name}:{code.count(chr(10), 0, at) + 1}', function, what) for rule, at, function, what in out]


def read_exceptions(path):
    table, lines = {}, []
    if not path.exists():
        return table, lines
    for number, line in enumerate(path.read_text('utf-8').split('\n'), 1):
        if not line.strip() or line.startswith('#'):
            continue
        parts = line.split('\t')
        if len(parts) != 4 or not all(p.strip() for p in parts):
            sys.exit(f'check-silent: {path}:{number}: {len(parts)} fields, where a line is rule<TAB>file<TAB>function<TAB>why')
        rule, file, function, _why = parts
        if rule not in ('dropped-result', 'quiet-default', 'quiet-clamp'):
            sys.exit(f"check-silent: {path}:{number}: rule '{rule}' is none of dropped-result, quiet-default, quiet-clamp")
        table[(rule, file, function)] = number
        lines.append((number, rule, file, function))
    return table, lines


def sources(repo, rev):
    for name, text in check_messages.files(repo, rev):
        if name.startswith('src/') and name.endswith('.c'):
            yield name, text


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0], epilog=__doc__.split('\n\n', 1)[1],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('repo', help='a ScarletNX checkout')
    ap.add_argument('--rev', help='read this commit of it instead of the files on disk')
    ap.add_argument('--rule', choices=('dropped-result', 'quiet-default', 'quiet-clamp'), help='only this rule')
    ap.add_argument('--area', help='only this area: the folder under src/, or src/nx/ and the one under it (nx/gpu)')
    ap.add_argument('--except', dest='exceptions', default=str(HERE / 'check-silent.except'),
                    help='the exceptions file (tools/check-silent.except)')
    ap.add_argument('--count', action='store_true', help='the findings left, by area and rule')
    ap.add_argument('--all', action='store_true', help='the excepted findings too, marked')
    ap.add_argument('--strict', action='store_true', help='exit 1 when a finding is left')
    args = ap.parse_args()
    table, lines = read_exceptions(Path(args.exceptions))
    used, left, counts = set(), 0, Counter()
    for name, text in sources(args.repo, args.rev):
        area = area_of(name)
        for rule, where, function, what in findings(name, text):
            key = (rule, name, function) if (rule, name, function) in table else (rule, name, '*')
            excepted = key in table
            if excepted:
                used.add(key)
            if (args.rule and rule != args.rule) or (args.area and area != args.area):
                continue
            if excepted and not args.all:
                continue
            if not excepted:
                left += 1
                counts[(area, rule)] += 1
            if not args.count:
                print(f"{'excepted' if excepted else rule}\t{where}\t{function}\t{what}")
    if args.count:
        areas = sorted({a for a, _ in counts})
        rules = ('dropped-result', 'quiet-default', 'quiet-clamp')
        print('area\t' + '\t'.join(rules) + '\tall')
        for a in areas:
            row = [counts[(a, r)] for r in rules]
            print(a + '\t' + '\t'.join(str(n) for n in row) + f'\t{sum(row)}')
        total = [sum(counts[(a, r)] for a in areas) for r in rules]
        print('all\t' + '\t'.join(str(n) for n in total) + f'\t{sum(total)}')
    if not args.rule and not args.area:
        for number, rule, file, function in lines:
            if (rule, file, function) not in used:
                print(f'check-silent: {args.exceptions}:{number}: no {rule} finding in {file}, {function}, any more: '
                      'the line can go', file=sys.stderr)
    return 1 if args.strict and left else 0


if __name__ == '__main__':
    sys.exit(main())
