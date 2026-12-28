#!/usr/bin/env bash
# npmup-all.sh: the npm counterpart of uvup-all.sh. Brings every npm project in
# the git repositories at or below a folder up to its newest minor and patch
# releases, on a staging branch, and shows what changed. Run with --help.

set -uo pipefail

# Colour only on a terminal; piped output stays plain.
if [[ -t 1 ]]; then
    B=$'\033[1m' D=$'\033[2m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' C=$'\033[36m' X=$'\033[0m'
else
    B='' D='' G='' Y='' R='' C='' X=''
fi

usage() {
    cat <<EOT
${B}npmup-all.sh${X}  upgrade npm projects to their newest minor and patch releases

${B}USAGE${X}
  npmup-all.sh ${C}[option]${X} ${C}[folder]${X}     ${D}folder defaults to the current one${X}

${B}OPTIONS${X}
  ${C}(none)${X}       upgrade, rebuild and compare; commits nothing
  ${C}--status${X}     report only: upgrades waiting, majors, Dependabot PRs, git state
  ${C}--pr${X}         upgrade, then commit, push and open a PR to the default branch
  ${C}-h, --help${X}   show this help

${B}STEPS${X}  ${D}for each git repository holding a package.json${X}
  ${G}1 skip${X}      if on the default branch, or with uncommitted work
  ${G}2 merge${X}     open Dependabot PRs into this branch whose checks passed;
              major versions are left open and listed
  ${G}3 build${X}     once, keeping dist/ to compare against
  ${G}4 upgrade${X}   to the newest minor/patch, then npm update for the rest
  ${G}5 verify${X}    build, plus "npm run check" if there is one
  ${G}6 compare${X}   dist/ with the earlier build: identical, or what changed

${B}WHEN AN UPGRADE FAILS${X}
  It is undone and retried with patch releases only. If that fails too, it
  is undone again and reported as ${Y}NEEDS WORK${X}, listing the bumps tried.

${B}NEVER${X}
  ${R}✗${X} upgrades a major version         ${D}do those one at a time${X}
  ${R}✗${X} merges into the default branch   ${D}if that deploys, it stays your call${X}
  ${R}✗${X} leaves a failed upgrade in place

${B}NEEDS${X}  git, npm, jq ${D}·${X} gh for the Dependabot and --pr steps
EOT
}

# A blank line before and after everything the script prints.
# The traps write to fd 3, the real output: Ctrl-C can land while a step's
# output is redirected to its log.
echo
exec 3>&1
ticker='' work=''
stop_ticker() {
    [[ -z "$ticker" ]] && return
    kill "$ticker" 2>/dev/null; wait "$ticker" 2>/dev/null; ticker=''
    printf '\r\033[K' >&3
}
trap 'stop_ticker; echo >&3' EXIT
trap 'stop_ticker; printf "\n%sInterrupted.%s%s\n" "$R" "$X" "${work:+ Logs so far: $work}" >&3; exit 130' INT TERM

# Never let git stop to ask for a password behind a redirected step.
export GIT_TERMINAL_PROMPT=0

ind='  '
dur() { (( $1 < 60 )) && printf '%ds' "$1" || printf '%dm %02ds' $(($1 / 60)) $(($1 % 60)); }
# indir and save are called through step, which shellcheck cannot follow.
# shellcheck disable=SC2329
indir() { local d="$1"; shift; (cd "$d" && "$@"); }
# shellcheck disable=SC2329
save()  { local f="$1"; shift; "$@" >"$f"; }

