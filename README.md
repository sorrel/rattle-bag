# rattle-bag

A bag of small, standalone utility scripts: too small for a repository of
their own, too useful to lose.

## Scripts

Grouped by what they are for. Each runs on its own; nothing is shared.

### `update/`: keep repositories and environments current

| Script | What it does |
| --- | --- |
| [`git-pull-all.sh`](update/git-pull-all.sh) | Finds every git repository under one or more folders (default: the current one) and fast-forwards it. Anything that would need a merge or rebase, or would touch uncommitted work, is reported and left alone. `--dry-run` shows what would change; `--help` lists the rest. |
| [`uvup-all.sh`](update/uvup-all.sh) | Upgrades every [uv](https://docs.astral.sh/uv/) project beside this repo (`uv lock --upgrade` then `uv sync`). With `--status` it changes nothing and reports, per project, whether upgrades are waiting, whether the venv matches the lockfile, how many Dependabot pull requests are open, and whether `uv.lock` is committed and pushed (with the branch). Unless given `--no-pr`, it also commits each repository's upgraded `uv.lock` to a `uvup` branch rebuilt from the default branch, pushes it and opens (or replaces) a pull request, then returns to the default branch and lists any open Dependabot pull requests; it never merges either kind. A repository not on its default branch, or with uncommitted work, is upgraded but not committed. A published mirror (a folder `X` beside `X-private`) is skipped. `--help` lists the steps. |
| [`npmup-all.sh`](update/npmup-all.sh) | The npm counterpart of `uvup-all.sh`, for git repositories with `package.json` files. On a staging branch only (never the default branch), it merges green Dependabot PRs aimed at that branch, raises dependencies to their newest minor/patch release, rebuilds and compares `dist/` with the build from before. A failed upgrade is undone and retried with patch releases only; if that fails too, it is undone and reported as needing work. `--status` changes nothing and reports; `--pr` commits, pushes and opens a PR to the default branch, but never merges. |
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
