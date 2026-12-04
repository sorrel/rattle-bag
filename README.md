# rattle-bag

A bag of small, standalone utility scripts: too small for a repository of
their own, too useful to lose.

## Scripts

| Script | What it does |
| --- | --- |
| [`uvup-all.sh`](uvup-all.sh) | Upgrades every [uv](https://docs.astral.sh/uv/) project beside this repo (`uv lock --upgrade` then `uv sync`). With `--status` it changes nothing and reports, per project, whether upgrades are waiting, whether the venv matches the lockfile, and whether `uv.lock` is committed and pushed. |

`uvup-all.sh` looks for projects in the folder that holds `rattle-bag/`, or in
the folder given as its last argument. A symlink to it from that parent folder
works as well, as links are followed.

## Rules for anything added here

- **One file per script, standalone.** No shared libraries, and no
  dependencies beyond what the script names at the top.
- **Nothing personal.** No names, email addresses, account IDs, hostnames,
  home-folder paths or secrets. Take them from arguments or the environment.
- **Readable output.** Aligned columns, colour only on a terminal, and plain
  text when piped.
- Every shell script must pass ShellCheck, which CI runs on each pull request.

## Licence

MIT. See [LICENSE](LICENSE).
