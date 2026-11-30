#!/usr/bin/env python3
"""Who in a GitHub organization has gone quiet, and their write taken back while they are.

  tools/gh-activity.py [--org ORG] [--days N]                 the list: each owner, member and outside collaborator,
                                                               their highest repository permission, their last commit and
                                                               last issue or pull request in the org's repositories, and
                                                               a verdict
  tools/gh-activity.py [--org ORG] [--days N] --apply DIR     also moves each quiet one with more than read (owners never)
                                                               down to read in every repository that grants them more, adds
                                                               them to the org's team "inactive", and writes what they had
                                                               to DIR/inactive-<date>.json
  tools/gh-activity.py --org ORG --restore FILE               gives back what such a file says they had, and takes them out
                                                               of the team

Quiet: no commit and no issue or pull request opened or updated in any of the org's repositories for N days (30 by
default). Reviews and comments on someone else's pull request do not count. Owners are listed with "owner: the owner's
call" and never changed. Every GitHub call goes through `gh api` (gh's login, admin:org for --apply); a call that fails
stops the run with gh's message. Exit: 0 done, 1 a call failed, 2 usage.
"""
import argparse
import datetime
import json
import os
import subprocess
import sys

RANK = {"read": 0, "triage": 1, "write": 2, "maintain": 3, "admin": 4}
API_PERM = {"read": "pull", "triage": "triage", "write": "push", "maintain": "maintain", "admin": "admin"}


class GhError(Exception):
    pass


def gh(path, method="GET", fields=None):
    cmd = ["gh", "api", "-X", method, path]
    for k, v in (fields or {}).items():
        cmd += ["-f", f"{k}={v}"]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        raise GhError(f"gh api -X {method} {path}: {(r.stderr or r.stdout).strip()}")
    out = r.stdout.strip()
    return json.loads(out) if out else None


def gh_list(path):
    """every element of a listing, all its pages: one JSON object a line, so pages need no joining"""
    r = subprocess.run(["gh", "api", "--paginate", path, "--jq", ".[] | tojson"], capture_output=True, text=True)
    if r.returncode:
        raise GhError(f"gh api {path}: {(r.stderr or r.stdout).strip()}")
    return [json.loads(line) for line in r.stdout.splitlines() if line.strip()]


def people(org):
    """{login: kind} with kind owner, member or outside"""
    who = {}
    for login in [m["login"] for m in gh_list(f"orgs/{org}/members?role=admin&per_page=100")]:
        who[login] = "owner"
    for m in gh_list(f"orgs/{org}/members?role=member&per_page=100"):
        who.setdefault(m["login"], "member")
    for m in gh_list(f"orgs/{org}/outside_collaborators?per_page=100"):
        who.setdefault(m["login"], "outside")
    return who


def grants(org, repos):
    """{login: {repo: role}}: the direct grants of each repository, above the org's base"""
    g = {}
    for repo in repos:
        for c in gh_list(f"repos/{org}/{repo}/collaborators?affiliation=direct&per_page=100"):
            g.setdefault(c["login"], {})[repo] = c.get("role_name", "read")
    return g


def last_activity(org, repos, login, since):
    """the newest date (YYYY-MM-DD) of a commit, or an issue or pull request opened or updated, since `since`; "" for
    none"""
    newest = ""
    for repo in repos:
        for c in gh(f"repos/{org}/{repo}/commits?author={login}&since={since}&per_page=1") or []:
            d = c["commit"]["author"]["date"][:10]
            newest = max(newest, d)
        for i in gh(f"repos/{org}/{repo}/issues?creator={login}&since={since}&state=all&per_page=1") or []:
            newest = max(newest, i["updated_at"][:10])
    return newest


