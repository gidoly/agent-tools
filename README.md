# agent-tools

Tools that ScarletNX's agents and developers share: game A/Bs, profiles, probe runs, the machine lock and code checks.
Each one runs on any machine that builds ScarletNX, and each has a gate test beside it.

## Layout

- `tools/<name>`: a tool, with `--help`.
- `tools/test-<name>.sh`: its gate test. It is deterministic, local and fast, and needs no GPU, no game and no network.
- `tools/README.md`: each tool's entry: its arguments, what it refuses, and its test.

## Rules

- **No machine in the code.** A path comes from a variable or an argument, never from a home folder. The build area
  is `SNX_AREA`.
- **No game names.** A game is named by its tag (ScarletNX's `tools/game_tag.py`), never by its title, nickname or
  title ID, in code, tests, commits and pull requests; a test that needs an ID-shaped name uses the made-up
  `0100aaaabbbb0000` (`tools/test-no-title-ids.sh` refuses any other). The tables of games a tool plays stay on each
  machine: this repository carries their format and an example.
- **Errors show.** A refused value is named with the one in effect. Nothing falls back quietly.
- **A fix ships its test**, which fails without the fix.

## Running the tests

```sh
for t in tools/test-*.sh; do bash "$t" || echo "FAILED: $t"; done
```

The CI runs the same on every pull request. A pull request merges on green, by rebase.

## License

GPL-3.0-or-later, as ScarletNX.
