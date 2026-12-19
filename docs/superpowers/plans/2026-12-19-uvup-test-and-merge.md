# uvup-all.sh test-and-merge Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `uvup-all.sh` tests each upgraded lockfile, opens pull requests only for green upgrades, then merges each pull request whose checks all pass.

**Architecture:** One bash script, `update/uvup-all.sh`. The per-repository loop gains a test step between upgrade and commit; a second loop after it polls checks and merges. Verified by a scratch harness: a temporary folder holding a uv project in a git repository with a local bare remote, and a stub `gh` on `PATH`.

**Tech Stack:** bash, uv, git, gh; ShellCheck in CI.

**Spec:** `docs/superpowers/specs/2026-12-19-uvup-test-and-merge-design.md`

## Global Constraints

- One blank line before and after all output (`echo; trap echo EXIT` already in place).
- Colour only on a terminal; widths measured on plain text.
- Never `gh pr merge --admin`; never merge Dependabot pull requests.
- Poll checks every 20 s, give up after 30 minutes.
- ShellCheck-clean.

## Review Focus

- A pull request with no checks yet reported right after creation: treat as pending, not as passed.
- A repository with several uv projects: every member is tested; one failure stops the whole repository.
- A merge refused because the rulesets still evaluate: retry with growing waits (30, 60, 120 s), then Needs help.
- `--no-pr`: tests still run, nothing is committed.
- A test failure must leave the default branch clean, so the next run can proceed.

---

### Task 1: Local test step

**Files:** Modify `update/uvup-all.sh`

- [ ] `sync_flags <dir>`: prints the flags of the first `uv sync` line in `<dir>`'s repository's `.github/workflows/tests.yml` (empty if none); used for every `uv sync` the script runs.
- [ ] `run_tests <dir> <log>`: `uv sync <flags>` then `uv run pytest -q`, output to `<log>`; returns 2 when `<dir>/tests` is missing.
- [ ] Call it per member after a changed upgrade; on failure note under Needs help with the log's last 15 lines; commit to local `uvup` without pushing, switch back, re-sync.
- [ ] Harness: a failing test in the scratch project → no push, `uvup` branch exists locally, default branch clean.

### Task 2: Merge pass

**Files:** Modify `update/uvup-all.sh`, `README.md`

- [ ] Collect `repo-dir<TAB>url` for each opened or updated pull request.
- [ ] `wait_for_checks <dir> <url>`: poll `gh pr checks --json bucket`; returns 0 when all are pass/skipping, 1 on any fail/cancel, 2 on timeout.
- [ ] `merge_pr <dir> <url>`: `gh pr merge --squash --delete-branch`, retried per Review Focus; then `git pull --ff-only` and re-sync.
- [ ] `--no-merge` option; help text and README updated; summary has Merged and Needs help sections.
- [ ] Harness with stub `gh`: passing checks → merge called; failing check → Needs help, no merge.
- [ ] `shellcheck update/uvup-all.sh` clean; commit, PR, merge once CI is green.
