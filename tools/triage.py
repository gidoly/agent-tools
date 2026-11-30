#!/usr/bin/env python3
"""Puts triage labels and issue types on issues and PRs, and can run again without changing anything twice.

    tools/triage.py [--dry-run] [--repo OWNER/NAME] PLAN

A plan has one line per issue or PR; blank lines and lines starting with # are skipped:

    172 | Feature | priority: low, preview-effort: large
    163 | -       | kind: enhancement, priority: medium, preview-effort: large

The number, the issue type (- leaves it; a PR has none, so it takes -), then the labels, comma separated.
The plan is checked before anything is written: every label one the repo has (labels are never created
here), every type one of its issue types, a type only on an issue, each number once. One bad line and
nothing is written.

A label the item lacks is added; one it has stays, and nothing is removed. The type is set only on an
issue that has none: one a person chose is left. So a second run writes nothing.

--dry-run does the reads and the checks and prints what it would do, writing nothing.
Writes go through `gh` (its login); reads too, so it needs `gh auth status` to pass.
Exit: 0 all done, 1 a gh call failed, 2 the plan was refused.
"""
import json, re, subprocess, sys

REPO = "scarletnx/ScarletNX"


def gh(*args):
    p = subprocess.run(["gh", *args], capture_output=True, text=True)
    if p.returncode:
        raise RuntimeError(f"gh {' '.join(args[:3])}: {p.stderr.strip() or p.stdout.strip()}")
    return p.stdout


def parse(path):
    plan = []
    for at, line in enumerate(open(path, encoding="utf-8"), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = [x.strip() for x in line.split("|")]
        if len(parts) != 3 or not re.fullmatch(r"[1-9][0-9]*", parts[0]):
            raise ValueError(f"{path}:{at}: want NUMBER | TYPE or - | LABEL, LABEL...")
        labels = [x.strip() for x in parts[2].split(",") if x.strip()]
        plan.append({"at": f"{path}:{at}", "number": int(parts[0]),
                     "type": None if parts[1] == "-" else parts[1], "labels": labels})
    numbers = [p["number"] for p in plan]
    if len(set(numbers)) != len(numbers):
        raise ValueError(f"{path}: a number is there twice")
    return plan


def issue_type(owner, name, number):
    d = json.loads(gh("api", "graphql", "-f", "query=query($o:String!,$n:String!,$i:Int!){repository(owner:$o,"
                      "name:$n){issue(number:$i){id issueType{name}}}}", "-F", f"o={owner}", "-F", f"n={name}",
                      "-F", f"i={number}"))["data"]["repository"]["issue"]
    return d["id"], (d["issueType"] or {}).get("name")


def main(argv):
    dry, repo, paths = False, REPO, []
    it = iter(argv)
    for a in it:
        if a == "--dry-run":
            dry = True
        elif a == "--repo":
            repo = next(it, "")
        elif a in ("-h", "--help"):
            print(__doc__.strip())
            return 0
        elif a.startswith("-"):
            print(f"unknown option: {a}", file=sys.stderr)
            return 2
        else:
            paths.append(a)
    if len(paths) != 1 or "/" not in repo:
        print("usage: tools/triage.py [--dry-run] [--repo OWNER/NAME] PLAN (--help)", file=sys.stderr)
        return 2
    owner, name = repo.split("/", 1)
    try:
        plan = parse(paths[0])
    except (OSError, ValueError) as e:
        print(f"REFUSED: {e}", file=sys.stderr)
        return 2

    try:
        labels = {x["name"] for x in json.loads(gh("label", "list", "--repo", repo, "--limit", "500",
                                                   "--json", "name"))}
        types = {n["name"]: n["id"] for n in json.loads(gh(
            "api", "graphql", "-f", "query=query($o:String!,$n:String!){repository(owner:$o,name:$n)"
            "{issueTypes(first:50){nodes{id name}}}}", "-F", f"o={owner}", "-F", f"n={name}"))
            ["data"]["repository"]["issueTypes"]["nodes"]}
        items = {p["number"]: json.loads(gh("api", f"repos/{repo}/issues/{p['number']}")) for p in plan}
    except (RuntimeError, ValueError, KeyError, TypeError) as e:
        print(f"FAILED reading {repo}: {e}", file=sys.stderr)
        return 1

    for p in plan:
        missing = [x for x in p["labels"] if x not in labels]
        if missing:
            print(f"REFUSED: {p['at']}: {repo} has no label {', '.join(missing)}", file=sys.stderr)
            return 2
        if p["type"] and p["type"] not in types:
            print(f"REFUSED: {p['at']}: {repo} has no issue type {p['type']} ({', '.join(sorted(types))})",
                  file=sys.stderr)
            return 2
        if p["type"] and "pull_request" in items[p["number"]]:
            print(f"REFUSED: {p['at']}: #{p['number']} is a PR, which has no type: write -", file=sys.stderr)
            return 2

    rc = 0
    for p in plan:
        n, item = p["number"], items[p["number"]]
        kind = "PR" if "pull_request" in item else "issue"
        try:
            have = {x["name"] for x in item["labels"]}
            add = [x for x in p["labels"] if x not in have]
            set_to = None
            if p["type"]:
                issue_id, current = issue_type(owner, name, n)
                set_to = p["type"] if not current else None
                if current and current != p["type"]:
                    print(f"#{n}: keeps its type {current} (the plan says {p['type']})")
            if not add and not set_to:
                print(f"#{n}: nothing to do ({kind})")
                continue
            what = ", ".join(([f"labels {', '.join(add)}"] if add else []) + ([f"type {set_to}"] if set_to else []))
            if dry:
                print(f"#{n}: would add {what} ({kind})")
                continue
            if add:
                gh("api", "-X", "POST", f"repos/{repo}/issues/{n}/labels",
                   *sum((["-f", f"labels[]={x}"] for x in add), []))
            if set_to:
                gh("api", "graphql", "-f", "query=mutation($i:ID!,$t:ID!){updateIssueIssueType(input:{issueId:$i,"
                   "issueTypeId:$t}){issue{number}}}", "-F", f"i={issue_id}", "-F", f"t={types[set_to]}")
            print(f"#{n}: added {what} ({kind})")
        except (RuntimeError, ValueError, KeyError, TypeError) as e:
            print(f"FAILED #{n}: {e}", file=sys.stderr)
            rc = 1
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
