#!/usr/bin/env bash
# uvup-all.sh: run `uvup` (uv lock --upgrade; uv sync) in every uv project at or
# below a folder, test the upgrade, put the upgraded uv.lock into a pull request
# and merge it once every check is green. Run with --help.

# The workers (upgrade_unit, test_one, merge_one) are started by name through
# run_parallel, which ShellCheck cannot follow.
# shellcheck disable=SC2329

# The whole script is one { ... } block, so bash reads all of it before
# running any: editing the file while a run is going cannot derail that run.
{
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

# How often to look at a pull request's checks, and for how long, in seconds;
# then the waits between merge attempts while the rulesets still say no.
CHECK_INTERVAL="${UVUP_CHECK_INTERVAL:-20}"
CHECK_TIMEOUT="${UVUP_CHECK_TIMEOUT:-1800}"
MERGE_WAITS="${UVUP_MERGE_WAITS:-30 60 120}"
# The waits between attempts to read a pull request from GitHub.
API_WAITS="${UVUP_API_WAITS:-2 5 15}"

# How many repositories to upgrade or test at once: one per CPU core.
JOBS="${UVUP_JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)}"

usage() {
    cat <<EOT
${B}uvup-all.sh${X}  upgrade every uv project's lockfile and venv

${B}USAGE${X}
  uvup-all.sh ${C}[option]${X} ${C}[folder]${X}     ${D}folder defaults to the one holding rattle-bag/${X}

${B}OPTIONS${X}
  ${C}(none)${X}       upgrade and test; open a pull request, merge it when green,
               then merge Dependabot's green ones and republish mirrors
  ${C}--no-merge${X}   as above, but stop once the pull requests are open
  ${C}--status${X}     report only: upgrades waiting (and whether the open pull request
               has them), venv, how far uvup got, comments to answer, whether
               Dependabot's pull requests are covered by uvup, git state
  ${C}--no-pr${X}      upgrade and test only; commits nothing
  ${C}-h, --help${X}   show this help

${B}PASSES${X}  ${D}each runs across every repository before the next begins${X}
  ${G}1 upgrade${X}   check it is on the default branch with nothing uncommitted, pull,
              then uv lock --upgrade and uv sync ${D}(with the flags in its tests.yml)${X}
  ${G}2 test${X}      uv run pytest -q in each project whose lockfile changed: the quick
              tests (-m "not slow"), as CI runs them all before pass 4 merges;
              every test with --no-pr
  ${G}3 commit${X}    raise each upgraded project's patch version; commit it and uv.lock
              onto the branch ${C}${PR_BRANCH}${X}, rebuilt from the default branch;
              push, open a pull request (or update the open one), return to
              the default branch and uv sync back to its lockfile
  ${G}4 merge${X}     wait for each pull request's checks; if all pass and no comment
              waits for an answer, squash-merge it and pull
  ${G}5 Dependabot${X}  the same for each pull request Dependabot still has open, major
              versions included; one that pass 4 made redundant is skipped
  ${G}6 mirrors${X}   where Dependabot has a pull request open on a published mirror
              ${D}(a folder X beside X-private)${X}: make the same change in X-private
              through a pull request, merge it when green, then run its
              ${C}tools/publish.sh${X}, so that Dependabot closes its own
  Passes 1, 2, 4 and 5 run ${C}UVUP_JOBS${X} repositories at once ${D}(default: one per CPU core;
  every pull request is watched at once)${X}. Passes 3 and 6 run one at a time, as
  commit signing through 1Password fails when done in parallel.
  The summary ends with every open security alert Dependabot has raised, and
  whether a fixed version exists ${D}(one whose fix is already merged is left out)${X}.
  Only one run at a time: a second stops at once ${D}(--status always works)${X}.
  A repository not on its default branch, or with uncommitted work, is upgraded
  and tested, just not committed. One whose tests fail (or that has no tests/)
  gets ${C}${PR_BRANCH}${X} committed locally, never pushed, and is listed under ${R}Needs help${X};
  so is any failed check or unanswered comment, and any repository whose last
  Dependabot job was cancelled ${D}(it would otherwise pass for having nothing open)${X}.

${B}NEVER${X}
  ${R}✗${X} merges past a failed or pending check  ${D}nor bypasses a ruleset${X}
  ${R}✗${X} merges with a comment unanswered       ${D}or a review thread unresolved${X}
  ${R}✗${X} merges a Dependabot branch holding anybody else's commits
  ${R}✗${X} pushes a lockfile whose tests failed
  ${R}✗${X} commits anything but uv.lock           ${D}and the version line of pyproject.toml; in pass 6, workflows${X}
  ${R}✗${X} merges into a published mirror         ${D}only its publish script writes to it${X}
  ${R}✗${X} publishes other work                   ${D}if more than uv.lock, versions and workflows is waiting, pass 6 stops;
                                           a repository's own git hooks may still publish on a pull${X}

${B}NEEDS${X}  uv, git ${D}·${X} gh for pull requests
EOT
}

# A blank line before and after everything the script prints.
echo
trap echo EXIT

status_only=0 open_pr=1 do_merge=1
case "${1:-}" in
    -h|--help)  usage; exit 0 ;;
    --status)   status_only=1; shift ;;
    --no-pr)    open_pr=0 do_merge=0; shift ;;
    --no-merge) do_merge=0; shift ;;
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

# One run at a time: two would switch branches and commit in the same folders.
# The lock is a symbolic link naming the process that holds it, as making one
# either works or fails in a single step. --status changes nothing, so it needs
# no lock. One left by a run that was killed is taken over.
lock="${UVUP_LOCK:-${XDG_CACHE_HOME:-$HOME/.cache}/uvup-all.lock}"
lock_holder() { readlink "$lock" 2>/dev/null | sed 's/^pid-//'; }
unlock() { [[ "$(lock_holder)" != "$$" ]] || rm "$lock"; }
if (( ! status_only )); then
    mkdir -p "$(dirname "$lock")"
    holder=""
    for _ in 1 2; do
        ln -sn "pid-$$" "$lock" 2>/dev/null && break
        holder="$(lock_holder)"
        [[ -n "$holder" ]] || continue
        [[ "$(ps -p "$holder" -o command= 2>/dev/null)" == *uvup* ]] && break
        rm "$lock"
    done
    if [[ "$(lock_holder)" != "$$" ]]; then
        printf '%suvup-all.sh is already running%s' "$Y" "$X" >&2
        started="$(ps -p "${holder:-0}" -o etime= 2>/dev/null | tr -d ' ')"
        [[ -n "$started" ]] && printf '  %sprocess %s, for %s so far%s' "$D" "$holder" "$started" "$X" >&2
        printf '\nNothing was changed. Wait for it to finish, then run this again;\n' >&2
        printf 'uvup-all.sh --status works meanwhile.\n' >&2
        [[ -n "$started" ]] || printf 'If none is running, remove %s\n' "$lock" >&2
        exit 1
    fi
    trap 'unlock; echo' EXIT
fi

projects=()
while IFS= read -r project; do
    projects+=("$(dirname "$project")")
done < <(find "$root" -name pyproject.toml -not -path '*/.venv*/*' -not -path '*/node_modules/*' | sort)

# The git repository holding a folder, or nothing if it is not in one.
repo_of() { git -C "$1" rev-parse --show-toplevel 2>/dev/null; }

# A folder X beside a folder X-private is a published mirror of it: anything
# changed there is overwritten by the next publish, so changes are made in
# X-private and published (pass 6).
is_mirror() { [[ -d "$(dirname "$1")/$(basename "$1")-private" ]]; }

have_gh=0
command -v gh >/dev/null 2>&1 && have_gh=1

# Open Dependabot pull requests into a branch of a repository (by default the
# current one), as "number<TAB>branch<TAB>url<TAB>title" lines. Prints nothing
# without gh or outside a repository; fails if GitHub cannot be read.
dependabot_prs() {
    (( have_gh )) || return 0
    local branch="${2:-}"
    [[ -n "$branch" ]] || branch="$(git -C "$1" branch --show-current 2>/dev/null)"
    [[ -n "$branch" ]] || return 0
    (cd "$1" && gh pr list --base "$branch" --author 'app/dependabot' --state open \
        --json number,headRefName,url,title \
        --jq '.[] | "\(.number)\t\(.headRefName)\t\(.url)\t\(.title)"' 2>/dev/null)
}

# Whether Dependabot's newest finished update job in a repository was cancelled,
# for then "no pull requests open" says nothing. Prints "waited" if it sat for a
# day without a runner (GitHub's limit), "cancelled" if stopped sooner, then the
# date; nothing if all is well or GitHub cannot be read.
dependabot_stall() {
    (( have_gh )) || return 0
    (cd "$1" && gh api 'repos/{owner}/{repo}/actions/runs?event=dynamic&per_page=100' --jq '
        [.workflow_runs[] | select((.path | endswith("/dependabot-updates")) and .status == "completed")][0]
        | select(. != null and .conclusion == "cancelled")
        | "\(if (.updated_at | fromdateiso8601) - (.created_at | fromdateiso8601) >= 86000
              then "waited" else "cancelled" end)\t\(.created_at[:10])"' 2>/dev/null)
}

