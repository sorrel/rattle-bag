#!/usr/bin/env bash
#
# git-pull-all.sh — find every git repo beneath a directory and bring it up to date.
#
# Safe by default: it only ever fast-forwards. Anything that would need a merge,
# a rebase, or would tread on your uncommitted work is reported and left alone.
#
# Usage:  ./git-pull-all.sh [options] [directory ...]
# See --help for the full list.

set -uo pipefail

# A blank line before and after everything the script prints.
echo
trap echo EXIT

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------

MAX_DEPTH=6
DRY_RUN=0
INCLUDE_NESTED=0
QUIET=0
FETCH_TIMEOUT=60
REPAIR=1
CLONE_TIMEOUT=300
PRUNE_DIRS=(node_modules .venv venv vendor Library .Trash target .terraform)

# Names the repair pass gives to copies it sets aside; never searched.
BACKUP_GLOBS=('*.corrupt-[0-9]*' '*.failed-clone-[0-9]*')

# Repos are classified into exactly one of these buckets. LOCAL is kept apart
# from SKIPPED: a repo with no remote isn't something to act on, it's just not
# the sort of repo this script has anything to say about.
declare -a UPDATED=() CURRENT=() LOCAL=() SKIPPED=() FAILED=()

# Failed repos that look broken rather than merely unreachable, and so might be
# fixable by re-cloning. Entries: label \t path \t reason.
declare -a REPAIRABLE=() REPAIRED=()

# ---------------------------------------------------------------------------
# Presentation
# ---------------------------------------------------------------------------

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    BOLD=$'\033[1m'; DIM=$'\033[2m'; RESET=$'\033[0m'
    RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; BLUE=$'\033[34m'; CYAN=$'\033[36m'
else
    BOLD=''; DIM=''; RESET=''; RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''
fi

say()      { (( QUIET )) || printf '%s\n' "$*"; }
detail()   { (( QUIET )) || printf '    %s%s%s\n' "$DIM" "$*" "$RESET"; }
# The first heading follows the blank line printed at start-up, so skip its own.
HEADING_GAP=''
heading()  { printf '%s%s%s%s\n' "$HEADING_GAP" "$BOLD" "$*" "$RESET"; HEADING_GAP=$'\n'; }
fatal()    { printf '%serror:%s %s\n' "$RED" "$RESET" "$*" >&2; exit 2; }

# In quiet mode the per-repo header is withheld until there's something worth
# saying — otherwise a warning would appear with no clue which repo it's about.
HEADER_LINE=''
HEADER_SHOWN=1
ensure_header() {
    (( HEADER_SHOWN )) && return 0
    printf '%s\n' "$HEADER_LINE"
    HEADER_SHOWN=1
}

good()     { ensure_header; printf '    %s✔%s %s\n' "$GREEN" "$RESET" "$*"; }
warn()     { ensure_header; printf '    %s⚠%s %s\n' "$YELLOW" "$RESET" "$*"; }
bad()      { ensure_header; printf '    %s✖%s %s\n' "$RED" "$RESET" "$*"; }
note()     { ensure_header; printf '    %s→%s %s\n' "$CYAN" "$RESET" "$*"; }

