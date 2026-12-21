# uvup-all.sh Dependabot merge Implementation Plan

**Goal:** the run that merges the `uvup` pull requests also merges what Dependabot still has open.

**Architecture:** a fifth pass in `update/uvup-all.sh`, after the `uvup` merges, built on the same check polling, comment check and merge retries. Repositories run in parallel; pull requests within one run in turn.

**Tech Stack:** bash, git, gh; ShellCheck in CI.

**Spec:** `docs/superpowers/specs/2026-12-21-uvup-merge-dependabot-design.md`

## Global Constraints

- Never `--admin`; merge only the exact commit inspected (`--match-head-commit`).
- Failure to read pull requests or comments is reported, never taken as "none".
- ShellCheck-clean; layout matches the other passes.

## Review Focus

- Dependabot rebases a branch while its checks are awaited: not merged, left for the next run.
- The first merge in a repository makes the second conflict: noted, not a failure.
- GitHub has not worked out `mergeable` yet (`UNKNOWN`): ask again.
- An earlier pass left the repository dirty or off its default branch: left alone, with the reason.
- `gh` fails while listing: Needs help, not "none open".

### Task 1: The pass

**Files:** Modify `update/uvup-all.sh`

- [x] Share the wait, comment check and merge as `land_pr <dir> <url> [sha]`, which sets `outcome`.
- [x] `covered_by_default <repo> <default> <head>`: true when only `uv.lock` files change and each bump is on the default branch at that version or newer.
- [x] `dependabot_one <unit index>` writes a `number, outcome, detail, url, title` row per pull request; `show_dependabot` lays them out.
- [x] Totals, closing messages, `--help` and `--status` wording, README.

### Task 2: Prove it and release

- [x] Harness (stub `gh`, local bare remotes): green, red, commented, conflicting, covered, foreign commit, head moved, mirror, list failure, `--no-merge`.
- [x] ShellCheck clean; commit, pull request, merge once CI is green.
