#!/usr/bin/env bash
# uvup-all.sh: run `uvup` (uv lock --upgrade; uv sync) in every uv project at or
# below a folder, and optionally put the upgraded uv.lock into a pull request.
# Run with --help.

set -uo pipefail

# Colour only on a terminal; piped output stays plain.
if [[ -t 1 ]]; then
    B=$'\033[1m' D=$'\033[2m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' C=$'\033[36m' X=$'\033[0m'
else
    B='' D='' G='' Y='' R='' C='' X=''
fi

# The branch every pull request is raised from. Rebuilt from the default branch
# on each run, so an open pull request is replaced, never stacked.
PR_BRANCH="uvup"

usage() {
    cat <<EOT
${B}uvup-all.sh${X}  upgrade every uv project's lockfile and venv

${B}USAGE${X}
  uvup-all.sh ${C}[option]${X} ${C}[folder]${X}     ${D}folder defaults to the one holding rattle-bag/${X}

${B}OPTIONS${X}
  ${C}(none)${X}       upgrade, then commit uv.lock, push and open a pull request
  ${C}--status${X}     report only: upgrades waiting, venv, Dependabot PRs, git state
  ${C}--no-pr${X}      uv lock --upgrade, then uv sync; commits nothing
  ${C}-h, --help${X}   show this help

${B}STEPS${X}  ${D}for each git repository holding a uv project${X}
  ${G}1 check${X}     on the default branch, nothing uncommitted, and gh present
  ${G}2 pull${X}      fast-forward the default branch
  ${G}3 upgrade${X}   uv lock --upgrade, then uv sync
  ${G}4 commit${X}    uv.lock onto the branch ${C}${PR_BRANCH}${X}, rebuilt from the default branch
  ${G}5 push${X}      and open a pull request, or update the one already open
  ${G}6 return${X}    to the default branch, and uv sync back to its lockfile
  ${G}7 report${X}    any open Dependabot pull requests
  A repository that fails step 1 is still upgraded, just not committed.

${B}NEVER${X}
  ${R}✗${X} merges a pull request        ${D}its own or Dependabot's; merging is your call${X}
  ${R}✗${X} commits anything but uv.lock
  ${R}✗${X} touches a published mirror   ${D}a folder X beside X-private, made by a publish script${X}

${B}NEEDS${X}  uv, git ${D}·${X} gh for pull requests
EOT
}

# A blank line before and after everything the script prints.
echo
trap echo EXIT

status_only=0 open_pr=1
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --status)  status_only=1; shift ;;
    --no-pr)   open_pr=0; shift ;;
    -*)        printf '%sUnknown option: %s%s  (see --help)\n' "$R" "$1" "$X" >&2; exit 2 ;;
