#!/usr/bin/env python3
"""Gives each commit of a branch, after a rebase or a regrouping, the date its patch last changed.

    tools/patch-dates.py [--dry-run] [--repo DIR] [--rebased-by "NAME <EMAIL>"] [--from OLD] BASE BRANCH...

Upstream merges our branches with a merge commit, so each commit keeps its own dates in main's history.
A rebase sets every committer date to the time of the rebase. This puts back, for each commit in
BASE..BRANCH, the committer date of the oldest version of that same fix (the same Change-Id trailer,
found in any ref or reflog) whose change is the same: the same added and removed lines, context aside.
A clean rebase or cherry-pick keeps the date; a conflict resolved by hand or an amend that changed a
line is a change, and keeps its own date. The author date is the first version's by the same author: a
rebase keeps it, but a `git commit` at one of its stops writes the time of the stop. Author name and
email, the committer, the tree and the message stay exactly as they are, and the branch is rewritten
from the first commit whose dates or parent changed. A commit without a Change-Id is left as it is, with a note.
Merge commits in the range are refused. The branch may be checked out: its tree does not change.

--rebased-by adds the trailer `Rebased-by: NAME <EMAIL>` to every commit of the range that lacks it:
before the first Signed-off-by when the message ends in trailers, else as a last paragraph of its own
(another author's commit with no trailers). It is plumbing, so the commit-msg hook does not run.

--from OLD, for someone else's branch rebased as little as can be: OLD is the branch before
the rebase. Each commit is matched to the one it came from in OLD (the same author, author date and subject) and
gets that commit's committer name, email and date and its message, byte for byte. Only a commit whose change
differs from its original (a conflict resolved, a part main already has taken out) gets --rebased-by's trailer.
OLD may hold copies of one commit (a branch rebased and merged in again: the same author, author date and subject):
a commit takes the oldest copy whose change is its own, the one a plain rebase keeps while the later ones fall
empty, or with none the newest copy, the last version OLD carried; the report names the copy and why.
A commit with no original in OLD stops it.
"""
import datetime, hashlib, os, re, subprocess, sys

def run(repo, *args, input=None, env=None):
    p = subprocess.run(["git", "-C", repo, *args], input=input, capture_output=True, env=env)
    if p.returncode:
        sys.exit(f"git {' '.join(args)}: {p.stderr.decode(errors='replace').strip()}")
    return p.stdout

def text(repo, *args):
    return run(repo, *args).decode("utf-8", errors="surrogateescape").rstrip("\n")

def change_key(repo, c):
    """the added and removed lines of c against its first parent, without context or headers"""
    diff = run(repo, "diff-tree", "-p", "--no-color", "--no-renames", "--no-ext-diff", "-U0", "--root", c)
    lines = [l for l in diff.split(b"\n")
             if (l.startswith(b"+") or l.startswith(b"-")) and not l.startswith((b"+++ ", b"--- "))]
    # which file each line belongs to matters too
    files = text(repo, "diff-tree", "--no-commit-id", "--name-only", "-r", "--no-renames", "--root", c)
    return hashlib.sha1(files.encode() + b"\0" + b"\n".join(lines)).hexdigest()

def change_id(repo, c):
    ids = re.findall(r"^Change-Id: (I[0-9a-f]{40})$", text(repo, "log", "-1", "--format=%B", c), re.M)
    return ids[-1] if ids else None

TRAILER = re.compile(rb"^[A-Za-z0-9-]+: \S")

def add_trailer(message, line):
    """message with the trailer line: before the sign-offs of a trailer paragraph, or as a new one"""
    if line in message.split(b"\n"):
        return message
    body = message.rstrip(b"\n")
    paras = body.split(b"\n\n")
    last = paras[-1].split(b"\n")
    if len(paras) > 1 and all(TRAILER.match(l) for l in last):
        signs = [i for i, l in enumerate(last) if l.startswith(b"Signed-off-by: ")]
        at = signs[0] if signs else len(last)
        paras[-1] = b"\n".join(last[:at] + [line] + last[at:])
    else:
        paras.append(line)
    return b"\n\n".join(paras) + b"\n"

