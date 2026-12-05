#!/usr/bin/env bash
# The npm counterpart of uvup-all.sh: bring every npm project in the git
# repositories at or below a directory up to its newest minor and patch releases.
#
# Usage: ./npmup-all.sh [--status | --pr | --help] [root-dir]
#        root-dir defaults to the current directory.
#
# For each git repository that holds a package.json (node_modules ignored):
#   1. Skip it if it is on its default branch or has uncommitted work. Work
#      happens on a staging branch, never on the branch that deploys.
#   2. Pull, then squash-merge open Dependabot pull requests aimed at the
#      current branch whose checks have passed (needs the GitHub CLI, gh).
#   3. In each package folder with a "build" script, build once and keep dist/.
#   4. Raise every dependency to its newest minor/patch (npm-check-updates
#      --target minor, so majors stay put), then `npm update` for indirect ones.
#   5. Rebuild (and run "check" if there is one). If install, build or check
#      fails, undo it and retry with patch releases only; if that fails too,
#      undo it and report the package as NEEDS WORK, listing the bumps tried.
#   6. Compare dist/ with the copy, so any change in output shows.
# Without --pr, nothing is committed or pushed: review, commit and push yourself.
#
#   --status   Change nothing; report, for each package folder, the minor/patch
#              upgrades and majors waiting, open Dependabot pull requests, and
#              whether the repository is clean and pushed. Exits 1 if anything
#              needs doing.
#
#   --pr       After upgrading, commit what worked on the staging branch, push
#              it, and open (or update) a pull request from it to the default
#              branch, with this run's results as the description. It never
#              merges: if merging deploys, that stays a person's decision.
#
# Needs: git, npm, jq; gh for the Dependabot and --pr steps.

set -uo pipefail

# Help is the comment block at the top of this file, without the "# ".
usage() { sed -n '2,/^$/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }

status_only=0 open_pr=0
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --status)  status_only=1; shift ;;
    --pr)      open_pr=1; shift ;;
    -*)        printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