usage() {
    cat <<'EOF'
git-pull-all.sh — find and fast-forward every git repo beneath a directory.

USAGE
    git-pull-all.sh [options] [directory ...]

    With no directory given, the current directory is searched.

OPTIONS
    -n, --dry-run       Fetch and report what would change, but don't move any
                        local branches.
    -d, --depth N       How deep to search for repos (default: 6).
    -t, --timeout SECS  Give up on a fetch after this long (default: 60).
                        Needs GNU/BSD `timeout`; ignored if unavailable.
        --nested        Also visit repos that live inside another repo
                        (submodules, vendored checkouts). Off by default.
        --no-prune-dirs Search inside node_modules, venv, vendor, etc.
        --no-repair     Don't offer to re-clone broken repos at the end.
    -q, --quiet         Only print repos that need your attention.
    -h, --help          Show this message.

WHAT IT DOES
    For each repo it finds, on the *currently checked-out branch* only:
      1. Fetches from that branch's upstream remote (with --prune).
      2. Fast-forwards the branch if it can be done cleanly.

    It will never merge, rebase, stash, or discard anything. Repos that have
    diverged, are detached, have no upstream, or have local edits in the way
    are reported at the end with an explanation of what to do about them.

    Repos with no remote at all are listed separately as 'local only'. They
    aren't a problem to solve — there is simply nothing to pull.

REPAIRING BROKEN REPOS
    Afterwards, any repo that failed because it looks *broken* (git couldn't
    read it, or complained about corrupt objects) is offered for repair: the
    damaged copy is moved aside to '<repo>.corrupt-<timestamp>' and a fresh
    clone of its origin put in its place.

    You are asked one repo at a time and the answer defaults to no. Repos with
    uncommitted changes, untracked files, stashes, or unpushed commits are
    never offered — those are yours to sort out. Nothing is ever deleted; the
    moved-aside copy is left for you to remove once you're happy.

    Failures that are merely network or authentication problems are not
    offered, since a clone would fail for exactly the same reason.

EXIT STATUS
    0  everything was updated, already current, or safely skipped
    1  at least one repo failed outright (network, auth, etc.)
    2  bad usage, or git/the given directory is unusable
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

declare -a ROOTS=()

while (( $# )); do
    case "$1" in
        -n|--dry-run)    DRY_RUN=1 ;;
        -q|--quiet)      QUIET=1 ;;
        --nested)        INCLUDE_NESTED=1 ;;
        --no-prune-dirs) PRUNE_DIRS=() ;;
        --no-repair)     REPAIR=0 ;;
        -d|--depth)
            [[ -n "${2:-}" ]] || { usage >&2; fatal "--depth needs a number"; }
            [[ "$2" =~ ^[0-9]+$ ]] || fatal "--depth expects a number, got '$2'"
            MAX_DEPTH="$2"; shift ;;
        -t|--timeout)
            [[ -n "${2:-}" ]] || { usage >&2; fatal "--timeout needs a number"; }
            [[ "$2" =~ ^[0-9]+$ ]] || fatal "--timeout expects seconds, got '$2'"
            FETCH_TIMEOUT="$2"; shift ;;
        -h|--help)       usage; exit 0 ;;
        --)              shift; while (( $# )); do ROOTS+=("$1"); shift; done; break ;;
        -*)              usage >&2; exit 2 ;;
        *)               ROOTS+=("$1") ;;
    esac
    shift
done

