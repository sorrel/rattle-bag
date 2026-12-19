# uvup-all.sh: test, then merge when green

## Intent

`uvup-all.sh` upgrades every uv project's `uv.lock` and opens a pull request,
then stops: merging was left to a person. The owner wants the whole round
trip done unattended: test the upgrade, commit it on a branch, push it as a
pull request, and merge it once every check is green. Anything that goes
wrong is left in place and listed as needing help.

## Goals

- Run each project's test suite locally on the upgraded lockfile before
  anything is committed.
- After the pull requests are open, wait for each one's checks, squash-merge
  the green ones and pull the default branch.
- A clear "Needs help" section listing each repository that failed, why, and
  where to look (log tail, local branch, or pull request link).

## Non-goals

- Merging Dependabot pull requests: still reported only.
- Writing tests for projects that lack them: such a repository is flagged as
  needing tests, and is not committed.

## Anti-goals

- Never merge a pull request with a failing, cancelled or still-pending check,
  and never bypass a ruleset (`--admin`).
- Never push a lockfile whose local tests failed.

## Approaches

1. **Local tests, then CI, then merge** (picked). Local tests catch a broken
   upgrade before it reaches GitHub; CI and the rulesets remain the gate for
   merging.
2. CI only. Simpler, but every broken upgrade becomes a red pull request, and
   the venv would sit on an untested lockfile.
3. Run the commands parsed out of each `tests.yml`. Most faithful to CI, but
   parsing YAML in bash is fragile, and some steps (apt-get) are CI-only.
   Kept in part: the `uv sync` flags are read from `tests.yml`, so
   mail-triage's `--all-extras` survives locally.

## Design

- Tests run after the upgrade in every mode that upgrades, and only when the
  lockfile changed: `uv sync <flags from tests.yml>`, then `uv run pytest -q`.
  A project without `tests/` is flagged "needs tests".
- A failing project is committed to the local `uvup` branch (not pushed), so
  the failure can be investigated with `git switch uvup`; the working tree
  goes back to the default branch and its lockfile.
- Merging is a second pass after all pull requests are open, so CI runs in
  every repository at once. Each pull request's checks are polled (every 20 s,
  up to 30 minutes) until none is pending. All passed or skipped: squash-merge
  with `--delete-branch`, retrying with growing waits while the rulesets still
  report it blocked, then pull and re-sync. Anything else: listed under
  Needs help with the link.
- `--no-merge` stops after opening the pull requests (the old behaviour).
