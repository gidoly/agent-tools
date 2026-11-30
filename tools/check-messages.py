#!/usr/bin/env python3
"""check-messages.py: the messages a ScarletNX tree shows (logs, errors, the CLI's and the UI's text) that hide a value
or say too much.

Reads every C file under src/ and tools/ of REPO (or of REV in it, with --rev) for the format strings of the calls that
print or return a message (WARN, LOG, snx_error, fatal, fail, printf, fputs, puts, fprintf to stderr or stdout,
snprintf into an error buffer, snx_tr for the UI), and the msgids of po/*.pot. Each message is checked for:

  vague    a phrase standing for a value the code has at hand ("left as it was", "ignored", "using the default"):
           forbidden (ScarletNX's rule: a message says the value)
  no-subject  says something failed or is wrong but names nothing (no conversion, no quoted name)
  long     over --long characters (default 160) once its literals are joined

Prints one line per finding, tab-separated: rule, file:line, call, message (escapes as written). --rule keeps one
rule; --all lists every message found instead. Exit 1 when a vague message is found, 0 otherwise: the other two are
for a reader to judge.

    tools/check-messages.py scarletnx                      # the checkout
    tools/check-messages.py --rev origin/main scarletnx    # a commit, without checking it out
    tools/check-messages.py --rule long scarletnx
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

CALLS = (
    'WARN|WARN_LIMIT|INFO|LOG|LOGV|LOG_LIMIT|ERR|ERROR|fatal|snx_error|fail|die|panic|warn_once|warning|say|'
    'printf|puts|fputs|snx_tr|N_'
)
CALL = re.compile(r'(?<![\w.>])(' + CALLS + r')\s*\(')
FPRINTF = re.compile(r'(?<![\w.>])fprintf\s*\(\s*(stderr|stdout)\s*,')
# snprintf/sprintf into a buffer whose name says it carries an error or a reason
SNPRINTF = re.compile(r'(?<![\w.>])s?n?printf\s*\(\s*(\w*(?:err|why|reason|msg|message)\w*)\b')
LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
GAP = re.compile(r'\s*(?:\n\s*)*')

# "keep" alone is no hint: "Save keeps it" and "keeps it in %s" say where a thing goes
VAGUE = re.compile(
    r'\b(left as (?:it|they) (?:was|were)|(?:stays?|stayed|left|kept) as (?:it|they) (?:is|are|was|were)|as it was|'
    r'left unchanged|unchanged|ignored|ignoring|using (?:the )?defaults?|use (?:the )?defaults?|falling back|'
    r'falls back|fell back|the old value|the previous value|left alone)\b',
    re.I,
)
FAILURE = re.compile(
    r'\b(fail|failed|failure|error|invalid|unknown|unsupported|not found|cannot|can\'t|could not|couldn\'t|'
    r'unable|bad|wrong|missing)\b',
    re.I,
)
CONVERSION = re.compile(r'%[-+ #0]*(?:\*|\d+)?(?:\.(?:\*|\d+))?(?:hh|h|ll|l|z|j|t|L)?[diouxXeEfgGcspa]')


def strip_comments(text):
    """C comments blanked (newlines kept, so lines still count), strings and chars left as they are."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c == '"' or c == "'":
            j = i + 1
            while j < n and text[j] != c and text[j] != '\n':
                j += 2 if text[j] == '\\' else 1
            out.append(text[i : j + 1])
            i = j + 1
        elif text.startswith('/*', i):
            j = text.find('*/', i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r'[^\n]', ' ', text[i:j]))
            i = j
        elif text.startswith('//', i):
            j = text.find('\n', i)
            j = n if j < 0 else j
            out.append(' ' * (j - i))
            i = j
        else:
            out.append(c)
            i += 1
    return ''.join(out)