(( ${#ROOTS[@]} )) || ROOTS=(".")

command -v git >/dev/null 2>&1 || fatal "git isn't on your PATH — nothing I can do here."

for root in "${ROOTS[@]}"; do
    [[ -d "$root" ]] || fatal "'$root' isn't a directory I can search."
    [[ -r "$root" ]] || fatal "'$root' isn't readable — check the permissions."
done

# `timeout` is GNU; macOS users often have it as gtimeout from coreutils.
TIMEOUT_CMD=""
if command -v timeout >/dev/null 2>&1; then
    TIMEOUT_CMD="timeout"
elif command -v gtimeout >/dev/null 2>&1; then
    TIMEOUT_CMD="gtimeout"
fi

# Never let git block the script waiting for a password at an invisible prompt.
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=15}"

# ---------------------------------------------------------------------------
# Finding repos
# ---------------------------------------------------------------------------

find_repos() {
    local root="$1"
    local -a prune_expr=() patterns=()

    (( ${#PRUNE_DIRS[@]} )) && patterns+=( "${PRUNE_DIRS[@]}" )
    # Copies this script itself set aside during a repair. Skipping them keeps a
    # damaged repo from being re-reported for ever after it's been replaced;
    # they're pruned even with --no-prune-dirs.
    patterns+=( "${BACKUP_GLOBS[@]}" )

    if (( ${#patterns[@]} )); then
        prune_expr+=( '(' )
        local first=1
        for d in "${patterns[@]}"; do
            (( first )) || prune_expr+=( -o )
            prune_expr+=( -name "$d" )
            first=0
        done
        prune_expr+=( ')' -prune -o )
    fi

    # `.git` is a directory in a normal clone, but a file in submodules and
    # linked worktrees — match either so we don't miss those.
    find "$root" -maxdepth "$MAX_DEPTH" "${prune_expr[@]}" -name .git -print 2>/dev/null
}

# ---------------------------------------------------------------------------
# Translating git's failure output into something a human can act on
# ---------------------------------------------------------------------------

explain_fetch_failure() {
    local output="$1"
    case "$output" in
        *"Could not resolve host"*|*"unable to access"*"Could not resolve"*)
            echo "can't reach the remote host — are you online / on the VPN?" ;;
        *"Permission denied (publickey)"*)
            echo "the remote rejected your SSH key. Try: ssh -T git@<host>" ;;
        *"Authentication failed"*|*"could not read Username"*|*"terminal prompts disabled"*)
            echo "needs credentials it couldn't supply non-interactively — pull this one by hand once to cache them." ;;
        *"Repository not found"*|*"does not appear to be a git repository"*)
            echo "the remote repository is gone or you lack access to it." ;;
        *"Connection timed out"*|*"Operation timed out"*)
            echo "the connection to the remote timed out." ;;
        *"unsafe repository"*|*"dubious ownership"*)
            echo "git refuses to touch this repo: it's owned by another user (see 'git config --global --add safe.directory')." ;;
        *)
            # Fall back to git's own last meaningful line.
            printf '%s' "$(printf '%s' "$output" | grep -v '^$' | tail -n 1)" ;;
    esac
}

# Does this output suggest the *local* repo is damaged, as opposed to the
# network or the remote being at fault? Only damaged repos are worth re-cloning.
looks_corrupt() {
    # "corrupt" also covers "corrupted" and "index file corrupt"; "bad object"
    # covers "pack has bad object".
    case "$1" in
        *"object file is empty"*|*"loose object"*|*"bad object"*|*"invalid object"*) return 0 ;;
        *"corrupt"*|*"broken link"*|*"cannot be read"*)                             return 0 ;;
        *"unable to read tree"*|*"unable to read sha1"*|*"missing blob"*)           return 0 ;;
        *"index file smaller than expected"*)                                       return 0 ;;
        *"packfile"*"cannot"*|*"did not send all necessary objects"*)               return 0 ;;
        # Note: "not a git repository" from a fetch means the *remote* is gone
        # (a broken local .git is caught earlier), so it isn't listed here — a
        # fresh clone would fail for the same reason.
        *) return 1 ;;
    esac
}

# mark_repairable <repo> <label> <reason>
# Flags a failed repo as a candidate for the repair pass at the end.
mark_repairable() {
    (( REPAIR )) || return 0
    # A '.git' file rather than a directory means a submodule or linked
    # worktree; re-cloning those in isolation would break their parent.
    [[ -d "$1/.git" ]] || return 0
    REPAIRABLE+=("$2"$'\t'"$1"$'\t'"$3")
}

# ---------------------------------------------------------------------------
# Handling a single repo
# ---------------------------------------------------------------------------

# record <bucket> <repo> <message>
record() {
    local entry="$2"$'\t'"$3"
    case "$1" in
        UPDATED) UPDATED+=("$entry") ;;
        CURRENT) CURRENT+=("$entry") ;;
        LOCAL)   LOCAL+=("$entry")   ;;
        SKIPPED) SKIPPED+=("$entry") ;;
        FAILED)  FAILED+=("$entry")  ;;
    esac
}

