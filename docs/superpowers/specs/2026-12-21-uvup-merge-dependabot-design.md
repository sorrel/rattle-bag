# uvup-all.sh: merge waiting Dependabot pull requests

## Intent

`uvup-all.sh` lists Dependabot's open pull requests and leaves them to a
person. The owner wants the same run to merge them. This reverses the
"never merges Dependabot's pull requests" rule of the 2026-12-19 design.

## Goals

- After the `uvup` pull requests are dealt with, merge what Dependabot still
  has open in each repository, one at a time, then pull.
- Run even when no lockfile needed upgrading.
- One line per pull request: its title and what happened to it, and a total.

## Non-goals

- Merging in a published mirror: the next publish would undo it. The output
  says which private repository needs the bump.
- Resolving conflicts: Dependabot rebases its own branches; the next run
  picks them up.

## Anti-goals

- Never merge past a failed or pending check, an unanswered comment or an
  unresolved thread, and never bypass a ruleset.
- Never merge a branch holding anybody's commits but Dependabot's.

## Approaches

1. **Extend the merge pass** (picked): reuses its check polling, merge
   retries and comment checks, and pulls afterwards.
2. GitHub auto-merge: needs setting up in every repository, does not pull,
   and does not see the comment check.

## Design

- Order: the `uvup` pull request first, then a fresh list of Dependabot's.
  One whose `uv.lock` bumps are all on the default branch already, at the same
  version or newer, is skipped: Dependabot closes it itself.
- Major versions are merged like any other if every check is green.
- Failed checks, comments and refused merges go under Needs help. Conflicts
  are noted, not counted as failures.
- `--no-merge` and `--no-pr` merge nothing. Repositories that cannot take a
  pull request (wrong branch, uncommitted work) are left alone, with the
  reason shown.
- Tested with a stub `gh` and local bare remotes, never a live run.