esac
if (( $# > 1 )); then
    printf '%sToo many arguments%s  (see --help)\n' "$R" "$X" >&2; exit 2
fi
if ! root="$(cd "${1:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../..}" 2>/dev/null && pwd)"; then
    printf '%sNot a folder: %s%s\n' "$R" "$1" "$X" >&2; exit 2
fi
if (( open_pr && ! status_only )) && ! command -v gh >/dev/null 2>&1; then
    printf '%sgh, the GitHub CLI, is missing: upgrading only, no pull requests.%s\n\n' "$Y" "$X"
    open_pr=0
fi

projects=()
while IFS= read -r project; do
    projects+=("$(dirname "$project")")
done < <(find "$root" -name pyproject.toml -not -path '*/.venv*/*' -not -path '*/node_modules/*' | sort)

# The git repository holding a folder, or nothing if it is not in one.
repo_of() { git -C "$1" rev-parse --show-toplevel 2>/dev/null; }

# A folder X beside a folder X-private is a published mirror of it: anything
# changed there is overwritten by the next publish, so it is left alone.
is_mirror() { [[ -d "$(dirname "$1")/$(basename "$1")-private" ]]; }

have_gh=0
command -v gh >/dev/null 2>&1 && have_gh=1

# Open Dependabot pull requests into a repository's current branch, as
# "number<TAB>title" lines. Prints nothing without gh or outside a repository.
dependabot_prs() {
    (( have_gh )) || return 0
    local branch
    branch="$(git -C "$1" branch --show-current 2>/dev/null)"
    [[ -n "$branch" ]] || return 0
    (cd "$1" && gh pr list --base "$branch" --author 'app/dependabot' --state open \
        --json number,title --jq '.[] | "\(.number)\t\(.title)"' 2>/dev/null)
}

display() { local n="${1#"$root"/}"; [[ "$1" == "$root" ]] && n="$(basename "$root")"; printf '%s' "$n"; }

# ---------------------------------------------------------------- status mode
if (( status_only )); then
    # Pad on the plain text first, colour afterwards, so columns stay aligned.
    cell() { printf '%s%-*s%s' "$1" "$2" "$3" "$X"; }

    width=7
    for dir in "${projects[@]}"; do
        name="$(display "$dir")"
        (( ${#name} > width )) && width=${#name}
    done

    printf '%s' "$B"
    printf '%-*s  %-22s  %-12s  %-12s  %s' "$width" "Project" "Lockfile" "Venv" "Dependabot" "Git"
    printf '%s\n' "$X"

    attention=0 to_pull=0
    for dir in "${projects[@]}"; do
        name="$(display "$dir")"
        repo="$(repo_of "$dir")"

        if is_mirror "${repo:-$dir}"; then
            cell "" "$width" "$name"; printf '  '
            printf '%spublished mirror, skipped%s\n' "$D" "$X"
            continue
        fi

        # Commits merged on GitHub but not yet pulled: until they are, the
        # local uv.lock is stale and the Lockfile column would mislead.
        behind=0
        if [[ -n "$repo" ]]; then
            git -C "$dir" fetch -q --prune origin 2>/dev/null
            behind=$(git -C "$dir" rev-list --count 'HEAD..@{u}' 2>/dev/null || echo 0)
        fi

        # Lockfile: would `uv lock --upgrade` change anything?
        if (( behind > 0 )); then
            lock_c=$Y lock_t="pull first"
        elif dry="$(cd "$dir" && uv lock --upgrade --dry-run 2>&1)"; then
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

        # Dependabot: pull requests waiting on the current branch.
        if [[ -z "$repo" ]]; then
            dpb_c=$D dpb_t="-"
        elif (( ! have_gh )); then
            dpb_c=$D dpb_t="no gh"
        else
            n=$(dependabot_prs "$repo" | grep -c .)
            if (( n == 0 )); then
                dpb_c=$G dpb_t="none open"
            else
                dpb_c=$Y dpb_t="$n open"
                attention=1
            fi
        fi

        # Git: has an upgraded uv.lock been committed and pushed?
        branch="$(git -C "$dir" branch --show-current 2>/dev/null)"
        if [[ -z "$repo" ]]; then
            git_c=$D git_t="not a repo"
        elif [[ -n "$(git -C "$dir" status --porcelain -- uv.lock 2>/dev/null)" ]]; then
            git_c=$Y git_t="uv.lock uncommitted"
            attention=1
        else
            ahead=$(git -C "$dir" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)
            if (( ahead > 0 )); then
                git_c=$Y git_t="$ahead commit$([[ $ahead == 1 ]] || echo s) not pushed"
                attention=1
            elif (( behind > 0 )); then
                git_c=$Y git_t="$behind commit$([[ $behind == 1 ]] || echo s) to pull (${branch:-detached})"
                to_pull=1
            else
                git_c=$G git_t="clean (${branch:-detached})"
            fi
        fi

        cell "" "$width" "$name"; printf '  '
        cell "$lock_c" 22 "$lock_t"; printf '  '
        cell "$venv_c" 12 "$venv_t"; printf '  '
        cell "$dpb_c" 12 "$dpb_t"; printf '  '
        printf '%s%s%s\n' "$git_c" "$git_t" "$X"
    done

    printf '\n'
    if (( to_pull )); then
        printf '%sSome projects are behind GitHub:%s git pull in each first, then check again.\n' "$Y" "$X"
    fi
    if (( attention )); then
        printf '%sSome projects need attention:%s run uvup-all.sh to upgrade and open pull requests;\n' "$Y" "$X"
        printf 'review any Dependabot pull requests on GitHub.\n'
    fi
    (( attention || to_pull )) && exit 1
    printf '%sAll %d projects are up to date, in sync, committed, with no Dependabot PRs.%s\n' "$G" "${#projects[@]}" "$X"
    exit 0
fi

# --------------------------------------------------------------- upgrade mode
# Group the projects by the repository that holds them (or by themselves, if
# not in one), so a repository with several projects gets one pull request.
units=()
for dir in "${projects[@]}"; do
    unit="$(repo_of "$dir")"
    unit="${unit:-$dir}"
    seen=0
    for u in "${units[@]}"; do [[ "$u" == "$unit" ]] && seen=1 && break; done
    (( seen )) || units+=("$unit")
done

work="$(mktemp -d -t uvup)"
summary=()
failed=0 upgraded=0 current=0 prs=0 dpb=0
note() { summary+=("$1"); }
sep=''

for unit in "${units[@]}"; do
    name="$(display "$unit")"
    printf '%s%s==> %s%s\n' "$sep" "$B" "$name" "$X"
    sep=$'\n'

    if is_mirror "$unit"; then
        printf '%sA published mirror: left alone.%s\n' "$D" "$X"
        note "${D}$name: skipped, a published mirror of $name-private${X}"
        continue
    fi

    members=()
    for dir in "${projects[@]}"; do
        u="$(repo_of "$dir")"
        [[ "${u:-$dir}" == "$unit" ]] && members+=("$dir")
    done
    is_repo=0
    [[ "$(repo_of "$unit")" == "$unit" ]] && is_repo=1

    # Before upgrading: can this repository take a pull request?
    pr_ok=0 default="" no_pr=""
    if (( open_pr )); then
        if (( ! is_repo )); then
            no_pr="not a git repository"
        else
            default="$(cd "$unit" && gh repo view --json defaultBranchRef --jq .defaultBranchRef.name 2>/dev/null)"
            [[ -z "$default" ]] && default="$(git -C "$unit" rev-parse --abbrev-ref origin/HEAD 2>/dev/null)" \
                && default="${default#origin/}"
            branch="$(git -C "$unit" branch --show-current)"
            if [[ -z "$default" ]]; then
                no_pr="no GitHub remote found"
            elif [[ -z "$branch" ]]; then
                no_pr="detached HEAD, not on $default"
            elif [[ "$branch" != "$default" ]]; then
                no_pr="on $branch, not $default"
            elif [[ -n "$(git -C "$unit" status --porcelain)" ]]; then
                no_pr="uncommitted changes"
            elif ! git -C "$unit" pull -q --ff-only; then
                no_pr="pull failed"
            else
                pr_ok=1
            fi
        fi
        (( pr_ok )) || printf '%sNo pull request here: %s. Upgrading only.%s\n' "$Y" "$no_pr" "$X"
    fi

    # Upgrade each project, keeping uv's account of what changed.
    changes="" unit_failed=0
    for dir in "${members[@]}"; do
        (( ${#members[@]} > 1 )) && printf '%s-- %s%s\n' "$D" "$(display "$dir")" "$X"
        log="$work/$(basename "$dir").log"
        if ! (cd "$dir" && uv lock --upgrade 2>&1 | tee "$log" && uv sync); then
            note "${R}$(display "$dir"): upgrade failed${X}"
            unit_failed=1 failed=1
            continue
        fi
        changed="$(grep -E '^(Updated|Added|Removed) ' "$log")"
        if [[ -n "$changed" ]]; then
            n=$(grep -c . <<<"$changed")
            note "${G}$(display "$dir"): $n package$([[ $n == 1 ]] || echo s) changed${X}"
            upgraded=$((upgraded + 1))
            if (( ${#members[@]} > 1 )); then
                prefix="$(display "$dir"): "
                changed="$(while IFS= read -r line; do printf '%s%s\n' "$prefix" "$line"; done <<<"$changed")"
            fi
            changes+="$changed"$'\n'
        else
            current=$((current + 1))
        fi
    done

    # Report Dependabot pull requests; they are never merged from here.
    if (( is_repo )); then
        while IFS=$'\t' read -r num title; do
            [[ -n "$num" ]] && note "${Y}$name: Dependabot #$num open: $title${X}" && dpb=$((dpb + 1))
        done < <(dependabot_prs "$unit")
    fi

    (( pr_ok )) || { [[ -n "$no_pr" && -n "$changes" ]] && note "${Y}$name: not committed, $no_pr${X}"; continue; }
    if (( unit_failed )); then
        note "${Y}$name: no pull request, an upgrade failed; uv.lock left uncommitted${X}"
        continue
    fi
    if [[ -z "$(git -C "$unit" status --porcelain -- '*uv.lock')" ]]; then
        continue
    fi

    # Commit uv.lock on the pull-request branch, rebuilt from the default branch.
    printf 'Committing uv.lock on %s%s%s and pushing.\n' "$C" "$PR_BRANCH" "$X"
    msg="Upgrade uv.lock"$'\n\n'"$(sed '/^$/d; s/^/    /' <<<"$changes")"
    git -C "$unit" fetch -q --prune origin 2>/dev/null
    if ! git -C "$unit" switch -q -C "$PR_BRANCH"; then
        note "${R}$name: could not make the branch $PR_BRANCH; uv.lock left uncommitted on $default${X}"
        failed=1; continue
    fi
    git -C "$unit" add -A -- '*uv.lock'
    if ! git -C "$unit" commit -q -m "$msg"; then
        note "${R}$name: commit failed (is 1Password locked?); uv.lock left staged on $PR_BRANCH${X}"
        failed=1; continue
    fi
    if ! git -C "$unit" push -q --force-with-lease -u origin "$PR_BRANCH"; then
        note "${R}$name: push failed; the commit is on the local branch $PR_BRANCH${X}"
        failed=1; continue
    fi

    body="$(sed '/^$/d; s/^/- /' <<<"$changes")"
    body+=$'\n\n'"Opened by uvup-all.sh. CI runs the tests; merge once the checks pass."
    existing="$(cd "$unit" && gh pr list --base "$default" --head "$PR_BRANCH" --state open --json url --jq '.[0].url')"
    if [[ -n "$existing" ]]; then
        (cd "$unit" && gh pr comment "$existing" --body "Replaced with a fresh upgrade:"$'\n\n'"$body" >/dev/null)
        note "${G}$name: pull request updated, $existing${X}"
        prs=$((prs + 1))
    elif url="$(cd "$unit" && gh pr create --base "$default" --head "$PR_BRANCH" \
                 --title "Upgrade uv.lock" --body "$body")"; then
        note "${G}$name: pull request opened, $url${X}"
        prs=$((prs + 1))
    else
        note "${R}$name: pushed $PR_BRANCH, but could not open the pull request${X}"
        failed=1
    fi

    # Back to the default branch, with the venv matching its lockfile again.
    if git -C "$unit" switch -q "$default"; then
        for dir in "${members[@]}"; do (cd "$dir" && uv sync -q); done
    else
        note "${Y}$name: left on the branch $PR_BRANCH${X}"
    fi
done

printf '\n%sSummary%s\n' "$B" "$X"
(( ${#summary[@]} )) && printf '  %s\n' "${summary[@]}"
printf '  %s%d upgraded, %d already up to date' "$D" "$upgraded" "$current"
(( open_pr )) && printf ', %d pull request%s opened or updated' "$prs" "$([[ $prs == 1 ]] || echo s)"
(( have_gh )) && printf ', %d Dependabot pull request%s open' "$dpb" "$([[ $dpb == 1 ]] || echo s)"
printf '%s\n\n' "$X"
(( dpb )) && printf 'Review the Dependabot pull requests on GitHub; they are not merged from here.\n'
if (( open_pr && prs )); then
    printf 'Merge each pull request once its checks pass, then pull. The venvs are back\n'
    printf 'on the default branch'"'"'s lockfile until then.\n'
elif (( open_pr )); then
    printf 'No pull request opened. Check with: uvup-all.sh --status\n'
else
    printf 'Nothing is committed. Next: run uvup-all.sh again without --no-pr, or\n'
    printf 'commit and push uv.lock yourself. Check with: uvup-all.sh --status\n'
fi
exit "$failed"