process_repo() {
    local repo="$1" counter="$2" label="$3"
    local out branch upstream remote counts ahead behind dirty

    HEADER_LINE="${DIM}[$counter]${RESET} ${BLUE}${label}${RESET}"
    HEADER_SHOWN=0
    (( QUIET )) || ensure_header

    # --- Is it actually usable? ------------------------------------------
    if ! git -C "$repo" rev-parse --git-dir >/dev/null 2>&1; then
        bad "not a usable git repository (corrupt, or an unmounted volume?)"
        record FAILED "$label" "unreadable repository"
        mark_repairable "$repo" "$label" "git can't read the repository at all"
        return
    fi

    # --- Which branch are we on? -----------------------------------------
    if ! branch=$(git -C "$repo" symbolic-ref --short -q HEAD); then
        if git -C "$repo" rev-parse -q --verify HEAD >/dev/null 2>&1; then
            warn "detached HEAD — no branch to pull into. Check out a branch first."
            record SKIPPED "$label" "detached HEAD"
        else
            warn "no commits yet — nothing to pull."
            record SKIPPED "$label" "empty repository"
        fi
        return
    fi

    # --- Does the branch track anything? ---------------------------------
    if ! upstream=$(git -C "$repo" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null); then
        if [[ -z "$(git -C "$repo" remote)" ]]; then
            (( QUIET )) || note "no remote configured — a local-only repo, nothing to pull."
            record LOCAL "$label" "local-only ('$branch')"
        else
            warn "branch '$branch' isn't tracking anything. Set it with: git -C '$repo' branch -u origin/$branch"
            record SKIPPED "$label" "no upstream for '$branch'"
        fi
        return
    fi
    remote="${upstream%%/*}"

    # --- Fetch ------------------------------------------------------------
    detail "on '$branch', tracking '$upstream' — fetching…"
    if [[ -n "$TIMEOUT_CMD" ]]; then
        out=$("$TIMEOUT_CMD" "$FETCH_TIMEOUT" git -C "$repo" fetch --prune --quiet "$remote" 2>&1)
    else
        out=$(git -C "$repo" fetch --prune --quiet "$remote" 2>&1)
    fi
    local rc=$?

    if (( rc == 124 )); then
        bad "fetch timed out after ${FETCH_TIMEOUT}s — remote '$remote' isn't responding."
        record FAILED "$label" "fetch timed out"
        return
    elif (( rc != 0 )); then
        bad "fetch from '$remote' failed: $(explain_fetch_failure "$out")"
        record FAILED "$label" "fetch failed"
        looks_corrupt "$out" && mark_repairable "$repo" "$label" "the fetch failed on damaged local objects"
        return
    fi

    # --- How do we stand relative to upstream? ---------------------------
    if ! counts=$(git -C "$repo" rev-list --left-right --count "HEAD...$upstream" 2>/dev/null); then
        bad "couldn't compare '$branch' with '$upstream' — the upstream branch may have been deleted."
        record FAILED "$label" "upstream branch missing"
        return
    fi
    ahead=${counts%%[[:space:]]*}
    behind=${counts##*[[:space:]]}

    if (( behind == 0 && ahead == 0 )); then
        (( QUIET )) || good "already up to date."
        record CURRENT "$label" "up to date"
        return
    fi

    if (( behind == 0 )); then
        (( QUIET )) || good "up to date with '$upstream' (and $ahead local commit(s) waiting to be pushed)."
        record CURRENT "$label" "$ahead ahead, nothing to pull"
        return
    fi

    if (( ahead > 0 )); then
        warn "diverged: $ahead local commit(s) vs $behind upstream. Not touching it — sort it out with 'git rebase $upstream' or a merge."
        record SKIPPED "$label" "diverged ($ahead ahead / $behind behind)"
        return
    fi

    # --- Behind only: a clean fast-forward is possible --------------------
    if (( DRY_RUN )); then
        note "would fast-forward $behind commit(s) from '$upstream'."
        record UPDATED "$label" "$behind commit(s) available (dry run)"
        return
    fi

    dirty=$(git -C "$repo" status --porcelain --untracked-files=no 2>/dev/null)
    if [[ -n "$dirty" ]]; then
        # git itself will refuse if the incoming changes touch modified files,
        # so try anyway — it's safe — and explain clearly if it declines.
        detail "you have uncommitted changes here; trying a fast-forward that preserves them…"
    fi

    if out=$(git -C "$repo" merge --ff-only "$upstream" 2>&1); then
        good "fast-forwarded $behind commit(s) from '$upstream'."
        record UPDATED "$label" "+$behind commit(s)"
    else
        case "$out" in
            *"local changes"*|*"would be overwritten"*|*"Please commit your changes"*)
                warn "$behind new commit(s) available, but your uncommitted changes are in the way. Commit or stash them, then re-run."
                record SKIPPED "$label" "local changes block $behind commit(s)" ;;
            *)
                bad "fast-forward failed: $(printf '%s' "$out" | grep -v '^$' | tail -n 1)"
                record FAILED "$label" "fast-forward failed"
                looks_corrupt "$out" && mark_repairable "$repo" "$label" "the fast-forward failed on damaged local objects" ;;
        esac
    fi
}