# Open Dependabot security alerts on a repository, as "package<TAB>version
# locked<TAB>severity<TAB>first fixed version, or -<TAB>url<TAB>summary" lines.
# An alert closes a little after its fix is merged, so one whose fix is in the
# uv.lock at HEAD already is left out. Nothing for a repository that is not on
# GitHub; fails if the alerts cannot be read.
security_alerts() {
    local rows pkg severity fixed file url about have
    (( have_gh )) || return 0
    [[ "$(git -C "$1" remote get-url origin 2>/dev/null)" == *github.com[:/]* ]] || return 0
    rows="$(cd "$1" && gh api --paginate 'repos/{owner}/{repo}/dependabot/alerts?state=open&per_page=100' --jq '
        .[] | [.dependency.package.name,
               (.security_advisory.severity | if . == "medium" then "moderate" else . end),
               (.security_vulnerability.first_patched_version.identifier // "-"),
               .dependency.manifest_path, .html_url, .security_advisory.summary] | @tsv' 2>/dev/null)" || return 1
    while IFS=$'\t' read -r pkg severity fixed file url about; do
        [[ -n "$pkg" ]] || continue
        have=""
        if [[ "$file" == *uv.lock ]]; then
            file="${file%uv.lock}"
            # The oldest, where a lockfile holds several versions.
            have="$(lock_versions "$1" HEAD "${file%/}" | awk -v p="$pkg" '$1 == p { print $2 }' | sort -V | head -n 1)"
            [[ -n "$have" && "$fixed" != - ]] && version_ge "$have" "$fixed" && continue
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$pkg" "${have:--}" "$severity" "$fixed" "$url" "$about"
    done <<<"$rows"
}

# What to do about it, given its first word.
stall_advice() {
    if [[ "$1" == waited ]]; then
        printf 'no runner took it: on GitHub, Settings > Advanced Security > Runner type should be the standard one'
    else
        printf 'see the Dependabot runs on the Actions page of the repository on GitHub'
    fi
}
stall_retry="then Insights > Dependency graph > Dependabot > Check for updates, to try it again"

# Raise the patch number of a project's own version (X.Y.Z in the [project]
# table of pyproject.toml) and record it in uv.lock, which keeps every other
# pin. Prints "old new"; nothing for a project without such a version.
bump_patch() {
    local file="$1/pyproject.toml" old new
    old="$(awk '/^\[/ { p = ($0 == "[project]") }
                p && /^version *= *"[0-9]+\.[0-9]+\.[0-9]+"/ { split($0, q, "\""); print q[2]; exit }' "$file")"
    [[ -n "$old" ]] || return 0
    new="${old%.*}.$((10#${old##*.} + 1))"
    awk -v old="\"$old\"" -v new="\"$new\"" '/^\[/ { p = ($0 == "[project]") }
        p && !done && /^version *=/ { done = sub(old, new) } { print }' "$file" >"$work/pyproject.toml" || return 1
    cat "$work/pyproject.toml" >"$file" && (cd "$1" && uv lock -q) || return 1
    printf '%s %s\n' "$old" "$new"
}

# "name version" for each package in the uv.lock of a project folder (relative
# to its repository, "" for the top) at a git ref; nothing if there is none.
lock_versions() {
    { if [[ -n "$2" ]]; then git -C "$1" show "$2:${3:+$3/}uv.lock"; else cat "$1/uv.lock"; fi; } 2>/dev/null | awk '
        /^\[\[package\]\]/ { p = 1; n = ""; next }
        p && /^name = /    { n = $3; gsub(/"/, "", n); next }
        p && /^version = / { v = $3; gsub(/"/, "", v); print n, v; p = 0 }'
}

# A project's uv.lock against the one committed at HEAD, as uv's own lines
# ("Updated pkg vA -> vB", "Added pkg vB", "Removed pkg vA"), sorted by name.
# Measured against HEAD, so a uv.lock already upgraded by an interrupted run
# still counts as changed, and gets tested and described.
lock_changes() {
    local repo rel
    repo="$(repo_of "$1")" rel="${1#"$repo"}" rel="${rel#/}"
    awk 'NR == FNR { if ($1 != "") o[$1] = $2; next }
         $1 != ""  { n[$1] = $2 }
         END {
             for (k in n) if (!(k in o)) print "Added " k " v" n[k]
                          else if (o[k] != n[k]) print "Updated " k " v" o[k] " -> v" n[k]
             for (k in o) if (!(k in n)) print "Removed " k " v" o[k]
         }' <(lock_versions "$repo" HEAD "$rel"; echo) \
            <(lock_versions "$1" "" "" 2>/dev/null; echo) | sort -k2
}

# Is version $1 the same as or newer than version $2?
version_ge() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" ]]; }

# Feedback on a pull request still waiting for an answer, as one line ("" if
# none): comments from anyone else since the last commit or reply of yours
# (Dependabot's own remarks aside), unresolved review threads, and requests
# for changes. Fails if GitHub cannot be read.
ME=""
# The $ names below belong to GraphQL and jq, not to the shell.
# shellcheck disable=SC2016
pr_feedback() {
    [[ -n "$ME" ]] || ME="$(gh api user --jq .login 2>/dev/null)"
    (cd "$1" && gh api graphql -F owner='{owner}' -F name='{repo}' -F n="$2" -f query='
        query($owner: String!, $name: String!, $n: Int!) {
          repository(owner: $owner, name: $name) { pullRequest(number: $n) {
            commits(last: 1) { nodes { commit { committedDate } } }
            reviewThreads(first: 100) { nodes { isResolved } }
            latestReviews(first: 50) { nodes { state } }
            comments(last: 100) { nodes { createdAt author { login } } }
          } } }' --jq '
        .data.repository.pullRequest as $p
        | ([$p.commits.nodes[].commit.committedDate]
           + [$p.comments.nodes[] | select(.author.login == "'"$ME"'") | .createdAt] | max) as $since
        | [$p.comments.nodes[] | select(.author.login != "'"$ME"'" and .author.login != "dependabot" and .createdAt > $since)
           | .author.login // "ghost"] as $o
        | ([$p.reviewThreads.nodes[] | select(.isResolved | not)] | length) as $t
        | ([$p.latestReviews.nodes[] | select(.state == "CHANGES_REQUESTED")] | length) as $c
        | [ (if ($o | length) > 0 then "\($o | length) comment\(if ($o | length) > 1 then "s" else "" end) from \($o | unique | join(", "))" else empty end),
            (if $t > 0 then "\($t) unresolved thread\(if $t > 1 then "s" else "" end)" else empty end),
            (if $c > 0 then "changes requested" else empty end) ] | join(", ")' 2>/dev/null)
}

# The flags of the first `uv sync` in a project's CI workflow, so the local venv
# matches the one CI tests (mail-triage needs --all-extras, for one).
sync_flags() {
    local repo file
    repo="$(repo_of "$1")"
    file="${repo:-$1}/.github/workflows/tests.yml"
    [[ -f "$file" ]] || return 0
    grep -m1 -oE 'uv sync( +--?[A-Za-z0-9][-A-Za-z0-9=]*)*' "$file" | sed 's/^uv sync *//'
}

# uv sync in a project, with its CI flags and any extra arguments.
sync() {
    local dir="$1" flags=()
    shift
    read -ra flags <<<"$(sync_flags "$dir")"
    (cd "$dir" && uv sync ${flags[@]+"${flags[@]}"} "$@")
}

# Run a project's tests into a log: 0 passed, 1 failed, 2 there are no tests.
# With a pull request to come, the tests marked slow are left to its CI, which
# runs them all before anything is merged; otherwise nothing else would.
run_tests() {
    local tier=()
    [[ -d "$1/tests" ]] || return 2
    (( open_pr )) && tier=(-m 'not slow')
    # A wide COLUMNS keeps pytest from cutting its one-line failure reasons short.
    { sync "$1" -q && (cd "$1" && COLUMNS=160 PYTHONUNBUFFERED=1 uv run pytest -q ${tier[@]+"${tier[@]}"}); } >"$2" 2>&1 || return 1
}

# The last line of pytest's report, without its rule. A pass is set in columns,
# the count and the time right-aligned, with anything else dim after them:
# "  158 passed    3.20s  4 slow left to CI". Other lines are left as they are.
pytest_result() {
    local line others
    line="$(grep -v '^\s*$' "$1" | tail -n 1 | sed -E 's/^=+ *//; s/ *=+$//')"
    if [[ "$line" =~ ^([0-9]+)\ passed(,\ (.*))?\ in\ ([0-9.]+)s ]]; then
        others="$(sed -E 's/([0-9]+) deselected/\1 slow left to CI/' <<<"${BASH_REMATCH[3]}")"
        printf '%5d passed  %7.2fs%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[4]}" "${others:+  $D$others}"
    else
        printf '%s' "$line"
    fi
}

# A status line that is rewritten in place on a terminal and absent otherwise.
status_line() {
    [[ -t 1 ]] || return 0
    local cols="${COLUMNS:-$(tput cols 2>/dev/null || echo 100)}" text="$1"
    (( ${#text} > cols - 4 )) && text="${text:0:cols-5}…"
    printf '\r\033[K  %s%s%s' "$D" "$text" "$X"
}
clear_status() { [[ -t 1 ]] && printf '\r\033[K'; return 0; }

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
    printf '%-*s  %-22s  %-12s  %-24s  %-18s  %s' "$width" "Project" "Lockfile" "Venv" "uvup round" "Dependabot" "Git"
    printf '%s\n' "$X"

    # Details listed under the table, each "name<TAB>#n<TAB>what<TAB>detail".
    uncovered=() feedback=()
    stalled=()
    attention=0 to_pull=0 stuck=0
    for dir in "${projects[@]}"; do
        name="$(display "$dir")"
        repo="$(repo_of "$dir")"
        rel="${dir#"$repo"}" rel="${rel#/}"

        if is_mirror "${repo:-$dir}"; then
            cell "" "$width" "$name"; printf '  '
            open="$(dependabot_prs "${repo:-$dir}" | cut -f1 | sed 's/^/#/' | paste -sd' ' -)"
            if [[ -n "$open" ]]; then
                printf '%spublished mirror%s  %sDependabot %s to carry over and publish%s\n' "$D" "$X" "$Y" "$open" "$X"
                attention=1
            else
                printf '%spublished mirror, skipped%s\n' "$D" "$X"
            fi
            continue
        fi

        # Commits merged on GitHub but not yet pulled: until they are, the
        # local uv.lock is stale and the Lockfile column would mislead.
        behind=0
        if [[ -n "$repo" ]]; then
            git -C "$dir" fetch -q --prune origin 2>/dev/null
            behind=$(git -C "$dir" rev-list --count 'HEAD..@{u}' 2>/dev/null || echo 0)
        fi

        # The uvup pull request open in this repository, if any.
        up_num="" up_url=""
        if [[ -n "$repo" ]] && (( have_gh )); then
            IFS=$'\t' read -r up_num up_url < <(cd "$repo" && gh pr list --head "$PR_BRANCH" --state open \
                --json number,url --jq '.[0] // empty | "\(.number)\t\(.url)"' 2>/dev/null)
        fi

        # Lockfile: would `uv lock --upgrade` change anything, and is that
        # already in the open uvup pull request? "name version" per upgrade.
        targets=""
        if (( behind > 0 )); then
            lock_c=$Y lock_t="pull first"
        elif dry="$(cd "$dir" && uv lock --upgrade --dry-run 2>&1)"; then
            targets="$(sed -nE 's/^(Update|Add) ([^ ]+) .* v([^ ]+)$/\2 \3/p; s/^Add ([^ ]+) v([^ ]+)$/\1 \2/p' <<<"$dry")"
            n=$(grep -cE '^(Update|Add|Remove) ' <<<"$dry")
            if (( n == 0 )); then
                lock_c=$G lock_t="up to date"
            elif [[ -n "$up_num" ]]; then
                newer=$(grep -cvxF -f <(lock_versions "$repo" "origin/$PR_BRANCH" "$rel"; echo) <<<"$targets")
                if (( newer == 0 )); then
                    lock_c=$Y lock_t="in PR #$up_num"
                else
                    lock_c=$Y lock_t="in PR #$up_num, $newer newer"
                fi
                attention=1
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
        elif sync "$dir" --check >/dev/null 2>&1; then
            venv_c=$G venv_t="in sync"
        else
            venv_c=$Y venv_t="out of sync"
            attention=1
        fi

        # uvup round: how far the last run of this script got in this repository.
        # A local uvup branch committed "not pushed" means its tests failed; an
        # open pull request is waiting on its checks, failed them, or has
        # comments to answer; otherwise the last one merged.
        if [[ -z "$repo" ]]; then
            up_c=$D up_t="-"
        elif [[ "$(git -C "$repo" log -1 --format=%s "refs/heads/$PR_BRANCH" 2>/dev/null)" == *"not pushed"* ]]; then
            up_c=$R up_t="tests failed, local only"
            stuck=1
        elif (( ! have_gh )); then
            up_c=$D up_t="no gh"
        elif [[ -n "$up_num" ]]; then
            buckets="$(cd "$repo" && gh pr checks "$up_num" --json bucket --jq '.[].bucket' 2>/dev/null)"
            said="$(pr_feedback "$repo" "$up_num")"
            if [[ -n "$said" ]]; then
                up_c=$R up_t="#$up_num comments to answer"
                feedback+=("$name"$'\t'"#$up_num"$'\t'"$said"$'\t'"$up_url")
                stuck=1
            elif grep -qE '^(fail|cancel)$' <<<"$buckets"; then
                up_c=$R up_t="#$up_num checks failed"
                stuck=1
            elif [[ -z "$buckets" ]] || grep -q '^pending$' <<<"$buckets"; then
                up_c=$Y up_t="#$up_num checks running"
            else
                up_c=$Y up_t="#$up_num green, not merged"
            fi
            attention=1
        elif last="$(cd "$repo" && gh pr list --head "$PR_BRANCH" --state merged --limit 1 \
                       --json number,mergedAt --jq '.[0] // empty | "#\(.number) \(.mergedAt[:10])"' 2>/dev/null)" \
             && [[ -n "$last" ]]; then
            up_c=$G up_t="merged ${last% *}, $(date -j -f %Y-%m-%d "${last#* }" '+%-d %b' 2>/dev/null || echo "${last#* }")"
        else
            up_c=$D up_t="none yet"
        fi

        # Dependabot: open pull requests, and whether uvup already brings each
        # package they bump to the same version or newer. One that does is
        # closed by Dependabot itself once the uvup pull request is merged.
        if [[ -z "$repo" ]]; then
            dpb_c=$D dpb_t="-"
        elif (( ! have_gh )); then
            dpb_c=$D dpb_t="no gh"
        else
            open=0 separate=0
            main_lock="$(lock_versions "$repo" HEAD "$rel")"
            while IFS=$'\t' read -r num head url title; do
                [[ -n "$num" ]] || continue
                open=$((open + 1))
                said="$(pr_feedback "$repo" "$num")"
                [[ -n "$said" ]] && feedback+=("$name"$'\t'"#$num"$'\t'"$said"$'\t'"$url") && stuck=1
                git -C "$repo" fetch -q origin "+refs/heads/$head:refs/remotes/origin/$head" 2>/dev/null
                bumps="$(grep -vxF -f <(printf '%s\n' "$main_lock") <(lock_versions "$repo" "origin/$head" "$rel"))"
                why=""
                if [[ -z "$bumps" ]]; then
                    why="not a uv.lock change: merged separately, if its checks pass"
                else
                    while read -r pkg ver; do
                        want="$(awk -v p="$pkg" '$1 == p { print $2 }' <<<"$targets"$'\n'"$main_lock" | head -1)"
                        if [[ -z "$want" ]] || ! version_ge "$want" "$ver"; then
                            why+="${why:+; }$pkg $ver, uvup gives ${want:-none}"
                        fi
                    done <<<"$bumps"
                fi
                if [[ -n "$why" ]]; then
                    separate=$((separate + 1))
                    uncovered+=("$name"$'\t'"#$num"$'\t'"$title"$'\t'"$why"$'\n'"$url")
                fi
            done < <(dependabot_prs "$repo")
            stall="$(dependabot_stall "$repo")"
            [[ -n "$stall" ]] && stalled+=("$name"$'\t\t'"last job cancelled, ${stall#*$'\t'}"$'\t'"$(stall_advice "${stall%%$'\t'*}")"$'\n'"$stall_retry")
            if (( open == 0 )) && [[ -n "$stall" ]]; then
                dpb_c=$R dpb_t="job cancelled"
            elif (( open == 0 )); then
                dpb_c=$G dpb_t="none open"
            elif (( separate == 0 )); then
                dpb_c=$G dpb_t="$open open, in uvup"
            else
                dpb_c=$Y dpb_t="$open open, $separate separate"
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
        cell "$up_c" 24 "$up_t"; printf '  '
        cell "$dpb_c" 18 "$dpb_t"; printf '  '
        printf '%s%s%s\n' "$git_c" "$git_t" "$X"
    done

    # Under the table: one block per item, the second line indented under the
    # first's text, and the link dim.
    details() {
        local heading="$1" colour="$2" entry name num what rest detail
        shift 2
        printf '\n%s%s%s\n' "$B" "$heading" "$X"
        for entry in "$@"; do
            # Split by hand: read would run an empty number into its neighbour.
            rest="${entry%%$'\n'*}"
            name="${rest%%$'\t'*}" rest="${rest#*$'\t'}"
            num="${rest%%$'\t'*}" rest="${rest#*$'\t'}"
            what="${rest%%$'\t'*}" rest="${rest#*$'\t'}"
            detail="${entry#*$'\n'}"; [[ "$detail" == "$entry" ]] && detail=""
            printf '  %-*s  %s%-5s%s %s\n' "$width" "$name" "$C" "$num" "$X" "$what"
            [[ -n "$rest" ]] && printf '  %-*s        %s%s%s\n' "$width" "" "$colour" "$rest" "$X"
            [[ -n "$detail" ]] && printf '  %-*s        %s%s%s\n' "$width" "" "$D" "$detail" "$X"
        done
        return 0
    }
    (( ${#feedback[@]} )) && details "Comments to deal with" "$D" "${feedback[@]}"
    (( ${#uncovered[@]} )) && details "Dependabot pull requests uvup does not cover" "$Y" "${uncovered[@]}"
    (( ${#stalled[@]} )) && details "Dependabot is not running" "$Y" "${stalled[@]}"

    printf '\n'
    if (( to_pull )); then
        printf '%sSome projects are behind GitHub:%s git pull in each first, then check again.\n' "$Y" "$X"
    fi
    if (( stuck )); then
        printf '%sSome uvup rounds are stuck%s (tests or checks failed, or comments to answer):\n' "$R" "$X"
        printf 'these need help.\n'
    fi
    if (( attention )); then
        printf '%sSome projects need attention:%s run uvup-all.sh to upgrade, test and merge;\n' "$Y" "$X"
        printf 'Dependabot pull requests marked "in uvup" close themselves once it merges;\n'
        printf 'the others are merged in the same run if their checks pass.\n'
    fi
    if (( ${#stalled[@]} )); then
        names=""
        for entry in "${stalled[@]}"; do names+="${names:+, }${entry%%$'\t'*}"; done
        printf '%sDependabot is not running in %s%s, so updates there are being missed.\n' "$R" "$names" "$X"
    fi
    (( attention || to_pull || stuck || ${#stalled[@]} )) && exit 1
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

# The projects inside one unit.
members_of() {
    local dir u
    for dir in "${projects[@]}"; do
        u="$(repo_of "$dir")"
        [[ "${u:-$dir}" == "$1" ]] && printf '%s\n' "$dir"
    done
}

# Each member back in step with the lockfile now checked out.
resync() {
    local dir
    while IFS= read -r dir; do sync "$dir" -q; done < <(members_of "$1")
}

work="$(mktemp -d -t uvup)"
summary=() help=() merged=() opened=() uncommitted=()
failed=0 upgraded=0 current=0 prs=0 dpb=0 dpb_merged=0
# Whether this run merges: Dependabot's pull requests are then dealt with in
# pass 5, and otherwise only reported.
merging=$(( do_merge && open_pr ))
note() { summary+=("$1"); }
# Something only a person can sort out: "name: headline", then detail lines.
# Kept plain, tab-separated; laid out and coloured at the end.
needs_help() { local IFS=$'\t'; help+=("$*"); failed=1; }
# A heading for each of the six passes.
# (The first follows the script's own opening blank line.)
phase() { (( $1 > 1 )) && printf '\n'; printf '%s%s%s  %s%s\n' "$B$C" "$1" "$X$B" "$2" "$X"; }

# The work runs in passes, each across every repository before the next
# starts: upgrade all, test all, commit and open pull requests, then merge.
# Upgrading, testing and merging run several repositories at once; committing
# runs one at a time, as the 1Password SSH agent fails commits signed in
# parallel. What each pass learns about unit i is kept at index i of these.
st_skip=() st_pr_ok=() st_default=() st_no_pr=() st_changes=() st_changed=()
st_ufail=() st_tfail=()

# Run "fn index" for each index given, in the background, at most "limit" at
# once. Each writes its output to $work/fn.index.out and its exit status to
# .rc. As each one finishes, "report index" shows its result straight away;
# meanwhile a status line names those still running, each as "label index"
# gives it (with any progress it knows), and the time so far.
run_parallel() {
    local fn="$1" limit="$2" what="$3" label="$4" report="$5" i names start=$SECONDS
    shift 5
    local queue=("$@") running=() still=()
    while (( ${#queue[@]} + ${#running[@]} )); do
        while (( ${#queue[@]} && ${#running[@]} < limit )); do
            i="${queue[0]}" queue=("${queue[@]:1}")
            ( "$fn" "$i" >"$work/$fn.$i.out" 2>&1
              echo $? >"$work/$fn.$i.rc.part" && mv "$work/$fn.$i.rc.part" "$work/$fn.$i.rc" ) &
            running+=("$i")
        done
        still=()
        for i in "${running[@]}"; do
            if [[ -f "$work/$fn.$i.rc" ]]; then
                clear_status
                "$report" "$i"
            else
                still+=("$i")
            fi
        done
        running=(${still[@]+"${still[@]}"})
        if (( ${#running[@]} )); then
            names=""
            for i in "${running[@]}"; do names+="${names:+, }$("$label" "$i")"; done
            status_line "$(printf '%s %s  %dm%02ds' "$what" "$names" \
                $(((SECONDS - start) / 60)) $(((SECONDS - start) % 60)))"
            sleep 0.5
        fi
    done
    wait
    clear_status
}

# The width of the longest repository name, to align the one-line passes.
nw=4
for unit in "${units[@]}"; do
    name="$(display "$unit")"
    (( ${#name} > nw )) && nw=${#name}
done
label_cell() { printf '  %s%-*s%s  ' "$C" "$nw" "$1" "$X"; }

# ------------------------------------------------------------ pass 1: upgrade
# One unit, in the background: can it take a pull request, then upgrade each
# project in it. Leaves its findings in $work/upgrade_unit.i.vars.
upgrade_unit() {
    local unit="${units[$1]}" dir members=() is_repo=0 log changed n prefix line branch
    pr_ok=0 default="" no_pr="" changes="" changed_dirs="" ufail=0 counts="" fails="" dpbs=""
    while IFS= read -r dir; do members+=("$dir"); done < <(members_of "$unit")
    [[ "$(repo_of "$unit")" == "$unit" ]] && is_repo=1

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
            # A uv.lock left changed by an earlier, interrupted run does not
            # count: it is upgraded again here and committed like any other.
            elif [[ -n "$(git -C "$unit" status --porcelain -- . ':!*uv.lock')" ]]; then
                no_pr="uncommitted changes"
            elif ! git -C "$unit" pull -q --ff-only; then
                no_pr="pull failed"
            else
                pr_ok=1
            fi
        fi
    fi

    for dir in "${members[@]}"; do
        (( ${#members[@]} > 1 )) && printf -- '-- %s\n' "$(display "$dir")"
        log="$work/lock.$(basename "$dir").log"
        if ! (cd "$dir" && uv lock --upgrade 2>&1 | tee "$log") || ! sync "$dir"; then
            fails+="$dir"$'\n' ufail=1
            continue
        fi
        if [[ -n "$(repo_of "$dir")" ]]; then
            changed="$(lock_changes "$dir")"
        else
            changed="$(grep -E '^(Updated|Added|Removed) ' "$log")"
        fi
        n=0
        [[ -n "$changed" ]] && n=$(grep -c . <<<"$changed")
        counts+="$dir"$'\t'"$n"$'\n'
        (( n )) || continue
        changed_dirs+="$dir"$'\n'
        if (( ${#members[@]} > 1 )); then
            prefix="$(display "$dir"): "
            changed="$(while IFS= read -r line; do printf '%s%s\n' "$prefix" "$line"; done <<<"$changed")"
        fi
        changes+="$changed"$'\n'
    done
    (( is_repo )) && dpbs="$(dependabot_prs "$unit")"
    declare -p pr_ok default no_pr changes changed_dirs ufail counts fails dpbs >"$work/upgrade_unit.$1.vars"
}

# uv's own "Updated pkg vA -> vB" lines (each maybe led by "project: "), as a
# small table under the repository's line: names aligned, old version dim,
# new one green. Widths are measured on the plain text, colour added after.
package_table() {
    local line kind pkg old new pw=0 ow=0 rows=()
    while IFS= read -r line; do
        line="$(sed -E 's/^.*: (Updated|Added|Removed) /\1 /' <<<"$line")"
        read -r kind pkg old _ new <<<"$line"
        [[ -n "$pkg" ]] || continue
        old="${old#v}" new="${new#v}"
        rows+=("$kind"$'\t'"$pkg"$'\t'"$old"$'\t'"$new")
        (( ${#pkg} > pw )) && pw=${#pkg}
        (( ${#old} > ow )) && ow=${#old}
    done <<<"$1"
    for line in ${rows[@]+"${rows[@]}"}; do
        IFS=$'\t' read -r kind pkg old new <<<"$line"
        printf '  %-*s    %-*s  ' "$nw" "" "$pw" "$pkg"
        case $kind in
            Updated) printf '%s%*s  →%s  %s%s%s\n' "$D" "$ow" "$old" "$X" "$G" "$new" "$X" ;;
            Added)   printf '%s%*s   %s  %s%s added%s\n' "$D" "$ow" "" "$X" "$G" "$old" "$X" ;;
            *)       printf '%s%*s  →  removed%s\n' "$D" "$ow" "$old" "$X" ;;
        esac
    done
    return 0
}

# One unit's upgrade, shown as soon as it finishes.
show_upgrade() {
    local i="$1" name total dir n aside num title
    local pr_ok default no_pr changes changed_dirs ufail counts fails dpbs
    name="$(display "${units[$i]}")"
    label_cell "$name"
    if [[ ! -f "$work/upgrade_unit.$i.vars" ]]; then
        printf '%s✗ stopped part way%s\n' "$R" "$X"
        tail -n 8 "$work/upgrade_unit.$i.out" | sed "s/^/      ${D}/; s/\$/${X}/"
        needs_help "$name: the upgrade stopped part way" "see the uv output above"
        st_ufail[i]=1
        return 0
    fi
    # shellcheck disable=SC1090  # written by upgrade_unit above; locals here
    source "$work/upgrade_unit.$i.vars"
    st_pr_ok[i]=$pr_ok st_default[i]="$default" st_no_pr[i]="$no_pr" st_changes[i]="$changes"
    st_changed[i]="$changed_dirs" st_ufail[i]=$ufail

    total=0
    while IFS=$'\t' read -r dir n; do
        [[ -n "$dir" ]] || continue
        total=$((total + n))
        if (( n )); then upgraded=$((upgraded + 1)); else current=$((current + 1)); fi
    done <<<"$counts"
    aside=""
    [[ -n "$no_pr" ]] && aside="  ${Y}no pull request: $no_pr${X}"
    if (( ufail )); then
        printf '%s✗ upgrade failed%s%s\n' "$R" "$X" "$aside"
        grep -vE '^(Resolved|Checked|Prepared|Audited) ' "$work/upgrade_unit.$i.out" | tail -n 8 \
            | sed "s/^/      ${D}/; s/\$/${X}/"
        while IFS= read -r dir; do
            [[ -n "$dir" ]] && needs_help "$(display "$dir"): the upgrade failed" "see the uv output above"
        done <<<"$fails"
    elif (( total )); then
        printf '%s✓ %d package%s upgraded%s%s\n' "$G" "$total" "$([[ $total == 1 ]] || echo s)" "$X" "$aside"
        package_table "$changes"
    else
        printf '%sup to date%s%s\n' "$D" "$X" "$aside"
    fi
    # Dependabot's pull requests: only reported here, unless pass 5 will run.
    (( merging )) && return 0
    while IFS=$'\t' read -r num _ _ title; do
        [[ -n "$num" ]] && note "${Y}$name: Dependabot #$num open: $title${X}" && dpb=$((dpb + 1))
    done <<<"$dpbs"
}
label_upgrade() { display "${units[$1]}"; }

phase 1 "Upgrade"
todo=()
for i in "${!units[@]}"; do
    st_skip[i]=0 st_pr_ok[i]=0 st_default[i]="" st_no_pr[i]="" st_changes[i]="" st_changed[i]=""
    st_ufail[i]=0 st_tfail[i]=0
    if is_mirror "${units[$i]}"; then
        st_skip[i]=1
        label_cell "$(display "${units[$i]}")"
        printf '%spublished mirror, left alone%s\n' "$D" "$X"
        continue
    fi
    todo+=("$i")
done
run_parallel upgrade_unit "$JOBS" "Upgrading:" label_upgrade show_upgrade ${todo[@]+"${todo[@]}"}

# --------------------------------------------------------------- pass 2: test
# Every project whose lockfile changed, before anything is committed.
t_unit=() t_dir=()
for i in "${!units[@]}"; do
    (( st_skip[i] || st_ufail[i] )) && continue
    while IFS= read -r dir; do
        [[ -n "$dir" ]] && t_unit+=("$i") && t_dir+=("$dir")
    done <<<"${st_changed[i]}"
done
test_one() { run_tests "${t_dir[$1]}" "$work/test.$1.log"; }

# What failed, from a pytest log: its one-line "FAILED test - reason" summaries
# (at most 8), or failing those (a collection or sync error) the last lines
# that are not rules or progress dots. Dim, under the repository's result.
failures() {
    local lines n pad
    pad="$(printf '%*s' $((nw + 6)) '')"
    lines="$(grep -E '^(FAILED|ERROR) ' "$1" | sed -E 's/^(FAILED|ERROR) //')"
    [[ -n "$lines" ]] || lines="$(grep -vE '^[[:space:]]*$|^[=_-]{3,}|^[.FEsx]+ *(\[ *[0-9]+%\])?$' "$1" | tail -n 6)"
    n=$(grep -c . <<<"$lines")
    head -n 8 <<<"$lines" | while IFS= read -r line; do printf '%s%s%s%s\n' "$pad" "$D" "$line" "$X"; done
    (( n > 8 )) && printf '%s%s… and %d more%s\n' "$pad" "$D" $((n - 8)) "$X"
    return 0
}

# One project's tests, shown as soon as they finish.
show_test() {
    local k="$1" i tlog label rc
    i="${t_unit[$k]}" tlog="$work/test.$k.log" label="$(display "${t_dir[$k]}")"
    rc="$(cat "$work/test_one.$k.rc" 2>/dev/null || echo 1)"
    label_cell "$label"
    case $rc in
        0)  printf '%s✓ %s%s\n' "$G" "$(pytest_result "$tlog")" "$X" ;;
        2)  printf '%s✗ no tests/ folder%s\n' "$R" "$X"
            needs_help "$label: has no tests, so its upgrade cannot be checked" \
                "add a tests/ folder and .github/workflows/tests.yml (copy one from a sibling repo)"
            st_tfail[i]=1 ;;
        *)  printf '%s✗ %s%s\n' "$R" "$(pytest_result "$tlog")" "$X"
            failures "$tlog"
            needs_help "$label: tests failed on the upgraded lockfile" "full log: $tlog"
            st_tfail[i]=1 ;;
    esac
}
# A running suite as "name 143 run, 75%": the tests pytest has reported so far
# (its progress characters, the line being written included), and the last
# percentage it printed. "name starting" while the venv syncs.
label_test() {
    local log="$work/test.$1.log" ran pct
    ran=$(grep -aE '^[.FEsxX]+( *\[ *[0-9]+%\])?$' "$log" 2>/dev/null | tr -cd '.FEsxX' | wc -c | tr -d ' ')
    pct="$(grep -aoE '\[ *[0-9]+%\]' "$log" 2>/dev/null | tail -n 1 | tr -dc '0-9')"
    if (( ran )); then
        printf '%s %d run%s' "$(display "${t_dir[$1]}")" "$ran" "${pct:+, $pct%}"
    else
        printf '%s starting' "$(display "${t_dir[$1]}")"
    fi
}

phase 2 "Test"
run_parallel test_one "$JOBS" "Testing:" label_test show_test ${t_dir[@]+"${!t_dir[@]}"}
(( ${#t_dir[@]} )) || printf '  %sNothing changed, so nothing to test.%s\n' "$D" "$X"

# ------------------------------------------- pass 3: commit and pull requests
(( open_pr )) && phase 3 "Commit and open pull requests"
committed=0
for i in "${!units[@]}"; do
    (( open_pr )) || break
    (( st_skip[i] )) && continue
    unit="${units[$i]}" name="$(display "${units[$i]}")"
    default="${st_default[i]}" changes="${st_changes[i]}"

    if (( ! st_pr_ok[i] )); then
        [[ -n "$changes" ]] && note "${Y}$name: not committed, ${st_no_pr[i]}${X}" && uncommitted+=("$name")
        continue
    fi
    if (( st_ufail[i] )); then
        note "${Y}$name: no pull request, an upgrade failed; uv.lock left uncommitted${X}"
        continue
    fi
    [[ -n "$(git -C "$unit" status --porcelain -- '*uv.lock')" ]] || continue
    committed=$((committed + 1))
    label_cell "$name"

    # Commit uv.lock on the pull-request branch, rebuilt from the default branch.
    # Every upgrade raises the patch version, so that what is released next
    # never shares a version with what was released last.
    versions="" bumped=() unbumped=0
    while IFS= read -r dir; do
        [[ -n "$dir" ]] || continue
        if ! bump="$(bump_patch "$dir")"; then
            unbumped=1
            bumped+=("$dir/pyproject.toml")
            break
        fi
        [[ -n "$bump" ]] || continue
        bumped+=("$dir/pyproject.toml")
        versions+="$(display "$dir") version ${bump% *} → ${bump#* }"$'\n'
    done <<<"${st_changed[i]}"
    if (( unbumped )); then
        printf '%s✗ could not raise the version%s\n' "$R" "$X"
        git -C "$unit" checkout -q -- "${bumped[@]}"
        needs_help "$name: could not raise the version" "uv.lock is left uncommitted on $default"
        continue
    fi

    msg="Upgrade uv.lock"
    (( st_tfail[i] )) && msg+=" (tests fail; not pushed)"
    msg+=$'\n\n'"$(sed '/^$/d; s/^/    /' <<<"$changes"$'\n'"$versions")"
    git -C "$unit" fetch -q --prune origin 2>/dev/null
    if ! git -C "$unit" switch -q -C "$PR_BRANCH"; then
        printf '%s✗ could not make the branch%s\n' "$R" "$X"
        needs_help "$name: could not make the branch $PR_BRANCH" "uv.lock is left uncommitted on $default"
        continue
    fi
    git -C "$unit" add -A -- '*uv.lock' ${bumped[@]+"${bumped[@]}"}
    if ! git -C "$unit" commit -q -m "$msg"; then
        # Put the versions back: a changed pyproject.toml would stop the next run.
        (( ${#bumped[@]} )) && git -C "$unit" restore --staged --worktree -- "${bumped[@]}"
        printf '%s✗ commit failed%s\n' "$R" "$X"
        needs_help "$name: the commit failed (is 1Password locked?)" "uv.lock is left staged on $PR_BRANCH"
        continue
    fi

    if (( st_tfail[i] )); then
        printf '%s✗ not pushed, the tests failed%s  %skept on the local %s branch%s\n' "$Y" "$X" "$D" "$PR_BRANCH" "$X"
        if git -C "$unit" switch -q "$default"; then
            resync "$unit"
            help[${#help[@]}-1]+=$'\t'"to investigate: cd $unit && git switch $PR_BRANCH"
        else
            note "${Y}$name: left on the branch $PR_BRANCH${X}"
        fi
        continue
    fi

    # GitHub talks on stderr even when all is well: shown only on a failure.
    if ! git -C "$unit" push -q --force-with-lease -u origin "$PR_BRANCH" 2>"$work/push.$i.log"; then
        printf '%s✗ push failed%s\n' "$R" "$X"
        grep -vE '^(remote:)?[[:space:]]*$' "$work/push.$i.log" | tail -n 8 | sed "s/^/      ${D}/; s/\$/${X}/"
        needs_help "$name: the push failed" "the commit is on the local branch $PR_BRANCH"
        continue
    fi

    body="$(sed '/^$/d; s/^/- /' <<<"$changes"$'\n'"$versions")"
    body+=$'\n\n'"Opened by uvup-all.sh after the quick tests passed locally. It merges this once every check is green."
    existing="$(cd "$unit" && gh pr list --base "$default" --head "$PR_BRANCH" --state open --json url --jq '.[0].url')"
    if [[ -n "$existing" ]]; then
        (cd "$unit" && gh pr edit "$existing" --body "$body" >/dev/null \
            && gh pr comment "$existing" --body "Replaced with a fresh upgrade:"$'\n\n'"$body" >/dev/null)
        printf '%s✓ pushed, pull request updated%s  %s%s%s\n' "$G" "$X" "$D" "$existing" "$X"
        opened+=("$unit"$'\t'"$existing")
        prs=$((prs + 1))
    elif url="$(cd "$unit" && gh pr create --base "$default" --head "$PR_BRANCH" \
                 --title "Upgrade uv.lock" --body "$body")"; then
        printf '%s✓ pushed, pull request opened%s  %s%s%s\n' "$G" "$X" "$D" "$url" "$X"
        opened+=("$unit"$'\t'"$url")
        prs=$((prs + 1))
    else
        printf '%s✗ pushed, but no pull request%s\n' "$R" "$X"
        needs_help "$name: pushed $PR_BRANCH, but could not open the pull request" \
            "open it on GitHub, or run uvup-all.sh again"
    fi

    # Back to the default branch, with the venv matching its lockfile again.
    if git -C "$unit" switch -q "$default"; then
        resync "$unit"
    else
        note "${Y}$name: left on the branch $PR_BRANCH${X}"
    fi
done
(( open_pr && ! committed )) && printf '  %sNothing to commit.%s\n' "$D" "$X"

# -------------------------------------------------------------- pass 4: merge
# Every pull request is open by now, so CI has been running in all of them at
# once; take each in turn, wait for its checks, and merge it if all pass.

# Poll a pull request's checks: 0 all passed, 1 one failed, 2 timed out.
# "All passed" must hold on two polls in a row, as some checks (CodeQL, the
# vendor apps) register a little after the others. Sets bad_checks.
wait_for_checks() {
    local dir="$1" url="$2" start=$SECONDS out pass pend bad green=0
    bad_checks=""
    while :; do
        out="$(cd "$dir" && gh pr checks "$url" --json bucket,name \
                 --jq '.[] | "\(.bucket)\t\(.name)"' 2>/dev/null)"
        pass=$(grep -cE $'^(pass|skipping)\t' <<<"$out")
        pend=$(grep -cE $'^pending\t' <<<"$out")
        bad="$(grep -E $'^(fail|cancel)\t' <<<"$out" | cut -f2)"
        if [[ -n "$bad" ]]; then
            clear_status
            bad_checks="$(paste -sd, - <<<"$bad" | sed 's/,/, /g')"
            return 1
        fi
        if (( pass > 0 && pend == 0 )); then
            green=$((green + 1))
            (( green >= 2 )) && { clear_status; return 0; }
        else
            green=0
        fi
        if (( SECONDS - start >= CHECK_TIMEOUT )); then
            clear_status
            return 2
        fi
        if [[ -n "${progress_file:-}" ]]; then
            if (( pass + pend )); then
                printf '%d/%d checks' "$pass" $((pass + pend)) >"$progress_file"
            else
                printf 'waiting for checks' >"$progress_file"
            fi
        fi
        status_line "$(printf '%s: checks %d passed, %d pending  %dm%02ds' "$(display "$dir")" \
            "$pass" "$pend" $(((SECONDS - start) / 60)) $(((SECONDS - start) % 60)))"
        sleep "$CHECK_INTERVAL"
    done
}

# Squash-merge, retrying while the rulesets are still evaluating (a merge
# straight after the checks can be refused). Given a commit, merges only if it
# is still the head of the branch. Sets merge_error.
merge_pr() {
    local dir="$1" url="$2" wait err=""
    local only=(${3:+--match-head-commit "$3"})
    merge_error=""
    for wait in 0 $MERGE_WAITS; do
        if (( wait )); then
            [[ -n "${progress_file:-}" ]] && printf 'merge refused, retrying' >"$progress_file"
            status_line "$(display "$dir"): merge refused, trying again in ${wait}s"
            sleep "$wait"
            clear_status
        fi
        err="$(cd "$dir" && gh pr merge "$url" --squash --delete-branch ${only[@]+"${only[@]}"} 2>&1)" && return 0
    done
    merge_error="$(grep -v '^\s*$' <<<"$err" | tail -1)"
    return 1
}

# Wait for a pull request's checks, look for comments waiting for an answer,
# and merge it (only at the given commit, if there is one). Sets outcome, and
# said, bad_checks or merge_error to go with it.
land_pr() {
    outcome="" said="" bad_checks="" merge_error=""
    wait_for_checks "$1" "$2"
    case $? in
        0)  if ! said="$(pr_feedback "$1" "${2##*/}")"; then
                outcome=unread
            elif [[ -n "$said" ]]; then
                outcome=feedback
            elif merge_pr "$1" "$2" "${3:-}"; then
                outcome=merged
            else
                outcome=refused
            fi ;;
        1)  outcome=failed ;;
        *)  outcome="timeout" ;;
    esac
}

# One uvup pull request, in the background: merge it if it may be, and pull.
# Leaves the outcome in a .vars file.
merge_one() {
    local unit="${opened[$1]%%$'\t'*}" url="${opened[$1]#*$'\t'}"
    progress_file="$work/merge_one.$1.progress"
    land_pr "$unit" "$url"
    [[ "$outcome" == merged ]] && git -C "$unit" pull -q --ff-only && resync "$unit"
    declare -p outcome said bad_checks merge_error >"$work/merge_one.$1.vars"
}

# One pull request's outcome, shown as soon as it is known.
show_merge() {
    local k="$1" unit url name outcome="" said="" bad_checks="" merge_error=""
    unit="${opened[$k]%%$'\t'*}" url="${opened[$k]#*$'\t'}" name="$(display "$unit")"
    # shellcheck disable=SC1090  # written by merge_one above; locals here
    [[ -f "$work/merge_one.$k.vars" ]] && source "$work/merge_one.$k.vars"
    label_cell "$name"
    case $outcome in
        merged)   printf '%s✓ merged%s\n' "$G" "$X"
                  merged+=("$name: $url") ;;
        feedback) printf '%s✗ comments to answer: %s%s\n' "$R" "$said" "$X"
                  needs_help "$name: the checks passed, but the pull request has $said" \
                      "answer or resolve them, then merge it or run uvup-all.sh again" "$url" ;;
        unread)   printf '%s✗ could not read its comments, so not merged%s\n' "$R" "$X"
                  needs_help "$name: the checks passed, but its comments could not be read" \
                      "run uvup-all.sh again, or merge it by hand" "$url" ;;
        refused)  printf '%s✗ merge refused%s\n' "$R" "$X"
                  needs_help "$name: the checks passed, but GitHub refused the merge" \
                      "${merge_error:-no reason given}" "$url" ;;
        failed)   printf '%s✗ checks failed: %s%s\n' "$R" "$bad_checks" "$X"
                  needs_help "$name: checks failed: $bad_checks" "$url" ;;
        timeout)  printf '%s✗ checks still pending after %d minutes%s\n' "$Y" $((CHECK_TIMEOUT / 60)) "$X"
                  needs_help "$name: checks were still pending after $((CHECK_TIMEOUT / 60)) minutes" \
                      "merge it by hand once they pass: $url" ;;
        *)        printf '%s✗ stopped part way%s\n' "$R" "$X"
                  needs_help "$name: the merge step stopped part way" "$url" ;;
    esac
}
# A pull request still waiting, as "name 3/5 checks" once its checks show.
label_merge() {
    local p=""
    [[ -f "$work/merge_one.$1.progress" ]] && p="$(cat "$work/merge_one.$1.progress")"
    printf '%s %s' "$(display "${opened[$1]%%$'\t'*}")" "${p:-waiting}"
}

if (( do_merge && ${#opened[@]} )); then
    phase 4 "Merge"
    [[ -n "$ME" ]] || ME="$(gh api user --jq .login 2>/dev/null)"
    # Every pull request is watched at once: the wait is the slowest one's.
    run_parallel merge_one "${#opened[@]}" "Checks:" label_merge show_merge "${!opened[@]}"
fi

# --------------------------------------------- pass 5: Dependabot's leftovers
# Whether a Dependabot branch brings nothing new: it changes only uv.lock
# files, and the default branch already has every package it bumps at that
# version or newer. Dependabot closes such a pull request itself.
# Given another repository, looks at what that one has checked out instead.
covered_by_default() {
    local repo="$1" base="origin/$2" head="origin/$3" files file rel fork bumps have pkg ver
    local where="${4:-$1}" at="origin/$2"
    [[ -n "${4:-}" ]] && at=HEAD
    git -C "$repo" fetch -q origin "+refs/heads/$2:refs/remotes/$base" \
        "+refs/heads/$3:refs/remotes/$head" 2>/dev/null || return 1
    files="$(git -C "$repo" diff --name-only "$base...$head" 2>/dev/null)"
    [[ -n "$files" ]] && ! grep -qvE '(^|/)uv\.lock$' <<<"$files" || return 1
    fork="$(git -C "$repo" merge-base "$base" "$head")" || return 1
    while IFS= read -r file; do
        rel="${file%uv.lock}" rel="${rel%/}"
        bumps="$(grep -vxF -f <(lock_versions "$repo" "$fork" "$rel"; echo) <(lock_versions "$repo" "$head" "$rel"))"
        [[ -n "$bumps" ]] || return 1
        while read -r pkg ver; do
            have="$(lock_versions "$where" "$at" "$rel" | awk -v p="$pkg" '$1 == p { print $2; exit }')"
            [[ -n "$have" ]] && version_ge "$have" "$ver" || return 1
        done <<<"$bumps"
    done <<<"$files"
}

# Read a pull request's state, whether it conflicts, its head commit, and
# whether every commit is Dependabot's. GitHub works out conflicts on demand,
# so an UNKNOWN is asked again. Sets pr_state, pr_merge, pr_head and pr_pure;
# fails if GitHub cannot be read.
inspect_pr() {
    local wait line=""
    for wait in 0 $API_WAITS; do
        (( wait )) && sleep "$wait"
        line="$(cd "$1" && gh pr view "$2" --json state,mergeable,headRefOid,commits --jq '
            "\(.state) \(.mergeable) \(.headRefOid) \(
                [.commits[] | (.authors | length) > 0 and all(.authors[]; .login == "dependabot[bot]")]
                | length > 0 and all)"' 2>/dev/null)" || line=""
        read -r pr_state pr_merge pr_head pr_pure <<<"$line"
        [[ -n "$line" && ( "$pr_merge" != UNKNOWN || "$pr_state" != OPEN ) ]] && return 0
    done
    [[ -n "$line" ]]
}

# One repository, in the background: each open Dependabot pull request in
# turn, oldest first, as merging one can make the next conflict. Leaves a
# "number<TAB>outcome<TAB>detail<TAB>url<TAB>title" row for each ("-" for no
# detail), or fails if they could not be listed.
dependabot_one() {
    local unit="${units[$1]}" default="${st_default[$1]}" found="$work/dependabot_one.$1.rows"
    local list="" wait listed=0 left="" num head url title detail was any=0
    local pr_state pr_merge pr_head pr_pure
    local outcome said bad_checks merge_error progress_file="$work/dependabot_one.$1.progress"
    : >"$found"
    for wait in 0 $API_WAITS; do
        (( wait )) && sleep "$wait"
        list="$(dependabot_prs "$unit" "$default" | sort -n)" && listed=1 && break
    done
    (( listed )) || return 1

    # Reasons to leave the whole repository alone.
    if (( ! st_pr_ok[$1] )); then
        left="${st_no_pr[$1]}"
    elif [[ "$(git -C "$unit" branch --show-current)" != "$default" ]]; then
        left="the repository was left off $default"
    elif [[ -n "$(git -C "$unit" status --porcelain)" ]]; then
        left="uncommitted changes"
    fi

    while IFS=$'\t' read -r num head url title; do
        [[ -n "$num" ]] || continue
        detail="" outcome=""
        printf '#%s' "$num" >"$progress_file"
        if [[ -n "$left" ]]; then
            outcome=left detail="$left"
        elif ! inspect_pr "$unit" "$url"; then
            outcome=unread
        elif [[ "$pr_state" != OPEN ]]; then
            outcome=closed
        elif [[ "$pr_pure" != true ]]; then
            outcome=foreign
        elif covered_by_default "$unit" "$default" "$head"; then
            outcome=covered
        elif [[ "$pr_merge" == CONFLICTING ]]; then
            outcome=conflict
        else
            was="$pr_head"
            land_pr "$unit" "$url" "$was"
            case $outcome in
                merged)   any=1
                          git -C "$unit" pull -q --ff-only || detail="pull failed" ;;
                feedback) detail="$said" ;;
                failed)   detail="$bad_checks" ;;
                refused)  detail="$merge_error"
                          # Dependabot rebasing it meanwhile is no fault.
                          if inspect_pr "$unit" "$url"; then
                              if [[ "$pr_state" != OPEN ]]; then outcome=closed
                              elif [[ "$pr_head" != "$was" ]]; then outcome=moved
                              elif [[ "$pr_merge" == CONFLICTING ]]; then outcome=conflict
                              fi
                          fi ;;
            esac
        fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$num" "$outcome" "${detail:--}" "$url" "$title" >>"$found"
    done <<<"$list"
    (( any )) && resync "$unit"
    dependabot_stall "$unit" >"$work/dependabot_one.$1.stall"
    return 0
}

# One repository's Dependabot pull requests, a line each, once all are done.
show_dependabot() {
    local i="$1" name shown="" num outcome detail url title pr c text stall
    name="$(display "${units[$i]}")"
    if [[ "$(cat "$work/dependabot_one.$i.rc" 2>/dev/null)" != 0 ]]; then
        label_cell "$name"
        printf '%s✗ could not list its pull requests%s\n' "$R" "$X"
        needs_help "$name: could not list Dependabot's pull requests" "is gh signed in? run uvup-all.sh again"
        return 0
    fi
    while IFS=$'\t' read -r num outcome detail url title; do
        [[ "$detail" == - ]] && detail=""
        pr="$name: Dependabot #$num" c="$R"
        case $outcome in
            merged)   c="$G" text="✓ merged"
                      dpb_merged=$((dpb_merged + 1))
                      if [[ -n "$detail" ]]; then
                          c="$Y" text+=", but the pull failed"
                          needs_help "$pr merged, but the pull failed" "git pull in ${units[$i]}"
                      fi ;;
            covered)  c="$D" text="already in uv.lock; Dependabot will close it" ;;
            closed)   c="$D" text="closed already" ;;
            conflict) c="$Y" text="conflicts; left for Dependabot to rebase" ;;
            moved)    c="$Y" text="changed while waiting; left for the next run" ;;
            left)     c="$Y" text="left alone, $detail" ;;
            foreign)  text="✗ has commits that are not Dependabot's"
                      needs_help "$pr has commits that are not Dependabot's" "review and merge it by hand" "$url" ;;
            feedback) text="✗ comments to answer: $detail"
                      needs_help "$pr has $detail" "answer or resolve them, then run uvup-all.sh again" "$url" ;;
            failed)   text="✗ checks failed: $detail"
                      needs_help "$pr checks failed: $detail" "$url" ;;
            timeout)  text="✗ checks still pending after $((CHECK_TIMEOUT / 60)) minutes"
                      needs_help "$pr checks were still pending after $((CHECK_TIMEOUT / 60)) minutes" "$url" ;;
            refused)  text="✗ merge refused"
                      needs_help "$pr passed its checks, but GitHub refused the merge" "${detail:-no reason given}" "$url" ;;
            *)        text="✗ could not be read from GitHub, so not merged"
                      needs_help "$pr could not be read from GitHub" "run uvup-all.sh again" "$url" ;;
        esac
        case $outcome in merged|closed) ;; *) dpb=$((dpb + 1)) ;; esac
        label_cell "$([[ -n "$shown" ]] || printf '%s' "$name")"
        printf '%s#%-4s%s %s%s%s\n' "$C" "$num" "$X" "$c" "$text" "$X"
        printf '  %*s        %s%s%s\n' "$nw" "" "$D" "$title" "$X"
        shown=1
    done <"$work/dependabot_one.$i.rows"
    stall="$(cat "$work/dependabot_one.$i.stall" 2>/dev/null)"
    if [[ -n "$stall" ]]; then
        label_cell "$([[ -n "$shown" ]] || printf '%s' "$name")"
        printf '%s✗ its last job was cancelled%s\n' "$R" "$X"
        needs_help "$name: Dependabot's last job was cancelled, ${stall#*$'\t'}" \
            "$(stall_advice "${stall%%$'\t'*}")" "$stall_retry"
    elif [[ -z "$shown" ]]; then
        label_cell "$name"
        printf '%snone open%s\n' "$D" "$X"
    fi
}
label_dependabot() {
    printf '%s %s' "$(display "${units[$1]}")" "$(cat "$work/dependabot_one.$1.progress" 2>/dev/null || echo listing)"
}

if (( merging )); then
    phase 5 "Merge Dependabot's pull requests"
    [[ -n "$ME" ]] || ME="$(gh api user --jq .login 2>/dev/null)"
    todo=()
    for i in "${!units[@]}"; do
        # No default branch means no GitHub repository, or a mirror (pass 6).
        [[ -n "${st_default[i]}" ]] || continue
        todo+=("$i")
    done
    # Watched all at once, like pass 4.
    (( ${#todo[@]} )) && run_parallel dependabot_one "${#todo[@]}" "Dependabot:" label_dependabot show_dependabot "${todo[@]}"
fi

# -------------------------------------------------- pass 6: published mirrors
# Dependabot also watches the mirrors, but a merge there is undone by the next
# publish. So each of its pull requests is carried over: the same change goes
# into X-private through a pull request of its own, and then X is published.

# The files a publish would change in the mirror, one a line (none if it is in
# step). Fails if the publish script cannot say.
to_publish() {
    local log="$work/publish.status"
    (cd "$1" && ./tools/publish.sh --status) >"$log" 2>&1 </dev/null || return 1
    grep -q '^Already in step' "$log" && return 0
    grep -q '^Out of step' "$log" || return 1
    sed -nE 's/^ (.*[^ ]) +\| .*$/\1/p' "$log"
}
# Those that are not routine: anything but uv.lock, the GitHub workflows, and a
# pyproject.toml in which only the version differs from the mirror's.
not_routine() {
    local private="${1:-}" mirror="${2:-}" file
    grep -vE '^(.*/)?uv\.lock$|^\.github/workflows/[^/]+\.ya?ml$|^$' | while IFS= read -r file; do
        [[ "$file" == *pyproject.toml && -f "$mirror/$file" ]] \
            && cmp -s <(grep -v '^version = ' "$private/$file") <(grep -v '^version = ' "$mirror/$file") \
            && continue
        printf '%s\n' "$file"
    done
}

# Carry one of the mirror's pull requests into the private repository and merge
# it there. Sets outcome (merged; present if the private repository has it
# already; stale if it does not fit there; or as land_pr does), detail, and
# carried, the private pull request.
carry_pr() {
    local mirror="$1" private="$2" default="$3" num="$4" head="$5" url="$6" title="$7"
    local from files patch="$work/carry.$4.patch" branch="$PR_BRANCH-mirror-$4" body sha
    local pr_state pr_merge pr_head pr_pure said bad_checks merge_error
    outcome="" detail="" carried=""
    inspect_pr "$mirror" "$url" || { outcome=unread; return; }
    [[ "$pr_state" == OPEN ]] || { outcome=closed; return; }
    [[ "$pr_pure" == true ]] || { outcome=foreign; return; }
    from="$(git -C "$mirror" branch --show-current)"
    git -C "$mirror" fetch -q origin "+refs/heads/$from:refs/remotes/origin/$from" \
        "+refs/heads/$head:refs/remotes/origin/$head" 2>/dev/null || { outcome=unread; return; }
    # Only the commit just inspected: the branch may have moved since.
    [[ "$(git -C "$mirror" rev-parse "origin/$head")" == "$pr_head" ]] || { outcome=moved; return; }

    files="$(git -C "$mirror" diff --name-only "origin/$from...$pr_head")"
    [[ -n "$files" ]] || { outcome=unread; return; }
    if [[ -n "$(not_routine <<<"$files")" ]]; then
        outcome=other detail="$(not_routine <<<"$files" | paste -sd, - | sed 's/,/, /g')"
        return
    fi
    # uv.lock is the upgrade pass's business: either it has these bumps or not.
    if grep -qE '(^|/)uv\.lock$' <<<"$files"; then
        if covered_by_default "$mirror" "$from" "$head" "$private"; then outcome=present; else outcome=lock; fi
        return
    fi

    git -C "$mirror" diff --binary --full-index "origin/$from...$pr_head" >"$patch"
    if git -C "$private" apply --check -R "$patch" 2>/dev/null; then outcome=present; return; fi
    if ! git -C "$private" apply --check "$patch" 2>/dev/null; then outcome=stale; return; fi

    status_line "$(display "$mirror") #$num: opening a pull request in $(basename "$private")"
    git -C "$private" fetch -q --prune origin 2>/dev/null
    if ! git -C "$private" switch -q -C "$branch" || ! git -C "$private" apply --index "$patch"; then
        outcome=uncommitted detail="could not make the branch $branch"
    elif ! git -C "$private" commit -q -m "$title" -m "Carried over from the published mirror: $url"; then
        # Take back only what was just applied.
        git -C "$private" apply -R --index "$patch"
        outcome=uncommitted detail="the commit failed (is 1Password locked?)"
    elif ! git -C "$private" push -q --force-with-lease -u origin "$branch"; then
        outcome=uncommitted detail="the push failed; the commit is on the local branch $branch"
    else
        sha="$(git -C "$private" rev-parse HEAD)"
        body="Carried over by uvup-all.sh from Dependabot's pull request on the published mirror: $url"
        body+=$'\n\n'"It merges this once every check is green, then publishes the mirror."
        carried="$(cd "$private" && gh pr list --base "$default" --head "$branch" --state open --json url --jq '.[0].url // empty')"
        [[ -n "$carried" ]] || carried="$(cd "$private" && gh pr create --base "$default" --head "$branch" \
                                              --title "$title" --body "$body")"
        [[ -n "$carried" ]] || outcome=uncommitted detail="pushed $branch, but could not open the pull request"
    fi
    clear_status
    if ! git -C "$private" switch -q "$default"; then
        outcome=uncommitted detail="$(basename "$private") is left on the branch $branch"
    fi
    [[ -z "$outcome" ]] || return

    land_pr "$private" "$carried" "$sha"
    case $outcome in
        merged)   git -C "$private" pull -q --ff-only || outcome=unpulled ;;
        feedback) detail="$said" ;;
        failed)   detail="$bad_checks" ;;
        refused)  detail="$merge_error" ;;
    esac
}

# One mirror: carry each pull request over, publish once, then a line for each.
carry_mirror() {
    local mirror="${units[$1]}" private name pname list="" wait listed=0 left="" i pi="" default=""
    local waiting published="" line num head url title outcome detail carried pr c text shown=""
    local rows=() results=()
    private="$mirror-private" name="$(display "$mirror")" pname="$(basename "$private")"
    status_line "$name: listing"
    for wait in 0 $API_WAITS; do
        (( wait )) && sleep "$wait"
        list="$(dependabot_prs "$mirror" | sort -n)" && listed=1 && break
    done
    clear_status
    if (( ! listed )); then
        label_cell "$name"
        printf '%s✗ could not list its pull requests%s\n' "$R" "$X"
        needs_help "$name: could not list Dependabot's pull requests" "is gh signed in? run uvup-all.sh again"
        return 0
    fi
    if [[ -z "$list" ]]; then
        label_cell "$name"
        printf '%snone open%s\n' "$D" "$X"
        return 0
    fi
    while IFS= read -r line; do rows+=("$line"); done <<<"$list"

    # Reasons to leave the mirror as it is.
    for i in "${!units[@]}"; do [[ "${units[$i]}" == "$private" ]] && pi="$i"; done
    [[ -n "$pi" ]] && default="${st_default[pi]}"
    if [[ -z "$pi" ]]; then
        left="$pname is not a uv project here"
    elif (( ! st_pr_ok[pi] )); then
        left="$pname: ${st_no_pr[pi]}"
    elif [[ "$(git -C "$private" branch --show-current)" != "$default" ]]; then
        left="$pname was left off $default"
    elif [[ -n "$(git -C "$private" status --porcelain)" ]]; then
        left="$pname has uncommitted changes"
    elif [[ ! -x "$private/tools/publish.sh" ]]; then
        left="$pname has no tools/publish.sh"
    elif ! waiting="$(to_publish "$private")"; then
        left="tools/publish.sh --status failed: $(grep -v '^\s*$' "$work/publish.status" | tail -1)"
    elif [[ -n "$(not_routine "$private" "$mirror" <<<"$waiting")" ]]; then
        left="$pname has other work not yet published: $(not_routine "$private" "$mirror" <<<"$waiting" | paste -sd, - | sed 's/,/, /g')"
    fi
    if [[ -n "$left" ]]; then
        needs_help "$name: Dependabot's pull requests were not carried over" "$left" \
            "once that is dealt with, run uvup-all.sh again"
    fi

    for line in "${rows[@]}"; do
        IFS=$'\t' read -r num head url title <<<"$line"
        if [[ -n "$left" ]]; then outcome=left detail="" carried=""
        else
            # Git, gh and the repository's own hooks talk on stderr: kept in a
            # log, and shown only if the change could not be carried over.
            carry_pr "$mirror" "$private" "$default" "$num" "$head" "$url" "$title" 2>"$work/carry.$num.log"
        fi
        results+=("$num"$'\t'"$outcome"$'\t'"${detail:--}"$'\t'"${carried:--}"$'\t'"$url"$'\t'"$title")
    done

    # Publish once, whatever was merged just now or by an earlier pass. What
    # is waiting is looked at again, as the pulls may have brought more.
    if [[ -z "$left" ]]; then
        if ! waiting="$(to_publish "$private")"; then
            needs_help "$name: tools/publish.sh --status failed, so nothing was published" "run it in $private"
        elif [[ -z "$waiting" ]]; then
            published=already
        elif [[ -n "$(not_routine "$private" "$mirror" <<<"$waiting")" ]]; then
            needs_help "$name: not published, as $pname has other work waiting" \
                "$(not_routine "$private" "$mirror" <<<"$waiting" | paste -sd, - | sed 's/,/, /g')" "if it may go out, run tools/publish.sh in $private"
        else
            status_line "$name: publishing"
            if (cd "$private" && ./tools/publish.sh) >"$work/publish.log" 2>&1 </dev/null; then
                published=now
            else
                needs_help "$name: publishing failed" "$(grep -v '^\s*$' "$work/publish.log" | tail -1)" \
                    "run tools/publish.sh in $private"
            fi
            clear_status
        fi
    fi

    for line in "${results[@]}"; do
        IFS=$'\t' read -r num outcome detail carried url title <<<"$line"
        [[ "$detail" == - ]] && detail=""
        pr="$name: Dependabot #$num" c="$R"
        case $outcome in
            merged)   c="$G" text="✓ merged in $pname as #${carried##*/}"
                      dpb_merged=$((dpb_merged + 1)) ;;
            present)  c="$G" text="✓ already in $pname" ;;
            stale)    c="$Y" text="does not fit $pname as it is"
                      # A publish moves the mirror on, and Dependabot rebases.
                      if [[ "$published" == now ]]; then
                          text="$pname differs, and is published now; Dependabot will rebase or close it"
                      else
                          needs_help "$pr does not fit $pname" "make the change there by hand" "$url"
                      fi ;;
            closed)   c="$D" text="closed already" ;;
            moved)    c="$Y" text="changed meanwhile; left for the next run" ;;
            left)     c="$Y" text="left alone; see below" ;;
            lock)     c="$Y" text="not in $pname's uv.lock yet; left for a later upgrade" ;;
            other)    text="✗ changes more than workflows"
                      needs_help "$pr changes files uvup-all.sh does not carry over" "$detail" "make the change in $pname by hand: $url" ;;
            foreign)  text="✗ has commits that are not Dependabot's"
                      needs_help "$pr has commits that are not Dependabot's" "review it by hand" "$url" ;;
            unread)   text="✗ could not be read from GitHub"
                      needs_help "$pr, or its copy in $pname, could not be read from GitHub" "run uvup-all.sh again" ;;
            feedback) text="✗ comments to answer in $pname: $detail"
                      needs_help "$pr: its copy in $pname has $detail" "answer or resolve them, then run uvup-all.sh again" "$carried" ;;
            failed)   text="✗ checks failed in $pname: $detail"
                      needs_help "$pr: checks failed on its copy in $pname: $detail" "$carried" ;;
            timeout)  text="✗ checks still pending in $pname after $((CHECK_TIMEOUT / 60)) minutes"
                      needs_help "$pr: checks were still pending on its copy in $pname" "run uvup-all.sh again" "$carried" ;;
            refused)  text="✗ merge refused in $pname"
                      needs_help "$pr: GitHub refused to merge its copy in $pname" "${detail:-no reason given}" "$carried" ;;
            unpulled) c="$Y" text="✓ merged in $pname as #${carried##*/}, but the pull failed"
                      dpb_merged=$((dpb_merged + 1))
                      needs_help "$pr was merged in $pname, but the pull failed" "git pull in $private, then run uvup-all.sh again" "full log: $work/carry.$num.log" ;;
            *)        text="✗ not carried over"
                      needs_help "$pr could not be carried over to $pname" "${detail:-the step stopped part way}" "full log: $work/carry.$num.log" ;;
        esac
        case $outcome in
            merged|present)
                case $published in
                    now)     text+=", published; Dependabot will close it" ;;
                    already) text+=" and published; Dependabot will close it" ;;
                    *)       c="$Y" text+=", but not published" ;;
                esac ;;
        esac
        case $outcome in merged|unpulled|closed) ;; *) dpb=$((dpb + 1)) ;; esac
        label_cell "$([[ -n "$shown" ]] || printf '%s' "$name")"
        printf '%s#%-4s%s %s%s%s\n' "$C" "$num" "$X" "$c" "$text" "$X"
        printf '  %*s        %s%s%s\n' "$nw" "" "$D" "$title" "$X"
        shown=1
    done
    return 0
}

if (( merging )); then
    mirrors=()
    for i in "${!units[@]}"; do (( st_skip[i] )) && mirrors+=("$i"); done
    if (( ${#mirrors[@]} )); then
        phase 6 "Carry Dependabot's changes to published mirrors"
        unset progress_file
        for i in "${mirrors[@]}"; do carry_mirror "$i"; done
    fi
fi

# ------------------------------------------------------------ security alerts
# Read last, so that what was merged above counts. Mirrors are included.
alerts=0 alerts_unread=()
alerts_one() { security_alerts "${units[$1]}" >"$work/alerts.$1"; }
label_alerts() { display "${units[$1]}"; }
show_alerts() {
    if [[ "$(cat "$work/alerts_one.$1.rc" 2>/dev/null)" == 0 ]]; then
        alerts=$((alerts + $(grep -c . "$work/alerts.$1")))
    else
        alerts_unread+=("$(display "${units[$1]}")")
    fi
}
(( have_gh && ${#units[@]} )) && run_parallel alerts_one "$JOBS" "Security alerts:" label_alerts show_alerts "${!units[@]}"

# -------------------------------------------------------------------- summary
# One line of totals, then anything noted along the way, then Needs help laid
# out like the passes: the name in the same column, details under the text.
tally() { local c="$1"; (( $2 )) || c="$D"; printf '%s%d%s %s' "$c" "$2" "$X" "$3"; }
parts=("$(tally "$G" "$upgraded" "upgraded")" "$(tally "$D" "$current" "up to date")")
(( open_pr )) && parts+=("$(tally "$C" "$prs" "pull request$([[ $prs == 1 ]] || echo s)")")
(( do_merge )) && parts+=("$(tally "$G" "${#merged[@]}" "merged")")
(( merging )) && parts+=("$(tally "$G" "$dpb_merged" "Dependabot merged")")
(( have_gh )) && parts+=("$(tally "$Y" "$dpb" "Dependabot open")")
(( have_gh )) && parts+=("$(tally "$Y" "$alerts" "security alert$([[ $alerts == 1 ]] || echo s)")")
(( ${#help[@]} )) && parts+=("$(tally "$R" "${#help[@]}" "need help")")
printf '\n%sSummary%s  ' "$B" "$X"
sep=""
for part in "${parts[@]}"; do printf '%s%s' "$sep" "$part"; sep="  ${D}·${X}  "; done
printf '\n'
(( ${#summary[@]} )) && printf '  %s\n' "${summary[@]}"

# An alert is no failure of this run, so it does not change the exit status.
if (( alerts || ${#alerts_unread[@]} )); then
    printf '\n%sSecurity alerts%s\n' "$B" "$X"
    for i in "${!units[@]}"; do
        shown=""
        while IFS=$'\t' read -r pkg have severity fixed url about; do
            [[ -n "$pkg" ]] || continue
            [[ "$have" == - ]] && have=""
            c="$Y"; [[ "$severity" == high || "$severity" == critical ]] && c="$R"
            if [[ "$fixed" == - ]]; then text="no fixed version yet"; else text="fixed in $fixed"; fi
            label_cell "$([[ -n "$shown" ]] || display "${units[$i]}")"
            printf '%s  %s%s%s  %s\n' "$pkg${have:+ $have}" "$c" "$severity" "$X" "$text"
            printf '  %*s    %s%s%s\n' "$nw" "" "$D" "$about" "$X" "$nw" "" "$D" "$url" "$X"
            shown=1
        done <"$work/alerts.$i"
    done
    for name in ${alerts_unread[@]+"${alerts_unread[@]}"}; do
        label_cell "$name"
        printf '%scould not be read from GitHub%s\n' "$Y" "$X"
    done
fi

if (( ${#help[@]} )); then
    printf '\n%s%sNeeds help%s\n' "$B" "$R" "$X"
    for entry in "${help[@]}"; do
        IFS=$'\t' read -ra bits <<<"$entry"
        what="${bits[0]#*: }" who="${bits[0]%%: *}"
        [[ "$who" == "${bits[0]}" ]] && who="" what="${bits[0]}"
        label_cell "$who"
        printf '%s✗ %s%s\n' "$R" "$what" "$X"
        for detail in "${bits[@]:1}"; do
            printf '  %*s    %s%s%s\n' "$nw" "" "$D" "$detail" "$X"
        done
    done
fi
printf '\n'

if (( dpb && ! merging )); then
    printf 'Dependabot pull requests are open: a run without --no-merge or --no-pr merges\n'
    printf 'those whose checks pass.\n'
fi
if (( ${#help[@]} )); then
    printf 'Something above needs a person: ask for help with the items under Needs help.\n'
elif (( do_merge && ${#merged[@]} )); then
    if (( ${#uncommitted[@]} )); then
        printf 'Everything else upgraded is tested, merged and pulled.\n'
    else
        printf 'Everything upgraded is tested, merged and pulled.\n'
    fi
elif (( merging && dpb_merged )); then
    printf 'Dependabot'"'"'s green pull requests are merged and pulled; nothing else to do.\n'
elif (( merging && ${#uncommitted[@]} )); then
    printf 'Nothing was merged.\n'
elif (( merging )); then
    printf 'Nothing needed merging. Check with: uvup-all.sh --status\n'
elif (( open_pr && prs )); then
    printf 'Merge each pull request once its checks pass, then pull. The venvs are back\n'
    printf 'on the default branch'"'"'s lockfile until then.\n'
elif (( open_pr )); then
    printf 'No pull request opened. Check with: uvup-all.sh --status\n'
else
    printf 'Nothing is committed. Next: run uvup-all.sh again without --no-pr, or\n'
    printf 'commit and push uv.lock yourself. Check with: uvup-all.sh --status\n'
fi
if (( ${#uncommitted[@]} )); then
    printf '%sUpgraded but not committed: %s.%s Finish the work there and return to\n' \
        "$Y" "$(printf '%s\n' "${uncommitted[@]}" | paste -sd, - | sed 's/,/, /g')" "$X"
    printf 'the default branch, then run uvup-all.sh again.\n'
fi
exit "$failed"
}
