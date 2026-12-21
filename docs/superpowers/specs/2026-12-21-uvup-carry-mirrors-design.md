# uvup-all.sh: carry Dependabot's changes to published mirrors

## Intent

Dependabot opens pull requests on a published mirror (a folder `X` beside
`X-private`), and the script only told a person to redo each one by hand. The
owner wants the same run to see them through. Dependabot jobs that never run
should also stop passing for "none open".

## Approaches

1. **Carry the change over** (picked): put the mirror's diff into `X-private`
   through a pull request, merge it when green, then run `tools/publish.sh`.
   Does not need Dependabot to work in the private repository.
2. Wait for Dependabot's own pull request in `X-private`, then publish: does
   nothing while its jobs there are broken, which is how this came up.
3. Merge in the mirror: the next publish undoes it.

## Design

- A sixth pass, one mirror at a time, as its commits are signed.
- Only GitHub workflow files are carried over. `uv.lock` belongs to the
  upgrade pass; anything else goes under Needs help.
- Only Dependabot's own commits, at the commit inspected.
- `X-private` is merged under the usual rules: checks green, nothing to answer.
- `publish.sh` sends out everything committed, so the pass first asks it what
  is waiting. If that is more than `uv.lock` and workflows, it carries nothing
  over and publishes nothing.
- A run cut short is picked up by the next: a change already in `X-private` is
  just published.
- `--status`, `--no-merge` and `--no-pr` never carry over or publish.
- A repository whose newest Dependabot update job was cancelled is listed under
  Needs help and in `--status`.
- Tested with a stub `gh` and local bare remotes, never a live run.
