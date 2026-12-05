#!/usr/bin/env bash
# Run `uvup` (uv lock --upgrade; uv sync) in every uv project at or below a directory.
#
# Usage: ./uvup-all.sh [--status] [root-dir]
#        root-dir defaults to the folder that holds rattle-bag/ (symlinks followed),
#        so it finds every project that sits beside this repo.
#
#   --status   Change nothing; report, for each project, whether the lockfile has
#              upgrades waiting, whether the venv matches the lockfile, and whether
#              uv.lock has changes not yet committed. Exits 1 if anything needs doing.

set -uo pipefail

# A blank line before and after everything the script prints.
echo
trap echo EXIT

status_only=0
if [[ "${1:-}" == "--status" ]]; then
    status_only=1
    shift
fi

root="${1:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." && pwd)}"

projects=()
while IFS= read -r project; do
    projects+=("$(dirname "$project")")
done < <(find "$root" -name pyproject.toml -not -path '*/.venv*/*' -not -path '*/node_modules/*' | sort)

# Colour only on a terminal; piped output stays plain.
if [[ -t 1 ]]; then
    B=$'\033[1m' D=$'\033[2m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' X=$'\033[0m'
else
    B='' D='' G='' Y='' R='' X=''
fi

# ---------------------------------------------------------------- status mode
if (( status_only )); then
    # Pad on the plain text first, colour afterwards, so columns stay aligned.
    cell() { printf '%s%-*s%s' "$1" "$2" "$3" "$X"; }

    width=7
    for dir in "${projects[@]}"; do
        name="${dir#"$root"/}"
        (( ${#name} > width )) && width=${#name}
    done

    printf '%s' "$B"
    printf '%-*s  %-24s  %-14s  %s' "$width" "Project" "Lockfile" "Venv" "Git"
    printf '%s\n' "$X"

    attention=0
    for dir in "${projects[@]}"; do
        name="${dir#"$root"/}"

        # Lockfile: would `uv lock --upgrade` change anything?
        if dry="$(cd "$dir" && uv lock --upgrade --dry-run 2>&1)"; then
            n=$(grep -cE '^(Update|Add|Remove) ' <<<"$dry")
            if (( n == 0 )); then
                lock_c=$G lock_t="up to date"
            else
                lock_c=$Y lock_t="$n upgrade$([[ $n == 1 ]] || echo s) waiting"
                attention=1
            fi
        else
            lock_c=$R lock_t="resolve failed"
            attention=1
        fi

        # Venv: does the environment match the lockfile?
        if [[ ! -d "$dir/.venv" ]]; then
            venv_c=$D venv_t="no venv"
        elif (cd "$dir" && uv sync --check >/dev/null 2>&1); then
            venv_c=$G venv_t="in sync"
        else
            venv_c=$Y venv_t="out of sync"
            attention=1
        fi

        # Git: has an upgraded uv.lock been committed?
        if ! git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            git_c=$D git_t="not a repo"
        elif [[ -n "$(git -C "$dir" status --porcelain -- uv.lock 2>/dev/null)" ]]; then
            git_c=$Y git_t="uv.lock uncommitted"
            attention=1
        else
            ahead=$(git -C "$dir" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)
            if (( ahead > 0 )); then
                git_c=$Y git_t="$ahead commit$([[ $ahead == 1 ]] || echo s) not pushed"
                attention=1
            else
                git_c=$G git_t="clean"
            fi
        fi

        cell "" "$width" "$name"; printf '  '
        cell "$lock_c" 24 "$lock_t"; printf '  '
        cell "$venv_c" 14 "$venv_t"; printf '  '
        printf '%s%s%s\n' "$git_c" "$git_t" "$X"
    done

    printf '\n'
    if (( attention )); then
        printf '%sSome projects need attention:%s run uvup-all.sh, then commit and push uv.lock.\n' "$Y" "$X"
        exit 1
    fi
    printf '%sAll %d projects are up to date, in sync and committed.%s\n' "$G" "${#projects[@]}" "$X"
    exit 0
fi

# --------------------------------------------------------------- upgrade mode
failed=()
sep=''
for dir in "${projects[@]}"; do
    printf '%s%s==> %s%s\n' "$sep" "$B" "$dir" "$X"
    sep=$'\n'
    if ! (cd "$dir" && uv lock --upgrade && uv sync); then
        failed+=("$dir")
    fi
done

if (( ${#failed[@]} )); then
    printf '\n%sFailed (%d):%s\n' "$R" "${#failed[@]}" "$X"
    printf '  %s\n' "${failed[@]}"
    exit 1
fi

printf '\n%sAll projects upgraded.%s Check with: uvup-all.sh --status\n' "$G" "$X"
