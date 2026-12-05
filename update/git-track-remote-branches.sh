#!/usr/bin/env bash
# Create a local tracking branch for every remote branch that lacks one.
#
# Usage: git-track-remote-branches.sh [remote]   (remote defaults to origin)
#
# Run it inside a repository. Branches that already exist locally are left
# alone, as is the remote's HEAD pointer. Nothing is fetched, merged or
# deleted: run `git fetch` first if you want the latest list.

set -euo pipefail

# A blank line before and after everything the script prints.
echo
trap echo EXIT

remote="${1:-origin}"

if ! git rev-parse --git-dir >/dev/null 2>&1; then
    echo "Not inside a git repository." >&2
    exit 1
fi
if ! git remote get-url "$remote" >/dev/null 2>&1; then
    echo "No remote called '$remote'." >&2
    exit 1
fi

if [[ -t 1 ]]; then
    G=$'\033[32m' D=$'\033[2m' X=$'\033[0m'
else
    G='' D='' X=''
fi

created=0
existing=0
while IFS= read -r ref; do
    branch="${ref#"$remote"/}"
    [[ "$branch" == "HEAD" || "$branch" == "$remote" ]] && continue
    if git show-ref --verify --quiet "refs/heads/$branch"; then
        printf '  %s%-40s already local%s\n' "$D" "$branch" "$X"
        existing=$((existing + 1))
    else
        git branch --quiet --track "$branch" "$ref"
        printf '  %s%-40s created%s\n' "$G" "$branch" "$X"
        created=$((created + 1))
    fi
done < <(git for-each-ref --format='%(refname:short)' "refs/remotes/$remote/")

printf '\n%d created, %d already local.\n' "$created" "$existing"
