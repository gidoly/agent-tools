# CLAUDE.md

Rules for an AI that works in agent-tools. README.md is the reference: this file says what to do and when.

- A new tool comes with its gate test, `tools/test-<name>.sh`, and its entry in `tools/README.md`.
- No path of your machine, no home folder: take it from a variable or an argument. No game's title, nickname or title
  ID anywhere: use its tag.
- A tool that times something takes the machine lock (`tools/lock.sh`) first, so it never runs inside another
  measurement.
- Run every test before a push: `for t in tools/test-*.sh; do bash "$t" || echo "FAILED: $t"; done`.
- One pull request per group of tools. It merges on green, by rebase.
