# CLAUDE.md

## Versions

- Before every commit and push, bump the version of each changed script that carries one: increment
  its patch number (`1.0.1` to `1.0.2`) exactly once per push, whatever the change, including
  documentation and comments.
- A script keeps its version in one place and prints it with `--version`. `Python/helper_llms.py`
  keeps it in `VERSION`.
- Check `git log` for the version last pushed, so a push that bundles several commits bumps it once.
