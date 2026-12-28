# rattle-bag

A bag of small, standalone utility scripts: too small for a repository of
their own, too useful to lose.

## Scripts

Grouped by what they are for. Each runs on its own; nothing is shared.

### `update/`: keep repositories and environments current

| Script | What it does |
| --- | --- |
| [`git-pull-all.sh`](update/git-pull-all.sh) | Finds every git repository under one or more folders (default: the current one) and fast-forwards it. Anything that would need a merge or rebase, or would touch uncommitted work, is reported and left alone. `--dry-run` shows what would change; `--help` lists the rest. |
| [`uvup-all.sh`](update/uvup-all.sh) | Upgrades every [uv](https://docs.astral.sh/uv/) project beside this repo (`uv lock --upgrade` then `uv sync`, with the `uv sync` flags from the project's `tests.yml`) and runs `uv run pytest -q` in each one whose lockfile changed (leaving out tests marked `slow`, which CI runs before anything is merged; `--no-pr` runs them all). It works in six passes, each across every repository before the next begins (upgrade, test, commit and open pull requests, merge, merge Dependabot's, carry changes to published mirrors), running several repositories at once (`UVUP_JOBS`, default one per CPU core) in all but the commit and mirror passes, where commit signing needs one at a time. The commit pass raises the patch version of each upgraded project (a static `X.Y.Z` in `pyproject.toml`; Dependabot's pull requests are merged as they are), then commits it with the upgraded `uv.lock` to a `uvup` branch rebuilt from the default branch, pushes it, opens (or replaces) a pull request and returns to the default branch. Once every pull request is open, it waits for each one's checks and, if all pass and no comment or review thread waits for an answer, squash-merges it and pulls. A repository whose tests fail (or that has no `tests/`) gets `uvup` committed locally but never pushed; that, a failed check and a refused merge are all listed under *Needs help*. `--no-merge` stops once the pull requests are open; `--no-pr` upgrades and tests only. `--status` changes nothing and reports, per project, whether upgrades are waiting and whether the open uvup pull request already has them (`in PR #92`, or `in PR #81, 1 newer`), whether the venv matches the lockfile, how far the last uvup round got (tests failed locally, checks running or failed, comments to answer, or the last merge), how many Dependabot pull requests are open and whether uvup already brings each package they bump to the same version or newer, then lists under the table every comment to deal with (others' comments since your last commit or reply, unresolved threads, requested changes) and every Dependabot pull request uvup does not cover, with why, and whether `uv.lock` is committed and pushed. The fifth pass merges what Dependabot still has open, major versions included, one at a time in each repository and under the same rules: every check green, no comment waiting, and only Dependabot's own commits. One whose bumps are already in `uv.lock` is skipped, and one that conflicts is left for Dependabot to rebase. A repository not on its default branch, or with uncommitted work, is upgraded and tested but not committed. Only one run works at a time: a second stops at once, though `--status` always works. A published mirror (a folder `X` beside `X-private`) is never merged into. Where Dependabot has a pull request open there, the last pass makes the same change to the GitHub workflows in `X-private` through a pull request of its own, merges it under the same rules, and runs `X-private/tools/publish.sh`, so that Dependabot closes the original; if anything but `uv.lock` and workflows is waiting to be published, it stops and says so. A repository whose last Dependabot job was cancelled is listed under *Needs help*, as it would otherwise pass for having nothing open. The summary names any repository upgraded but not committed, and lists every open Dependabot security alert with the version that fixes it, if there is one. `--help` lists the steps. |
| [`npmup-all.sh`](update/npmup-all.sh) | The npm counterpart of `uvup-all.sh`, for git repositories with `package.json` files. On a staging branch only (never the default branch), it merges green Dependabot PRs aimed at that branch (major versions are left open and listed), raises dependencies to their newest minor/patch release, rebuilds and compares `dist/` with the build from before. A failed upgrade is undone and retried with patch releases only; if that fails too, it is undone and reported as needing work. `--status` changes nothing and reports; `--pr` commits, pushes and opens a PR to the default branch, but never merges. |
| [`git-track-remote-branches.sh`](update/git-track-remote-branches.sh) | Inside a repository, creates a local tracking branch for every remote branch that lacks one. |

`uvup-all.sh` looks for projects in the folder that holds `rattle-bag/`, or in
the folder given as its last argument. Symlinks to it work, as links are
followed.

### `backup/`: Carbon Copy Cloner task hooks

| Script | What it does |
| --- | --- |
| [`ccc-eject-destination.sh`](backup/ccc-eject-destination.sh) | After a backup, waits (`EJECT_DELAY`, default 60 s) and then ejects the destination disk. |
| [`ccc-eject-source.sh`](backup/ccc-eject-source.sh) | After a backup, ejects the source volume. |

## Rules for anything added here

- **One file per script, standalone,** in a folder named for what it is for. No shared libraries, and no
  dependencies beyond what the script names at the top.
- **Nothing personal.** No names, email addresses, account IDs, hostnames,
  home-folder paths or secrets. Take them from arguments or the environment.
- **Readable output.** Aligned columns, colour only on a terminal, and plain
  text when piped. Exactly one blank line before and after everything a script
  prints, help and errors included (`echo; trap echo EXIT` near the top).
- Every shell script must pass ShellCheck, which CI runs on each pull request.

## Licence

MIT. See [LICENSE](LICENSE).
