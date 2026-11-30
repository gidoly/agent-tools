#!/bin/bash
# Gate test for tools/triage.py: a fake gh on the PATH keeps a repo's labels, issue types, issues and PRs in a JSON
# file and logs every call, so nothing reaches the network. Checks the refusals (nothing written), --dry-run (nothing
# written), adding only the labels an item lacks, a type set only where there is none, a second run that writes
# nothing, and a failed call. TRIAGE=<edited copy> runs it against a mutant.
set -u -o pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
TOOL=${TRIAGE:-$HERE/triage.py}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
export FAKE_GH_STATE=$T/state.json FAKE_GH_LOG=$T/gh.log

cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env python3
import json, os, re, sys
a = sys.argv[1:]
st = json.load(open(os.environ["FAKE_GH_STATE"]))
write = "POST" in a or any("mutation" in x for x in a)
with open(os.environ["FAKE_GH_LOG"], "a") as f:
    f.write(("WRITE " if write else "READ ") + json.dumps(a) + "\n")
fail = os.environ.get("FAKE_GH_FAIL")
if fail and fail in " ".join(a):
    sys.exit("fake gh: injected failure")
def opt(name):
    return [a[i + 1] for i, x in enumerate(a[:-1]) if x == name]
def item(n):
    return next(i for i in st["items"] if i["number"] == int(n))
def save():
    json.dump(st, open(os.environ["FAKE_GH_STATE"], "w"))
if a[:2] == ["label", "list"]:
    print(json.dumps([{"name": n} for n in st["labels"]]))
elif a[:1] == ["api"] and a[1] != "graphql" and "POST" not in a:
    i = item(re.search(r"/issues/(\d+)$", a[1]).group(1))
    out = {"number": i["number"], "labels": [{"name": n} for n in i["labels"]]}
    if i["pr"]:
        out["pull_request"] = {"url": "x"}
    print(json.dumps(out))
elif a[:1] == ["api"] and "POST" in a:
    i = item(re.search(r"/issues/(\d+)/labels$", a[3]).group(1))
    i["labels"] += [x[len("labels[]="):] for x in opt("-f") if x[len("labels[]="):] not in i["labels"]]
    save()
    print("[]")
elif a[:2] == ["api", "graphql"]:
    q = opt("-f")[0]
    F = dict(x.split("=", 1) for x in opt("-F"))
    if "issueTypes" in q:
        print(json.dumps({"data": {"repository": {"issueTypes": {"nodes": [{"id": "T_" + t, "name": t}
                                                                            for t in st["types"]]}}}}))
    elif "updateIssueIssueType" in q:
        i = item(F["i"][2:])
        i["type"] = F["t"][2:]
        save()
        print("{}")
    else:
        i = item(F["i"])
        t = {"name": i["type"]} if i["type"] else None
        print(json.dumps({"data": {"repository": {"issue": {"id": f"I_{i['number']}", "issueType": t}}}}))
else:
    sys.exit(f"fake gh: unexpected call {a}")
EOF
chmod +x "$T/bin/gh"
export PATH=$T/bin:$PATH

fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; printf "     %s\n" "rc=$rc" "$out" | head -5; fails=$((fails + 1)); fi; }
fresh() {
    printf '%s' '{"labels": ["priority: low", "preview-effort: small", "kind: bug", "good first issue"],
"types": ["Bug", "Task", "Feature"],
"items": [{"number": 7, "pr": false, "labels": [], "type": null},
          {"number": 8, "pr": false, "labels": ["priority: low"], "type": "Bug"},
          {"number": 9, "pr": true, "labels": [], "type": null}]}' > "$FAKE_GH_STATE"
    : > "$FAKE_GH_LOG"
}
plan() { printf '%s\n' "$@" > "$T/plan"; }
run() { out=$(python3 "$TOOL" --repo o/r "$@" "$T/plan" 2>&1); rc=$?; }
writes() { grep -c '^WRITE' "$FAKE_GH_LOG"; }
state() { python3 -c "import json,sys; st=json.load(open('$FAKE_GH_STATE')); print(eval(sys.argv[1]))" "$1"; }

# what the items hold after the plan below
I7="(['good first issue', 'preview-effort: small', 'priority: low'], 'Task')"
I8="(['priority: low', 'kind: bug'], 'Bug')"
P9="['kind: bug', 'priority: low']"
GOOD=('# a comment, and a blank line next' ''
      '7 | Task | priority: low, preview-effort: small, good first issue'
      '8 | Feature | priority: low, kind: bug'
      '9 | - | kind: bug, priority: low')

# refusals: exit 2 and no write
for bad in label type pr-type shape dup; do
    fresh
    case $bad in
        label)   plan "${GOOD[@]}" '7 | - | priority: whenever' ;;
        type)    plan '7 | Epic | priority: low' ;;
        pr-type) plan '9 | Task | priority: low' ;;
        shape)   plan '7 priority: low' ;;
        dup)     plan '7 | - | priority: low' '7 | - | kind: bug' ;;
    esac
    run
    check "refuses a plan ($bad): exit 2, nothing written" \
        '[ $rc -eq 2 ] && [ "$(writes)" -eq 0 ] && grep -q REFUSED <<<"$out"'
done

# --dry-run reads, says what it would do, writes nothing
fresh
plan "${GOOD[@]}"
run --dry-run
check "--dry-run writes nothing" '[ $rc -eq 0 ] && [ "$(writes)" -eq 0 ]'
check "--dry-run names what it would add" \
    'grep -q "#7: would add labels priority: low, preview-effort: small, good first issue, type Task (issue)" <<<"$out"'
check "--dry-run says a PR is one" 'grep -q "#9: would add labels kind: bug, priority: low (PR)" <<<"$out"'

# the run: missing labels added, nothing removed, the type set only where there was none
run
check "applies the plan" '[ $rc -eq 0 ]'
check "issue 7: its labels and type" \
    '[ "$(state "sorted(st[\"items\"][0][\"labels\"]), st[\"items\"][0][\"type\"]")" = "$I7" ]'
check "issue 8: the missing label added, its own type kept" \
    '[ "$(state "st[\"items\"][1][\"labels\"], st[\"items\"][1][\"type\"]")" = "$I8" ] && grep -q "#8: keeps its type Bug" <<<"$out"'
check "PR 9: labels through the issues API, no type asked" \
    '[ "$(state "st[\"items\"][2][\"labels\"]")" = "$P9" ] && ! grep -q "i=9" "$FAKE_GH_LOG"'
check "one label call per item that lacked any, one type call" \
    '[ "$(grep -c POST "$FAKE_GH_LOG")" -eq 3 ] && [ "$(grep -c updateIssueIssueType "$FAKE_GH_LOG")" -eq 1 ]'

# a second run writes nothing
: > "$FAKE_GH_LOG"
run
check "a second run writes nothing" \
    '[ $rc -eq 0 ] && [ "$(writes)" -eq 0 ] && [ "$(grep -c "nothing to do" <<<"$out")" -eq 3 ]'

# a failed write: exit 1, the others still done
fresh
plan "${GOOD[@]}"
FAKE_GH_FAIL='issues/7/labels' run
check "a failed call: exit 1, the other items done" \
    '[ $rc -eq 1 ] && grep -q "FAILED #7" <<<"$out" && [ "$(state "st[\"items\"][2][\"labels\"]")" = "$P9" ]'

# a failed read: exit 1, nothing written
fresh
FAKE_GH_FAIL='label list' run
check "a failed read: exit 1, nothing written" '[ $rc -eq 1 ] && [ "$(writes)" -eq 0 ]'

[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