def main():
    args = sys.argv[1:]
    if "-h" in args or "--help" in args:
        print(__doc__.strip())
        return
    dry = "--dry-run" in args
    args = [a for a in args if a != "--dry-run"]
    repo = "."
    rebased_by = None
    if "--rebased-by" in args:
        i = args.index("--rebased-by")
        rebased_by = b"Rebased-by: " + args[i + 1].encode()
        del args[i:i + 2]
    old = None
    if "--from" in args:
        i = args.index("--from")
        old = args[i + 1]
        del args[i:i + 2]
    if "--repo" in args:
        i = args.index("--repo")
        repo = args[i + 1]
        del args[i:i + 2]
    if len(args) < 2:
        sys.exit(__doc__.split("\n\n")[1].strip())
    base, branches = args[0], args[1:]
    versions_cache = {}
    for br in branches:
        ref = f"refs/heads/{br}"
        old_tip = text(repo, "rev-parse", "--verify", ref)
        commits = text(repo, "rev-list", "--reverse", "--topo-order", f"{base}..{ref}").split()
        if text(repo, "rev-list", "--merges", f"{base}..{ref}"):
            sys.exit(f"{br}: merge commits in {base}..{br}, not rewritten")
        parent = text(repo, "rev-parse", f"{commits[0]}^") if commits else None
        changed = False
        originals = {}  # author, author date and subject: OLD's commits with them, oldest committer date first
        if old:
            for o in text(repo, "rev-list", "--no-merges", "--reverse", "--topo-order", old, "--not", base).split():
                key, ct = text(repo, "log", "-1", "--format=%an%x00%ae%x00%ad%x00%s%x01%ct", "--date=raw",
                               o).split("\1")
                originals.setdefault(key, []).append((int(ct), o))
            for copies in originals.values():
                copies.sort(key=lambda x: x[0])
        print(f"== {br} ({len(commits)} commit(s) on {base})")
        for c in commits:
            fields = text(repo, "log", "-1", "--format=%an%x00%ae%x00%ad%x00%cn%x00%ce%x00%cd%x00%s",
                          "--date=raw", c).split("\0")
            an, ae, ad, cn, ce, cd, subject = fields
            cid = None if old else change_id(repo, c)
            authored = ad
            date, why = cd, "no Change-Id: left as it is"
            orig = None
            if old:
                copies = originals.get("\0".join([an, ae, ad, subject]))
                if not copies:
                    sys.exit(f"{br}: {c[:7]} ({subject[:50]}) has no original in {old}")
                if len(copies) == 1:
                    orig = copies[0][1]
                    why = f"as {orig[:7]}"
                else:
                    mine = change_key(repo, c)
                    same = [o for _, o in copies if change_key(repo, o) == mine]
                    names = " ".join(o[:7] for _, o in copies)
                    if same:
                        orig = same[0]
                        why = f"as {orig[:7]}, the oldest of the copies {names} with its change"
                    else:
                        orig = copies[-1][1]
                        why = f"as {orig[:7]}, the newest of the copies {names}, none with its change"
                cn, ce, date = text(repo, "log", "-1", "--format=%cn%x00%ce%x00%cd", "--date=raw", orig).split("\0")
            elif cid:
                if cid not in versions_cache:
                    vs = text(repo, "rev-list", "--all", "--reflog", "--fixed-strings",
                              f"--grep=Change-Id: {cid}").split()
                    versions_cache[cid] = [(v, change_key(repo, v), *text(
                        repo, "log", "-1", "--format=%cd%x00%an%x00%ae%x00%ad", "--date=raw", v).split("\0"))
                        for v in vs]
                key = change_key(repo, c)
                same = [(int(d.split()[0]), d, v) for v, k, d, *_ in versions_cache[cid] if k == key]
                same.append((int(cd.split()[0]), cd, c))
                _, date, src = min(same)
                why = "its own change" if src == c else f"as {src[:7]}, the same change"
                mine = [(int(d.split()[0]), d, v) for v, _, _, a, e, d in versions_cache[cid] if (a, e) == (an, ae)]
                first = min(mine + [(int(ad.split()[0]), ad, c)])
                if first[1] != ad:
                    ad = first[1]
                    why += f", author date as {first[2][:7]}"
            raw = run(repo, "cat-file", "commit", c)
            old_message = raw.split(b"\n\n", 1)[1] if b"\n\n" in raw else b""
            if orig:
                oraw = run(repo, "cat-file", "commit", orig)
                message = oraw.split(b"\n\n", 1)[1] if b"\n\n" in oraw else b""
                if change_key(repo, c) != change_key(repo, orig):
                    why += ", its change differs"
                    if rebased_by:
                        message = add_trailer(message, rebased_by)
                        why += ": Rebased-by added"
            else:
                message = add_trailer(old_message, rebased_by) if rebased_by else old_message
                if message != old_message:
                    why += ", Rebased-by added"
            same_committer = text(repo, "log", "-1", "--format=%cn%x00%ce", c) == f"{cn}\0{ce}"
            if (date != cd or ad != authored or text(repo, "rev-parse", f"{c}^") != parent or message != old_message
                    or not same_committer):
                changed = True
            if changed:
                env = dict(os.environ, GIT_AUTHOR_NAME=an, GIT_AUTHOR_EMAIL=ae, GIT_AUTHOR_DATE=ad,
                           GIT_COMMITTER_NAME=cn, GIT_COMMITTER_EMAIL=ce, GIT_COMMITTER_DATE=date)
                tree = text(repo, "rev-parse", f"{c}^{{tree}}")
                new = run(repo, "commit-tree", "--no-gpg-sign", tree, "-p", parent, input=message,
                          env=env).decode().strip() if not dry else c
            else:
                new = c
            print(f"  {c[:7]} -> {new[:7]}  {fmt(cd)} -> {fmt(date)}  {why}  | {subject[:60]}")
            parent = new
        if changed and not dry:
            run(repo, "update-ref", "-m", "patch-dates: committer date of the last change", ref, parent, old_tip)
            print(f"  {br}: {old_tip[:7]} -> {parent[:7]}")
        elif not changed:
            print(f"  {br}: nothing to change")
        else:
            print(f"  {br}: dry run, not rewritten")

def fmt(raw):
    """a raw date (seconds and zone) as the local time git would print"""
    secs, zone = raw.split()
    sign = -1 if zone[0] == "-" else 1
    off = sign * (int(zone[1:3]) * 3600 + int(zone[3:5]) * 60)
    t = datetime.datetime.fromtimestamp(int(secs), datetime.timezone(datetime.timedelta(seconds=off)))
    return t.strftime("%Y-%m-%d %H:%M:%S")

if __name__ == "__main__":
    main()