def first_literal(text, start):
    """The adjacent string literals that are the first argument made of literals after start (an open parenthesis),
    joined, and where they begin; None if the call's arguments hold none before it closes."""
    depth, i, n = 1, start, len(text)
    while i < n and depth:
        c = text[i]
        if c == '"':
            parts, j = [], i
            while True:
                m = LITERAL.match(text, j)
                if not m:
                    break
                parts.append(m.group(1))
                j = m.end()
                g = GAP.match(text, j)
                # a macro between literals (PRIu64) ends the run: what follows is still the same message
                k = g.end()
                macro = re.match(r'[A-Za-z_][A-Za-z0-9_]*', text[k:])  # PRIu64 too
                if macro and text[k + macro.end() :].lstrip().startswith('"'):
                    parts.append('%' + macro.group(0))
                    j = k + macro.end()
                    j = GAP.match(text, j).end()
                elif text.startswith('"', k):
                    j = k
                else:
                    break
            return ''.join(parts), i
        if c == "'":
            i += 2 if text[i + 1] != '\\' else 4
            continue
        if c == '(':
            depth += 1
        elif c == ')':
            depth -= 1
        elif c == ';' and depth == 1:
            return None
        i += 1
    return None


def messages(path, text):
    clean = strip_comments(text)
    found = {}
    for rx, kind in ((CALL, None), (FPRINTF, 'fprintf'), (SNPRINTF, 'snprintf')):
        for m in rx.finditer(clean):
            got = first_literal(clean, m.end())
            if not got:
                continue
            msg, at = got
            if at in found or not msg.strip():
                continue
            line = clean.count('\n', 0, at) + 1
            name = kind or m.group(1)
            if kind == 'snprintf':
                name = 'snprintf(' + m.group(1) + ')'
            found[at] = (f'{path}:{line}', name, msg)
    return [found[k] for k in sorted(found)]


def pot_messages(path, text):
    out, line = [], 0
    for m in re.finditer(r'^msgid ((?:"(?:[^"\\]|\\.)*"\s*)+)', text, re.M):
        msg = ''.join(LITERAL.findall(m.group(1)))
        if msg:
            line = text.count('\n', 0, m.start()) + 1
            out.append((f'{path}:{line}', 'msgid', msg))
    return out


def rules(msg, long):
    plain = msg.replace('\\n', ' ').strip()
    found = []
    if VAGUE.search(plain):
        found.append('vague')
    if FAILURE.search(plain) and not CONVERSION.search(plain) and not re.search(r"['\"`]|\\\"|%[A-Z]", plain):
        found.append('no-subject')
    if len(plain) > long:
        found.append('long')
    return found


def files(repo, rev):
    pattern = re.compile(r'^(src|tools)/.*\.(c|h|inc)$|^po/.*\.pot$')
    if rev:
        names = subprocess.run(
            ['git', '-C', repo, 'ls-tree', '-r', '--name-only', rev], capture_output=True, text=True, check=True
        ).stdout.split()
        for name in names:
            if pattern.match(name):
                blob = subprocess.run(
                    ['git', '-C', repo, 'show', f'{rev}:{name}'], capture_output=True, check=True
                ).stdout.decode('utf-8', 'replace')
                yield name, blob
    else:
        root = Path(repo)
        for p in sorted(root.rglob('*')):
            name = p.relative_to(root).as_posix()
            if p.is_file() and pattern.match(name):
                yield name, p.read_text('utf-8', 'replace')


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0], epilog=__doc__.split('\n\n', 1)[1],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('repo', help='a ScarletNX checkout')
    ap.add_argument('--rev', help='read this commit of it instead of the files on disk')
    ap.add_argument('--rule', choices=('vague', 'no-subject', 'long'), help='only this rule')
    ap.add_argument('--long', type=int, default=160, help='the length over which a message is long (160)')
    ap.add_argument('--all', action='store_true', help='every message found, with no rule')
    args = ap.parse_args()
    vague = 0
    for name, text in files(args.repo, args.rev):
        found = pot_messages(name, text) if name.endswith('.pot') else messages(name, text)
        for where, call, msg in found:
            if args.all:
                print(f'msg\t{where}\t{call}\t{msg}')
                continue
            for rule in rules(msg, args.long):
                if args.rule and rule != args.rule:
                    continue
                vague += rule == 'vague'
                print(f'{rule}\t{where}\t{call}\t{msg}')
    return 1 if vague else 0


if __name__ == '__main__':
    sys.exit(main())
