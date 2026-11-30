#!/usr/bin/env bash
# Gate test of tools/doc-index.py: the index under the title, GitHub's anchors (punctuation, a repeated heading, code
# fences), a second run changing nothing, --check, and a short document left without one.
set -euo pipefail
tool=$(cd "$(dirname "$0")" && pwd)/doc-index.py
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() {
    echo "FAIL: $1" >&2
    exit 1
}

cat >"$work/doc.md" <<'EOF'
<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Title

Intro.

## First thing
text
### A `code` part
```sh
## not a heading
```
## Extract → AOT → run
## First thing
### Sub, with: punctuation!
EOF
cat >"$work/want.md" <<'EOF'
<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Title

## Index

* [First thing](#first-thing)
  * [A `code` part](#a-code-part)
* [Extract → AOT → run](#extract--aot--run)
* [First thing](#first-thing-1)
  * [Sub, with: punctuation!](#sub-with-punctuation)

Intro.

## First thing
text
### A `code` part
```sh
## not a heading
```
## Extract → AOT → run
## First thing
### Sub, with: punctuation!
EOF

python3 -I "$tool" --check "$work/doc.md" >/dev/null && fail "--check passed a document without its index"
python3 -I "$tool" "$work/doc.md" >/dev/null
diff -u "$work/want.md" "$work/doc.md" || fail "the index is not the one GitHub's anchors give"
[ -z "$(python3 -I "$tool" "$work/doc.md")" ] || fail "a second run changed the document"
python3 -I "$tool" --check "$work/doc.md" || fail "--check failed an index that is up to date"

# a heading renamed: the index is stale until written again
sed -i 's/^## Extract → AOT → run$/## Extract and run/' "$work/doc.md"
python3 -I "$tool" --check "$work/doc.md" >/dev/null && fail "--check passed a stale index"
python3 -I "$tool" "$work/doc.md" >/dev/null
grep -qxF '* [Extract and run](#extract-and-run)' "$work/doc.md" || fail "the renamed heading is not in the index"
[ "$(grep -c '^## Index$' "$work/doc.md")" = 1 ] || fail "the index was not replaced"

# two sections are too few: none written, and one already there removed
printf '# Short\n\n## One\n\n## Two\n' >"$work/short.md"
cp "$work/short.md" "$work/short-want.md"
python3 -I "$tool" "$work/short.md" >/dev/null
cmp -s "$work/short.md" "$work/short-want.md" || fail "a short document got an index"
printf '# Short\n\n## Index\n\n* [One](#one)\n\n## One\n\n## Two\n' >"$work/short.md"
python3 -I "$tool" "$work/short.md" >/dev/null
grep -q '^## Index' "$work/short.md" && fail "a short document kept its index"

# a section named index, with text of its own, stays a section and is listed as GitHub numbers it
printf '# Suites\n\nThe intro.\n\n## clear\n\nA.\n\n## index\n\nEight cases.\n\n## fill\n\nB.\n' >"$work/named.md"
python3 -I "$tool" "$work/named.md" >/dev/null
grep -qxF '* [index](#index-1)' "$work/named.md" || fail "the section named index is not in the index"
grep -qxF 'Eight cases.' "$work/named.md" || fail "the section named index lost its text"
[ -z "$(python3 -I "$tool" "$work/named.md")" ] || fail "a second run changed a document with a section named index"

echo "doc-index: index under the title with GitHub's anchors, stable on a second run, --check, short documents left alone, a section named index kept"