esac
if (( $# > 1 )); then
    printf 'Too many arguments\n\n' >&2; usage >&2; exit 2
fi
if ! root="$(cd "${1:-.}" 2>/dev/null && pwd)"; then
    printf 'Not a folder: %s\n' "$1" >&2; exit 2
fi
have_gh=0
command -v gh >/dev/null 2>&1 && have_gh=1

# Colour only on a terminal; piped output stays plain.
if [[ -t 1 ]]; then
    B=$'\033[1m' D=$'\033[2m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' X=$'\033[0m'
else
    B='' D='' G='' Y='' R='' X=''
fi

# Git repositories at or below root that hold at least one package.json.
repos=()
while IFS= read -r gitdir; do
    repo="$(dirname "$gitdir")"
    [[ -n "$(find "$repo" -maxdepth 3 -name package.json -not -path '*/node_modules/*' -print -quit)" ]] \
        && repos+=("$repo")
done < <(find "$root" -maxdepth 4 -name .git -not -path '*/node_modules/*' | sort)

packages_in() {
    find "$1" -maxdepth 3 -name package.json -not -path '*/node_modules/*' -exec dirname {} \; | sort
}

dependabot_prs() {  # repo branch -> "number<TAB>title" lines
    (( have_gh )) || return 0
    (cd "$1" && gh pr list --base "$2" --author 'app/dependabot' --state open \
        --json number,title --jq '.[] | "\(.number)\t\(.title)"' 2>/dev/null)
}

# ---------------------------------------------------------------- status mode
if (( status_only )); then
    cell() { printf '%s%-*s%s' "$1" "$2" "$3" "$X"; }

    width=7
    for repo in "${repos[@]}"; do
        while IFS= read -r pkg; do
            name="${pkg#"$root"/}"
            (( ${#name} > width )) && width=${#name}
        done < <(packages_in "$repo")
    done

    printf '\n%s' "$B"
    printf '%-*s  %-20s  %-10s  %-12s  %s' "$width" "Project" "Minor/patch" "Majors" "Dependabot" "Git"
    printf '%s\n' "$X"

    attention=0
    for repo in "${repos[@]}"; do
        branch="$(git -C "$repo" branch --show-current)"
        prs=$(dependabot_prs "$repo" "$branch" | grep -c .)
        while IFS= read -r pkg; do
            name="${pkg#"$root"/}"

            # npm outdated exits 1 when anything is outdated; the JSON is what matters.
            json="$(cd "$pkg" && npm outdated --json 2>/dev/null)"
            [[ -z "$json" ]] && json='{}'
            read -r minor major < <(jq -r '
                [to_entries[] | .value | if type == "array" then .[] else . end | select(.current != null and .current != .latest)
                 | (.current | split(".")[0]) as $c | (.latest | split(".")[0]) as $l
                 | if $c == $l then "minor" else "major" end]
                | "\(map(select(. == "minor")) | length) \(map(select(. == "major")) | length)"' <<<"$json")
            if (( minor == 0 )); then
                up_c=$G up_t="up to date"
            else
                up_c=$Y up_t="$minor upgrade$([[ $minor == 1 ]] || echo s) waiting"
                attention=1
            fi
            if (( major == 0 )); then maj_c=$D maj_t="none"; else maj_c=$Y maj_t="$major"; fi

            if (( ! have_gh )); then
                pr_c=$D pr_t="no gh"
            elif (( prs == 0 )); then
                pr_c=$G pr_t="none open"
            else
                pr_c=$Y pr_t="$prs open"
                attention=1
            fi

            if [[ -n "$(git -C "$repo" status --porcelain)" ]]; then
                git_c=$Y git_t="uncommitted changes"
                attention=1
            else
                ahead=$(git -C "$repo" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)
                if (( ahead > 0 )); then
                    git_c=$Y git_t="$ahead commit$([[ $ahead == 1 ]] || echo s) not pushed"
                    attention=1
                else
                    git_c=$G git_t="clean ($branch)"
                fi
            fi

            cell "" "$width" "$name"; printf '  '
            cell "$up_c" 20 "$up_t"; printf '  '
            cell "$maj_c" 10 "$maj_t"; printf '  '
            cell "$pr_c" 12 "$pr_t"; printf '  '
            printf '%s%s%s\n' "$git_c" "$git_t" "$X"
        done < <(packages_in "$repo")
    done

    printf '\n%sMajors are never upgraded here:%s handle them one at a time.\n' "$D" "$X"
    if (( attention )); then
        printf '%sSome projects need attention:%s run npmup-all.sh, then commit and push.\n' "$Y" "$X"
        exit 1
    fi
    printf '%sAll %d repositories are up to date, merged and committed.%s\n' "$G" "${#repos[@]}" "$X"
    exit 0
fi

# --------------------------------------------------------------- upgrade mode
work="$(mktemp -d -t npmup)"
summary=()
failed=0
note() { summary+=("$1"); }

for repo in "${repos[@]}"; do
    name="${repo#"$root"/}"
    [[ "$repo" == "$root" ]] && name="$(basename "$root")"
    printf '\n%s==> %s%s\n' "$B" "$name" "$X"

    branch="$(git -C "$repo" branch --show-current)"
    default=""
    (( have_gh )) && default="$(cd "$repo" && gh repo view --json defaultBranchRef --jq .defaultBranchRef.name 2>/dev/null)"
    [[ -z "$default" ]] && default="$(git -C "$repo" rev-parse --abbrev-ref origin/HEAD 2>/dev/null)" && default="${default#origin/}"
    if [[ -z "$branch" || "$branch" == "$default" ]]; then
        note "${Y}$name: skipped, on its default branch ($branch); switch to a staging branch${X}"
        continue
    fi
    if [[ -n "$(git -C "$repo" status --porcelain)" ]]; then
        note "${Y}$name: skipped, uncommitted changes${X}"
        continue
    fi
    upstream=0
    git -C "$repo" rev-parse -q --verify '@{u}' >/dev/null 2>&1 && upstream=1
    if (( upstream )) && ! git -C "$repo" pull -q --ff-only; then
        note "${R}$name: skipped, pull failed${X}"; failed=1
        continue
    fi

    # Dependabot pull requests into this branch.
    merged=0
    while IFS=$'\t' read -r num title; do
        [[ -z "$num" ]] && continue
        if (cd "$repo" && gh pr checks "$num" >/dev/null 2>&1); then
            printf 'Merging Dependabot #%s: %s\n' "$num" "$title"
            (cd "$repo" && gh pr merge "$num" --squash --delete-branch) && merged=$((merged + 1))
        else
            note "${Y}$name: Dependabot #$num left open, checks not green: $title${X}"
        fi
    done < <(dependabot_prs "$repo" "$branch")
    (( merged && upstream )) && git -C "$repo" pull -q --ff-only

    # Each package folder: baseline build, upgrade, rebuild, compare.
    i=0
    while IFS= read -r pkg; do
        i=$((i + 1))
        pname="${pkg#"$root"/}"
        builds=0
        jq -e '.scripts.build' "$pkg/package.json" >/dev/null 2>&1 && builds=1
        log="$work/$i-$(basename "$pkg")"

        if (( builds )); then
            if ! (cd "$pkg" && npm ci --silent && npm run build >"$log-before.log" 2>&1); then
                note "${R}$pname: baseline build failed, see $log-before.log${X}"; failed=1
                continue
            fi
            [[ -d "$pkg/dist" ]] && cp -R "$pkg/dist" "$log-dist"
        fi

        # Try minor+patch; if it will not install, build or check, undo it and
        # try patch only; if that fails too, undo it and leave it for a person.
        outcome="" minor_why="" bumps=""
        for target in minor patch; do
            [[ $target == minor ]] && bumps="$(cd "$pkg" && npx -y npm-check-updates@latest --target "$target" 2>/dev/null \
                     | grep -- '→' | sed 's/^ *//')"
            if ! (cd "$pkg" && npx -y npm-check-updates@latest -u --target "$target" --silent \
                    && npm install --silent && npm update --silent) >"$log-$target-install.log" 2>&1; then
                why="install failed, see $log-$target-install.log"
            elif [[ -z "$(git -C "$repo" status --porcelain -- "$pkg")" ]]; then
                [[ -z "$minor_why" ]] && { outcome="current"; break; }
                why="no patch releases to fall back on"
            elif (( ! builds )); then
                outcome="$target"; break
            elif ! (cd "$pkg" && npm run build) >"$log-$target-build.log" 2>&1; then
                why="build failed, see $log-$target-build.log"
            elif jq -e '.scripts.check' "$pkg/package.json" >/dev/null 2>&1 \
                    && ! (cd "$pkg" && npm run check) >"$log-$target-check.log" 2>&1; then
                why="npm run check failed, see $log-$target-check.log"
            else
                outcome="$target"; break
            fi
            printf '%s%s: %s upgrade: %s; undoing it%s\n' "$Y" "$pname" "$target" "$why" "$X"
            git -C "$repo" checkout -q -- "$pkg/package.json" "$pkg/package-lock.json" 2>/dev/null
            (cd "$pkg" && npm ci --silent >/dev/null 2>&1)
            [[ $target == patch ]] && break
            minor_why="$why"
        done

        if [[ "$outcome" == current ]]; then
            note "${G}$pname: already up to date${X}"
            continue
        elif [[ -z "$outcome" ]]; then
            note "${R}$pname: NEEDS WORK, nothing applied. Minor: ${minor_why:-?}. Patch: $why. Tried:${X}"
            while IFS= read -r b; do [[ -n "$b" ]] && note "    $b"; done <<<"$bumps"
            failed=1
            continue
        fi
        git -C "$repo" --no-pager diff -U0 -- "$pkg/package.json" | grep '^[-+] ' || true
        label="upgraded"
        [[ $outcome == patch ]] && label="PATCH ONLY (minor failed: $minor_why)"

        if (( ! builds )); then
            note "${G}$pname: $label (no build script)${X}"
        elif [[ ! -d "$log-dist" ]]; then
            note "${Y}$pname: $label, built (no dist/ to compare)${X}"
        elif diff -rq "$log-dist" "$pkg/dist" >"$log-dist.diff"; then
            note "${G}$pname: $label, dist/ byte-identical${X}"
        else
            note "${Y}$pname: $label, dist/ CHANGED in $(grep -c . "$log-dist.diff") places, see $log-dist.diff${X}"
        fi
    done < <(packages_in "$repo")
    (( merged )) && note "${G}$name: $merged Dependabot pull request$([[ $merged == 1 ]] || echo s) merged into $branch${X}"

    # Promote: commit, push, and open or update the pull request to the default branch.
    (( open_pr )) || continue
    if (( ! have_gh || ! upstream )); then
        note "${Y}$name: no pull request (needs gh and an upstream for $branch)${X}"
        continue
    fi
    if [[ -n "$(git -C "$repo" status --porcelain)" ]]; then
        msg="Dependencies: minor and patch upgrades"$'\n\n'
        msg+="$(git -C "$repo" --no-pager diff -U0 -- '*package.json' | grep '^[-+] ' | sed 's/^/    /')"
        git -C "$repo" add -A -- '*package.json' '*package-lock.json'
        git -C "$repo" commit -q -m "$msg" && git -C "$repo" push -q \
            || { note "${R}$name: commit or push failed${X}"; failed=1; continue; }
    elif (( merged == 0 )) && [[ "$(git -C "$repo" rev-list --count '@{u}..HEAD')" != 0 ]]; then
        git -C "$repo" push -q
    fi
    git -C "$repo" fetch -q origin "$default"
    if git -C "$repo" diff --quiet "origin/$default" HEAD; then
        note "${G}$name: $branch already matches $default, no pull request needed${X}"
        continue
    fi
    body="$(printf '%s\n' "${summary[@]}" | grep -F -- "${name}" | sed $'s/\033\\[[0-9;]*m//g; s/^/- /')"
    body+=$'\n\nOpened by npmup-all.sh. Merge after reviewing; merging may deploy.'
    existing="$(cd "$repo" && gh pr list --base "$default" --head "$branch" --state open --json url --jq '.[0].url')"
    if [[ -n "$existing" ]]; then
        (cd "$repo" && gh pr comment "$existing" --body "$body" >/dev/null)
        note "${G}$name: pushed to the open pull request $existing${X}"
    elif url="$(cd "$repo" && gh pr create --base "$default" --head "$branch" \
                 --title "Dependencies: minor and patch upgrades" --body "$body")"; then
        note "${G}$name: pull request opened, $url${X}"
    else
        note "${R}$name: could not open the pull request${X}"; failed=1
    fi
done

printf '\n%sSummary%s\n' "$B" "$X"
printf '  %s\n' "${summary[@]}"
printf '\nMajors are never upgraded here: see npmup-all.sh --status.\n'
printf 'Nothing is committed. Check any dist/ change, then commit and push.\n'
exit "$failed"