# ---------------------------------------------------------------------------
# Repairing a broken repo by re-cloning it
# ---------------------------------------------------------------------------

# Where would a fresh clone come from? Prefer 'origin', else the first remote,
# else whatever URL is still legible in .git/config (the repo may be too broken
# for git to answer at all).
repo_origin_url() {
    local repo="$1" url='' first
    url=$(git -C "$repo" config --get remote.origin.url 2>/dev/null)
    if [[ -z "$url" ]]; then
        first=$(git -C "$repo" remote 2>/dev/null | head -n 1)
        [[ -n "$first" ]] && url=$(git -C "$repo" config --get "remote.$first.url" 2>/dev/null)
    fi
    if [[ -z "$url" && -f "$repo/.git/config" ]]; then
        url=$(sed -n 's/^[[:space:]]*url[[:space:]]*=[[:space:]]*//p' "$repo/.git/config" 2>/dev/null | head -n 1)
    fi
    [[ -n "$url" ]] && printf '%s' "$url"
}

# Is there anything in here that only exists locally?
#   0 = demonstrably clean, 1 = local work worth keeping, 2 = couldn't tell
# On 1, LOCAL_WORK_DESC says what was found.
LOCAL_WORK_DESC=''
repo_local_work() {
    local repo="$1" out
    LOCAL_WORK_DESC=''

    git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || return 2

    out=$(git -C "$repo" status --porcelain 2>/dev/null) || return 2
    if [[ -n "$out" ]]; then
        LOCAL_WORK_DESC="uncommitted or untracked files"
        return 1
    fi

    out=$(git -C "$repo" stash list 2>/dev/null) || return 2
    if [[ -n "$out" ]]; then
        LOCAL_WORK_DESC="stashed changes"
        return 1
    fi

    # Commits on a local branch that no remote-tracking branch contains. If the
    # remotes were never fetched this over-reports, which is the safe direction.
    out=$(git -C "$repo" log --branches --not --remotes --oneline 2>/dev/null) || return 2
    if [[ -n "$out" ]]; then
        LOCAL_WORK_DESC="$(printf '%s\n' "$out" | grep -c '^') commit(s) not on any remote"
        return 1
    fi

    return 0
}

# Can we actually ask the user something? '-r /dev/tty' isn't enough: the file
# exists and looks readable even with no controlling terminal, and only opening
# it reveals otherwise.
have_tty() { { : < /dev/tty; } 2>/dev/null; }

# Ask a yes/no question on the terminal. Anything but an explicit yes is no.
confirm() {
    local reply=''
    printf '    %s?%s %s [y/N] ' "$CYAN" "$RESET" "$1" > /dev/tty 2>/dev/null
    IFS= read -r reply < /dev/tty 2>/dev/null || { printf '\n'; return 1; }
    [[ "$reply" == [Yy] || "$reply" == [Yy][Ee][Ss] ]]
}

