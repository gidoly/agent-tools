#!/bin/bash
# Gate test of tools/gh-activity.py: a fake gh answers an org of an owner, an active member, a quiet member with write,
# a quiet member with read and a quiet outside collaborator with write; checks the verdicts, what --apply changes and
# writes, what --restore gives back, and that a failed call stops the run. No network, about a second.
set -u
here=$(cd "$(dirname "$0")" && pwd)
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mkdir -p "$t/bin"
cat > "$t/bin/gh" <<'PY'
#!/usr/bin/env python3
# the fake: answers by path, logs every call (method path fields) to $GH_LOG; $GH_FAIL names a path that fails
import json, os, sys
a = sys.argv[1:]
assert a[0] == "api"; a = a[1:]
method, path, fields, jq = "GET", None, [], None
i = 0
while i < len(a):
    if a[i] == "-X": method = a[i + 1]; i += 2
    elif a[i] == "-f": fields.append(a[i + 1]); i += 2
    elif a[i] == "--jq": jq = a[i + 1]; i += 2
    elif a[i] == "--paginate": i += 1
    else: path = a[i]; i += 1
with open(os.environ["GH_LOG"], "a") as f:
    f.write(f"{method} {path} {' '.join(fields)}\n".rstrip() + "\n")
if os.environ.get("GH_FAIL") and os.environ["GH_FAIL"] in path:
    sys.stderr.write("HTTP 502: Bad Gateway\n"); sys.exit(1)
o = "acme"
data = {
    f"orgs/{o}/members?role=admin&per_page=100": [{"login": "boss"}],
    f"orgs/{o}/members?role=member&per_page=100": [{"login": "active1"}, {"login": "quietw"}, {"login": "quietr"}],
    f"orgs/{o}/outside_collaborators?per_page=100": [{"login": "quieto"}],
    f"orgs/{o}/repos?per_page=100": [{"name": "r1"}, {"name": "old", "archived": True}],
    f"repos/{o}/r1/collaborators?affiliation=direct&per_page=100":
        [{"login": "boss", "role_name": "admin"}, {"login": "quietw", "role_name": "write"},
         {"login": "quieto", "role_name": "write"}, {"login": "active1", "role_name": "write"}],
    f"orgs/{o}/teams?per_page=100": [],
}
out = None
if method == "GET":
    if path in data: out = data[path]
    elif "/commits?author=active1" in path: out = [{"commit": {"author": {"date": "2026-11-05T10:00:00Z"}}}]
    elif "/commits?" in path or "/issues?" in path: out = []
    else: sys.stderr.write(f"HTTP 404: no fake for {path}\n"); sys.exit(1)
elif method == "DELETE" and path.endswith("/memberships/quieto"):
    sys.stderr.write("HTTP 404: Not Found\n"); sys.exit(1)
else:
    out = {}
if jq == ".[] | tojson":
    for e in out: print(json.dumps(e))
else:
    print(json.dumps(out))
PY
chmod +x "$t/bin/gh"
run() { PATH="$t/bin:$PATH" GH_LOG="$t/log" python3 "$here/gh-activity.py" --org acme --days 30 --today 2026-11-11 "$@"; }

: > "$t/log"; out=$(run 2>&1); rc=$?
check "list: exits 0" '[ $rc -eq 0 ]'
check "list: the owner, quiet, is the owner's call" 'grep -qE "^boss +owner +admin .*quiet, owner: the owner.s call" <<<"$out"'
check "list: a commit in the window is active" 'grep -qE "^active1 .* last 2026-11-05 .*active$" <<<"$out"'
check "list: a quiet member with write goes to read" 'grep -qE "^quietw +member +write .*quiet, goes to read" <<<"$out"'
check "list: a quiet member with read stays" 'grep -qE "^quietr +member +read .*quiet, already read" <<<"$out"'
check "list: a quiet outside collaborator with write goes to read" 'grep -qE "^quieto +outside +write .*quiet, goes to read" <<<"$out"'
check "list: the window starts 30 days back" 'grep -q "since=2026-10-12T00:00:00Z" "$t/log"'
check "list: an archived repository is not read" '! grep -q "repos/acme/old/" "$t/log"'
check "list: writes nothing" '! grep -qE "^(PUT|POST|DELETE)" "$t/log"'

: > "$t/log"; out=$(run --apply "$t/saved" 2>&1); rc=$?
f="$t/saved/inactive-20261111.json"
check "apply: exits 0 and names who moved" '[ $rc -eq 0 ] && grep -q "moved to read and the team inactive: quieto, quietw" <<<"$out"'
check "apply: the quiet ones down to read" 'grep -qx "PUT repos/acme/r1/collaborators/quietw permission=pull" "$t/log" && grep -qx "PUT repos/acme/r1/collaborators/quieto permission=pull" "$t/log"'
check "apply: nobody active, owner or read is touched" '! grep -qE "collaborators/(boss|active1|quietr)" <<<"$(grep -E "^PUT" "$t/log")"'
check "apply: the team made, the member in it, the outsider not" 'grep -q "^POST orgs/acme/teams name=inactive" "$t/log" && grep -qx "PUT orgs/acme/teams/inactive/memberships/quietw role=member" "$t/log" && ! grep -q "memberships/quieto" "$t/log"'
check "apply: what they had, saved" '[ "$(python3 -c "import json,sys; print(sorted((d[\"login\"], d[\"grants\"][\"r1\"]) for d in json.load(open(sys.argv[1]))))" "$f")" = "[('"'"'quieto'"'"', '"'"'write'"'"'), ('"'"'quietw'"'"', '"'"'write'"'"')]" ]'

: > "$t/log"; out=$(PATH="$t/bin:$PATH" GH_LOG="$t/log" python3 "$here/gh-activity.py" --org acme --restore "$f" 2>&1); rc=$?
check "restore: write given back to both" '[ $rc -eq 0 ] && grep -qx "PUT repos/acme/r1/collaborators/quietw permission=push" "$t/log" && grep -qx "PUT repos/acme/r1/collaborators/quieto permission=push" "$t/log"'
check "restore: out of the team; an outsider who was never in it is no error" 'grep -qx "DELETE orgs/acme/teams/inactive/memberships/quietw" "$t/log" && grep -q "quieto: given back r1 write" <<<"$out"'

: > "$t/log"; out=$(GH_FAIL="repos/acme/r1/collaborators" run 2>&1); rc=$?
check "a failed call stops the run with gh's message" '[ $rc -eq 1 ] && grep -q "gh-activity: gh api repos/acme/r1/collaborators?affiliation=direct&per_page=100: HTTP 502: Bad Gateway" <<<"$out"'
out=$(run --days 0 2>&1); rc=$?
check "--days 0 is refused" '[ $rc -eq 2 ] && grep -q "days 0: a number of days from 1" <<<"$out"'

if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