# unlock_raised REPO PKG: removes from PKG's lock file the entries of every
# dependency whose range in package.json differs from the committed one. npm
# cannot always swap a group of packages that pin each other exactly (such as
# typescript-eslint and @typescript-eslint/*) while the old versions are
# locked: it stops with ERESOLVE although the new versions fit together.
# shellcheck disable=SC2329
unlock_raised() {
    local repo="$1" pkg="$2" old names
    old="$(git -C "$repo" show "HEAD:$(git -C "$repo" ls-files --full-name -- "$pkg/package.json")")" || return 1
    names="$(jq -c --argjson a "$old" '
        ((.dependencies // {}) + (.devDependencies // {})) as $new
        | (($a.dependencies // {}) + ($a.devDependencies // {})) as $was
        | [$new | to_entries[] | select(.value != $was[.key]) | .key]' "$pkg/package.json")" || return 1
    [[ "$names" != "[]" ]] || return 1
    echo "Unlocking: $names"
    jq --argjson n "$names" '.packages |= with_entries(select(.key as $k
        | any($n[]; $k == "node_modules/" + . or ($k | endswith("/node_modules/" + .))) | not))' \
        "$pkg/package-lock.json" >"$pkg/package-lock.json.new" \
        && mv "$pkg/package-lock.json.new" "$pkg/package-lock.json"
}

# step LABEL LOG CMD...: runs CMD with its output added to LOG and no stdin.
# On a terminal LABEL shows with a running clock; afterwards a ✓ or ✗ line
# says how long it took, and on failure where the log is.
step() {
    local label="$1" log="$2" start=$SECONDS rc
    shift 2
    if [[ -t 1 ]]; then
        ( trap 'exit 0' TERM
          while :; do
              printf '\r%s%s⋯%s %s %s%s%s\033[K' "$ind" "$C" "$X" "$label" "$D" "$(dur $((SECONDS - start)))" "$X"
              sleep 0.2
          done ) &
        ticker=$!
    fi
    "$@" >>"$log" 2>&1 </dev/null
    rc=$?
    stop_ticker
    if (( rc == 0 )); then
        printf '%s%s✓%s %s %s%s%s\n' "$ind" "$G" "$X" "$label" "$D" "$(dur $((SECONDS - start)))" "$X"
    else
        printf '%s%s✗ %s%s %s%s, log: %s%s\n' "$ind" "$R" "$label" "$X" "$D" "$(dur $((SECONDS - start)))" "$log" "$X"
    fi
    return "$rc"
}

status_only=0 open_pr=0
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --status)  status_only=1; shift ;;
    --pr)      open_pr=1; shift ;;
    -*)        printf '%sUnknown option: %s%s  (see --help)\n' "$R" "$1" "$X" >&2; exit 2 ;;