# Move the damaged repo aside and clone a fresh one in its place. The old copy
# is kept, always — this function deletes nothing.
repair_repo() {
    local repo="$1" url="$2"
    local stamp backup out rc
    stamp=$(date +%Y%m%d-%H%M%S)
    backup="${repo}.corrupt-${stamp}"
    [[ -e "$backup" ]] && backup="${backup}-$$"

    if ! mv "$repo" "$backup" 2>/dev/null; then
        bad "couldn't move the damaged copy aside (permissions?) — left exactly as it was."
        return 1
    fi
    detail "damaged copy kept as $(basename "$backup")"

    detail "cloning $url …"
    if [[ -n "$TIMEOUT_CMD" ]]; then
        out=$("$TIMEOUT_CMD" "$CLONE_TIMEOUT" git clone --quiet "$url" "$repo" 2>&1)
    else
        out=$(git clone --quiet "$url" "$repo" 2>&1)
    fi
    rc=$?

    if (( rc != 0 )); then
        if (( rc == 124 )); then
            bad "clone timed out after ${CLONE_TIMEOUT}s."
        else
            bad "clone failed: $(explain_fetch_failure "$out")"
        fi
        # Put things back the way we found them. A half-written clone is moved
        # rather than deleted, so nothing is ever destroyed on this path.
        [[ -e "$repo" ]] && mv "$repo" "${repo}.failed-clone-${stamp}" 2>/dev/null
        if mv "$backup" "$repo" 2>/dev/null; then
            detail "original restored — nothing lost."
        else
            bad "couldn't restore the original! It's still safe at: $backup"
        fi
        return 1
    fi

    local branch
    branch=$(git -C "$repo" symbolic-ref --short -q HEAD 2>/dev/null || echo '?')
    good "re-cloned successfully (now on '$branch'). Remove $(basename "$backup") once you're happy."
    return 0
}