def survey(org, days, today):
    since = (today - datetime.timedelta(days=days)).strftime("%Y-%m-%dT00:00:00Z")
    repos = [r["name"] for r in gh_list(f"orgs/{org}/repos?per_page=100") if not r.get("archived")]
    who = people(org)
    g = grants(org, repos)
    rows = []
    for login in sorted(who, key=str.lower):
        top = max([RANK[r] for r in g.get(login, {}).values()] + [0])
        top_name = next(n for n, v in RANK.items() if v == top)
        last = last_activity(org, repos, login, since)
        if last:
            verdict = "active"
        elif who[login] == "owner":
            verdict = "quiet, owner: the owner's call"
        elif top > RANK["read"]:
            verdict = "quiet, goes to read"
        else:
            verdict = "quiet, already read"
        rows.append({"login": login, "kind": who[login], "top": "admin" if who[login] == "owner" else top_name,
                     "last": last or f"none in {days} days", "verdict": verdict, "grants": g.get(login, {})})
    return rows


def ensure_team(org):
    teams = gh_list(f"orgs/{org}/teams?per_page=100")
    if not any(t["slug"] == "inactive" for t in teams):
        gh(f"orgs/{org}/teams", "POST", {"name": "inactive", "privacy": "closed",
                                          "description": "No commit, issue or pull request for a while: read only"})


def apply(org, rows, out_dir, today):
    moved = [r for r in rows if r["verdict"] == "quiet, goes to read"]
    os.makedirs(out_dir, exist_ok=True)
    path = os.path.join(out_dir, f"inactive-{today:%Y%m%d}.json")
    with open(path, "w") as f:
        json.dump([{"login": r["login"], "grants": r["grants"]} for r in moved], f, indent=1)
    if moved:
        ensure_team(org)
    for r in moved:
        for repo, role in r["grants"].items():
            if RANK.get(role, 0) > RANK["read"]:
                gh(f"repos/{org}/{repo}/collaborators/{r['login']}", "PUT", {"permission": "pull"})
        if r["kind"] != "outside":
            gh(f"orgs/{org}/teams/inactive/memberships/{r['login']}", "PUT", {"role": "member"})
    return path, moved


def restore(org, path):
    with open(path) as f:
        saved = json.load(f)
    for s in saved:
        for repo, role in s["grants"].items():
            gh(f"repos/{org}/{repo}/collaborators/{s['login']}", "PUT", {"permission": API_PERM.get(role, role)})
        try:
            gh(f"orgs/{org}/teams/inactive/memberships/{s['login']}", "DELETE")
        except GhError as e:
            if "404" not in str(e):  # not in the team (an outside collaborator): nothing to take out
                raise
    return saved


def main():
    a = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument("--org", default="scarletnx")
    a.add_argument("--days", type=int, default=30)
    a.add_argument("--apply", metavar="DIR")
    a.add_argument("--restore", metavar="FILE")
    a.add_argument("--today", help=argparse.SUPPRESS)  # tests: YYYY-MM-DD
    o = a.parse_args()
    if o.days < 1:
        a.error(f"--days {o.days}: a number of days from 1")
    if o.apply and o.restore:
        a.error("--apply and --restore: one at a time")
    today = datetime.datetime.strptime(o.today, "%Y-%m-%d") if o.today else datetime.datetime.now(datetime.timezone.utc)
    try:
        if o.restore:
            for s in restore(o.org, o.restore):
                print(f"{s['login']}: given back {', '.join(f'{k} {v}' for k, v in s['grants'].items()) or 'nothing'}")
            return 0
        rows = survey(o.org, o.days, today)
        w = max(len(r["login"]) for r in rows) if rows else 5
        for r in rows:
            print(f"{r['login']:<{w}}  {r['kind']:<7}  {r['top']:<8}  last {r['last']:<16}  {r['verdict']}")
        if o.apply:
            path, moved = apply(o.org, rows, o.apply, today)
            print(f"moved to read and the team inactive: {', '.join(r['login'] for r in moved) or 'nobody'}; "
                  f"what they had: {path}")
        return 0
    except GhError as e:
        print(f"gh-activity: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