esac
if (( $# > 1 )); then
    printf '%sToo many arguments%s  (see --help)\n' "$R" "$X" >&2; exit 2
fi
if ! root="$(cd "${1:-.}" 2>/dev/null && pwd)"; then
    printf 'Not a folder: %s\n' "$1" >&2; exit 2
fi
have_gh=0
command -v gh >/dev/null 2>&1 && have_gh=1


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

# dependabot_prs REPO BRANCH: "number<TAB>jump<TAB>title" lines. The jump comes
# from the update-type lines in Dependabot's own commit message: "major" if any
# package makes a major jump, "minor" if none does. Security pull requests often
# lack those lines: then "from X to Y" in the title decides, or it is "unknown".
dependabot_prs() {
    (( have_gh )) || return 0
    # $m and $jump are jq variables, not the shell's.
    # shellcheck disable=SC2016
    (cd "$1" && gh pr list --base "$2" --author 'app/dependabot' --state open \
        --json number,title,commits --jq '.[]
            | ([.commits[].messageBody] | join("\n")) as $m
            | (if ($m | test("update-type: version-update:semver-major")) then "major"
               elif ($m | test("update-type: version-update:semver-(minor|patch)")) then "minor"
               else (.title | capture("from v?(?<a>[0-9]+)[^ ]* to v?(?<b>[0-9]+)") // null)
                   | if . == null then "unknown" elif .a == .b then "minor" else "major" end
               end) as $jump
            | "\(.number)\t\($jump)\t\(.title)"')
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

    printf '%s' "$B"
    printf '%-*s  %-20s  %-10s  %-12s  %s' "$width" "Project" "Minor/patch" "Majors" "Dependabot" "Git"
    printf '%s\n' "$X"

    attention=0
    for repo in "${repos[@]}"; do
        branch="$(git -C "$repo" branch --show-current)"
        prs=$(dependabot_prs "$repo" "$branch" 2>/dev/null | grep -c .)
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
if (( ${#repos[@]} == 0 )); then
    printf 'No git repository with a package.json at or below %s\n' "$root"
    exit 0
fi
work="$(mktemp -d -t npmup)"
summary=()
failed=0
note() { summary+=("$1"); printf '%s%s\n' "$ind" "$1"; }
say()  { printf '%s%s\n' "$ind" "$*"; }

printf '%s%d repositor%s with npm projects under %s%s\n' "$B" "${#repos[@]}" \
    "$([[ ${#repos[@]} == 1 ]] && echo y || echo ies)" "$root" "$X"
for repo in "${repos[@]}"; do printf '  %s\n' "${repo#"$root"/}"; done
printf '%sLogs: %s%s\n' "$D" "$work" "$X"

n=0
for repo in "${repos[@]}"; do
    n=$((n + 1))
    name="${repo#"$root"/}"
    [[ "$repo" == "$root" ]] && name="$(basename "$root")"
    rlog="$work/${name//\//-}"
    ind='  '
    printf '\n%s==> %s%s  %s[%d of %d]%s\n' "$B" "$name" "$X" "$D" "$n" "${#repos[@]}" "$X"

    branch="$(git -C "$repo" branch --show-current)"
    default=""
    (( have_gh )) && default="$(cd "$repo" && gh repo view --json defaultBranchRef --jq .defaultBranchRef.name 2>/dev/null </dev/null)"
    [[ -z "$default" ]] && default="$(git -C "$repo" symbolic-ref -q --short refs/remotes/origin/HEAD)" && default="${default#origin/}"
    say "On ${B}${branch:-(detached)}${X}; default branch ${default:-unknown}"
    if [[ -z "$branch" || "$branch" == "$default" ]]; then
        note "${Y}$name: skipped, on its default branch ($branch); switch to a staging branch${X}"
        continue
    fi
    if [[ -n "$(git -C "$repo" status --porcelain)" ]]; then
        note "${Y}$name: skipped, uncommitted changes${X}"
        git -C "$repo" status --short | head -10 | sed "s/^/$ind  /"
        continue
    fi
    upstream=0
    git -C "$repo" rev-parse -q --verify '@{u}' >/dev/null 2>&1 && upstream=1
    if (( upstream )); then
        if ! step "Pulling $branch" "$rlog-git.log" git -C "$repo" pull --ff-only; then
            note "${R}$name: skipped, pull failed${X}"; failed=1
            continue
        fi
    else
        say "${D}No upstream for $branch: not pulling${X}"
    fi

    # Dependabot pull requests into this branch.
    merged=0
    if (( have_gh )); then
        prs=""
        if ! step "Looking for Dependabot pull requests into $branch" "$rlog-gh.log" \
                save "$rlog-prs" dependabot_prs "$repo" "$branch"; then
            note "${Y}$name: could not list Dependabot pull requests, see $rlog-gh.log${X}"
        elif prs="$(cat "$rlog-prs")"; [[ -z "$prs" ]]; then
            say "${D}None open${X}"
        else
            say "$(grep -c . <<<"$prs") open"
        fi
        while IFS=$'\t' read -r num jump title; do
            [[ -z "$num" ]] && continue
            if [[ "$jump" == major ]]; then
                note "${Y}$name: Dependabot #$num left open, major version: $title${X}"
                continue
            elif [[ "$jump" != minor ]]; then
                note "${Y}$name: Dependabot #$num left open, could not tell if it is a major version: $title${X}"
                continue
            fi
            if step "#$num checks: $title" "$rlog-gh.log" indir "$repo" gh pr checks "$num"; then
                if step "Merging #$num into $branch" "$rlog-gh.log" indir "$repo" gh pr merge "$num" --squash --delete-branch; then
                    merged=$((merged + 1))
                else
                    note "${R}$name: Dependabot #$num would not merge: $title${X}"; failed=1
                fi
            else
                note "${Y}$name: Dependabot #$num left open, checks not green: $title${X}"
            fi
        done <<<"$prs"
        (( merged && upstream )) && step "Pulling the merged pull requests" "$rlog-git.log" git -C "$repo" pull --ff-only
    else
        say "${D}No gh: not looking for Dependabot pull requests${X}"
    fi

    # Each package folder: baseline build, upgrade, rebuild, compare.
    i=0
    while IFS= read -r pkg; do
        i=$((i + 1))
        pname="${pkg#"$root"/}"
        ind='  '
        printf '\n%s%sPackage %s%s\n' "$ind" "$B" "$pname" "$X"
        ind='    '
        builds=0
        jq -e '.scripts.build' "$pkg/package.json" >/dev/null 2>&1 && builds=1
        # Repo and package number both: two repos may each have a "site" folder.
        log="$work/$n.$i-$(basename "$pkg")"

        if (( builds )); then
            if ! step "npm ci (installing the current lock file)" "$log-before.log" indir "$pkg" npm ci \
               || ! step "Baseline build, to compare against" "$log-before.log" indir "$pkg" npm run build; then
                note "${R}$pname: baseline build failed, see $log-before.log${X}"; failed=1
                continue
            fi
            if [[ -d "$pkg/dist" ]]; then
                rm -rf "$log-dist"   # cp -R into an existing folder nests inside it
                cp -R "$pkg/dist" "$log-dist"
                say "${D}Kept dist/ ($(find "$log-dist" -type f | wc -l | tr -d ' ') files) to compare against${X}"
            fi
        else
            say "${D}No build script: upgrade only${X}"
        fi

        # Try minor+patch; if it will not install, build or check, undo it and
        # try patch only; if that fails too, undo it and leave it for a person.
        outcome="" minor_why="" bumps=""
        for target in minor patch; do
            [[ $target == minor ]] && what="minor and patch releases" || what="patch releases only"
            if [[ $target == minor ]]; then
                if step "Looking for newer minor and patch releases" "$log-ncu.log" \
                        indir "$pkg" npx -y npm-check-updates@latest --target minor; then
                    bumps="$(grep -- '→' "$log-ncu.log" | sed 's/^ *//')"
                    if [[ -n "$bumps" ]]; then
                        say "$(grep -c . <<<"$bumps") to raise in package.json:"
                        while IFS= read -r b; do say "  $b"; done <<<"$bumps"
                    else
                        say "${D}package.json ranges already allow the newest; npm update may still move the lock file${X}"
                    fi
                fi
            else
                say "${Y}Falling back to $what${X}"
            fi
            il="$log-$target-install.log"
            why=""
            if ! step "Raising package.json to the newest $what" "$il" \
                    indir "$pkg" npx -y npm-check-updates@latest -u --target "$target"; then
                why="npm-check-updates failed, see $il"
            elif ! step "npm install" "$il" indir "$pkg" npm install \
                 && ! { grep -q ERESOLVE "$il" \
                        && step "Unlocking the raised packages in the lock file" "$il" unlock_raised "$repo" "$pkg" \
                        && step "npm install, again" "$il" indir "$pkg" npm install; }; then
                why="npm install failed, see $il"
            elif ! step "npm update (within the ranges)" "$il" indir "$pkg" npm update; then
                why="npm update failed, see $il"
            elif [[ -z "$(git -C "$repo" status --porcelain -- "$pkg")" ]]; then
                [[ -z "$minor_why" ]] && { outcome="current"; break; }
                why="no patch releases to fall back on"
            elif (( ! builds )); then
                outcome="$target"; break
            elif ! step "Building with the upgrades" "$log-$target-build.log" indir "$pkg" npm run build; then
                why="build failed, see $log-$target-build.log"
            elif jq -e '.scripts.check' "$pkg/package.json" >/dev/null 2>&1 \
                    && ! step "npm run check" "$log-$target-check.log" indir "$pkg" npm run check; then
                why="npm run check failed, see $log-$target-check.log"
            else
                outcome="$target"; break
            fi
            say "${Y}$target upgrade: $why${X}"
            step "Undoing it: restoring package.json and the lock file" "$log-undo.log" \
                git -C "$repo" checkout -- "$pkg/package.json" "$pkg/package-lock.json"
            step "Undoing it: npm ci" "$log-undo.log" indir "$pkg" npm ci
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
        say "Changes to package.json:"
        git -C "$repo" --no-pager diff -U0 -- "$pkg/package.json" | grep '^[-+] ' | sed "s/^/$ind  /" \
            || say "  ${D}none; only the lock file moved${X}"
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
            head -5 "$log-dist.diff" | sed "s|$work/||; s|$root/||; s/^/$ind  /"
        fi
    done < <(packages_in "$repo")
    ind='  '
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
        if ! step "Committing" "$rlog-git.log" git -C "$repo" commit -m "$msg" \
           || ! step "Pushing $branch" "$rlog-git.log" git -C "$repo" push; then
            note "${R}$name: commit or push failed${X}"; failed=1
            continue
        fi
    elif (( merged == 0 )) && [[ "$(git -C "$repo" rev-list --count '@{u}..HEAD')" != 0 ]]; then
        step "Pushing $branch" "$rlog-git.log" git -C "$repo" push
    fi
    step "Fetching $default" "$rlog-git.log" git -C "$repo" fetch origin "$default"
    if git -C "$repo" diff --quiet "origin/$default" HEAD; then
        note "${G}$name: $branch already matches $default, no pull request needed${X}"
        continue
    fi
    body="$(printf '%s\n' "${summary[@]}" | grep -F -- "${name}" | sed $'s/\033\\[[0-9;]*m//g; s/^/- /')"
    body+=$'\n\nOpened by npmup-all.sh. Merge after reviewing; merging may deploy.'
    existing="$(cd "$repo" && gh pr list --base "$default" --head "$branch" --state open --json url --jq '.[0].url' </dev/null)"
    if [[ -n "$existing" ]]; then
        step "Commenting on $existing" "$rlog-gh.log" indir "$repo" gh pr comment "$existing" --body "$body"
        note "${G}$name: pushed to the open pull request $existing${X}"
    elif step "Opening a pull request $branch → $default" "$rlog-pr.log" indir "$repo" gh pr create \
                 --base "$default" --head "$branch" --title "Dependencies: minor and patch upgrades" --body "$body"; then
        note "${G}$name: pull request opened, $(grep -o 'https://[^ ]*' "$rlog-pr.log" | tail -1)${X}"
    else
        note "${R}$name: could not open the pull request${X}"; failed=1
    fi
done
ind='  '

printf '\n%sSummary%s\n' "$B" "$X"
printf '  %s\n' "${summary[@]}"
printf '\nMajors are never upgraded here: see npmup-all.sh --status.\n'
if (( open_pr )); then
    printf 'Check any dist/ change in the pull requests before merging them.\n'
else
    printf 'Nothing is committed. Check any dist/ change, then commit and push.\n'
fi
exit "$failed"