run_repair_pass() {
    (( REPAIR ))              || return 0
    (( ${#REPAIRABLE[@]} ))   || return 0

    local entry label repo reason url

    heading "══ Repair ══"

    if (( DRY_RUN )); then
        say "  ${#REPAIRABLE[@]} repo(s) look broken rather than unreachable. Re-run without"
        say "  --dry-run to be offered a fresh clone of each:"
        for entry in "${REPAIRABLE[@]}"; do
            label="${entry%%$'\t'*}"
            printf '    %s%s%s\n' "$DIM" "$label" "$RESET"
        done
        return 0
    fi

    if ! have_tty; then
        say "  ${#REPAIRABLE[@]} repo(s) look broken and might be fixable by re-cloning, but"
        say "  there's no terminal here to ask on. Re-run interactively."
        return 0
    fi

    say "  ${#REPAIRABLE[@]} repo(s) look broken rather than unreachable. For each, I can move the"
    say "  damaged copy aside and clone it afresh from its origin. Nothing is deleted,"
    say "  and repos with unsaved work are left alone."

    for entry in "${REPAIRABLE[@]}"; do
        label="${entry%%$'\t'*}"
        repo="${entry#*$'\t'}"; repo="${repo%%$'\t'*}"
        reason="${entry##*$'\t'}"

        printf '\n%s%s%s\n' "$BLUE" "$label" "$RESET"
        HEADER_SHOWN=1          # header already on screen; helpers needn't repeat it
        detail "$reason"

        if [[ ! -d "$repo" ]]; then
            note "it's no longer there — skipping."
            continue
        fi

        url=$(repo_origin_url "$repo")
        if [[ -z "$url" ]]; then
            note "no remote URL left to clone from — this one needs restoring by hand."
            continue
        fi

        repo_local_work "$repo"
        case $? in
            1)  warn "has $LOCAL_WORK_DESC — not touching it. Rescue that work first."
                continue ;;
            2)  note "too damaged to check for unsaved work; your copy will be kept regardless." ;;
        esac

        if confirm "Move aside and re-clone from ${BOLD}${url}${RESET}?"; then
            repair_repo "$repo" "$url" && REPAIRED+=("$label")
        else
            note "left alone."
        fi
    done

    return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

(( QUIET )) || heading "Searching for repositories…"
for root in "${ROOTS[@]}"; do
    detail "$(cd "$root" && pwd)  (max depth $MAX_DEPTH)"
done

# Gather, de-duplicate and sort every repo root we can see.
declare -a REPOS=()
while IFS= read -r gitpath; do
    [[ -n "$gitpath" ]] || continue
    repo="${gitpath%/.git}"
    [[ "$repo" == "$gitpath" ]] && repo="."   # a bare '.git' arg
    REPOS+=("$repo")
done < <(for root in "${ROOTS[@]}"; do find_repos "$root"; done | LC_ALL=C sort -u)

if (( ${#REPOS[@]} == 0 )); then
    say ""
    warn "No git repositories found. Try a larger --depth, or check you're pointing at the right directory."
    exit 0
fi

# Drop repos nested inside another repo unless asked for. REPOS is sorted, so a
# parent always appears before its children.
declare -a TARGETS=()
if (( INCLUDE_NESTED )); then
    TARGETS=("${REPOS[@]}")
else
    declare -a kept=()
    skipped_nested=0
    for repo in "${REPOS[@]}"; do
        nested=0
        # ${kept[@]+…} keeps bash 3.2 (still macOS's /bin/bash) from treating an
        # empty array as an unbound variable under 'set -u'.
        for parent in ${kept[@]+"${kept[@]}"}; do
            [[ "$repo" == "$parent"/* ]] && { nested=1; break; }
        done
        if (( nested )); then
            (( skipped_nested++ ))
        else
            kept+=("$repo")
        fi
    done
    TARGETS=("${kept[@]}")
    (( skipped_nested )) && detail "ignoring $skipped_nested repo(s) nested inside another repo (use --nested to include them)"
fi

say ""
say "Found ${BOLD}${#TARGETS[@]}${RESET} repositor$( (( ${#TARGETS[@]} == 1 )) && echo y || echo ies) to check."
(( DRY_RUN )) && say "${CYAN}Dry run:${RESET} I'll fetch (harmless) but won't move any branches."
say ""

i=0
for repo in "${TARGETS[@]}"; do
    (( i++ ))
    # Show paths relative to whichever root they were found under — absolute
    # paths make the summary unreadable.
    label="${repo#./}"
    for root in "${ROOTS[@]}"; do
        root="${root%/}"
        [[ "$label" == "$root"/* ]] && { label="${label#"$root"/}"; break; }
    done
    process_repo "$repo" "$i/${#TARGETS[@]}" "$label"
done

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

print_bucket() {
    local title="$1" colour="$2"; shift 2
    (( $# )) || return 0
    printf '\n%s%s (%d)%s\n' "$colour" "$title" "$#" "$RESET"
    local entry name msg
    for entry in "$@"; do
        name="${entry%%$'\t'*}"
        msg="${entry#*$'\t'}"
        printf '  %-46s %s%s%s\n' "$name" "$DIM" "$msg" "$RESET"
    done
}

heading "══ Summary ══"
if (( DRY_RUN )); then
    printf '  %d would be updated · %d already current · %d local-only · %d skipped · %d failed\n' \
        "${#UPDATED[@]}" "${#CURRENT[@]}" "${#LOCAL[@]}" "${#SKIPPED[@]}" "${#FAILED[@]}"
    UPDATED_TITLE="Would be updated"
else
    printf '  %d updated · %d already current · %d local-only · %d skipped · %d failed\n' \
        "${#UPDATED[@]}" "${#CURRENT[@]}" "${#LOCAL[@]}" "${#SKIPPED[@]}" "${#FAILED[@]}"
    UPDATED_TITLE="Updated"
fi

(( ${#UPDATED[@]} )) && print_bucket "$UPDATED_TITLE" "$GREEN"  "${UPDATED[@]}"
(( ${#SKIPPED[@]} )) && print_bucket "Needs attention" "$YELLOW" "${SKIPPED[@]}"
(( ${#FAILED[@]}  )) && print_bucket "Failed"          "$RED"    "${FAILED[@]}"
(( ${#LOCAL[@]}   )) && print_bucket "Local only — no remote, nothing to do" "$CYAN" "${LOCAL[@]}"

run_repair_pass

OUTSTANDING=$(( ${#FAILED[@]} - ${#REPAIRED[@]} ))

say ""
if (( ${#REPAIRED[@]} )); then
    say "${GREEN}Repaired ${#REPAIRED[@]} repo(s)${RESET} by re-cloning. The damaged copies are still on"
    say "disk as '*.corrupt-*' directories — delete them once you've checked."
    say ""
fi

if (( OUTSTANDING > 0 )); then
    say "${RED}Finished with errors.${RESET} $OUTSTANDING repo(s) from the 'Failed' list still need attention."
    exit 1
fi
if (( ${#SKIPPED[@]} )); then
    say "${GREEN}Finished.${RESET} Nothing broke; some repos just need a decision from you."
else
    say "${GREEN}All done — everything is up to date.${RESET}"
fi
exit 0
