#!/usr/bin/env bash
# Rebase this fork's commits onto upstream's `blood` branch, then test, build, sign, push, and
# install the result.
#
# Usage:
#   scripts/update-fork.sh [--check | --reinstall] [--to COMMIT] [--wait-idle SECONDS]
#                          [--no-install] [--no-push]
#
# `blood` mirrors `upstream/blood` up to the last commit taken and never holds commits of its own.
# `main` is `blood` plus this fork's commits, so `git log blood..main` is always the whole
# difference.
#
# Exits 2 on a rebase conflict, 3 when the published version could not be installed, and 1 on any
# other failure.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
upstream_url="https://github.com/anomalyco/spaceman.git"
installed="${SPACEMAN_INSTALLED_APP:-/Applications/Spaceman.app}"
agent="$installed/Contents/MacOS/spaceman-agent"
built="$root/out/Spaceman.app"
previous="$root/out/previous/Spaceman.app"
config="${SPACEMAN_CONFIG:-$HOME/Library/Application Support/Spaceman/config.toml}"
mode="update"
target="upstream/blood"
wait_idle=0
install=1
push=1

say() { printf '\n==> %s\n' "$*" >&2; }
fail() {
    local code="$1"
    shift
    printf 'update-fork.sh: %s\n' "$*" >&2
    exit "$code"
}
die() { fail 1 "$@"; }

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check) mode="check"; shift ;;
        --reinstall) mode="reinstall"; shift ;;
        --to) target="${2:?--to needs a commit}"; shift 2 ;;
        --wait-idle) wait_idle="${2:?--wait-idle needs seconds}"; shift 2 ;;
        --no-install) install=0; shift ;;
        --no-push) push=0; shift ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/update-fork.sh [--check | --reinstall] [--to COMMIT] [--wait-idle SECONDS]
                              [--no-install] [--no-push]

  (no option)    Rebase `main` onto upstream's `blood`, then test, build, sign, push, and install.
                 Does nothing when upstream has no new commits.
  --check        Only list the upstream commits `main` does not have yet.
  --reinstall    Build and install `main` even when upstream has no new commits.
  --to COMMIT    Stop at this commit of upstream's `blood` instead of its tip.
  --wait-idle S  Before installing, wait until the keyboard and mouse have been idle for S seconds
                 with the screen unlocked.
  --no-install   Stop after the signed build in out/Spaceman.app.
  --no-push      Leave the fork on GitHub as it is.

Signing identity (any code signing certificate in Keychain, self-signed included):
  git config spaceman.codesignIdentity "<name or SHA-1>"
or SPACEMAN_LOCAL_CODESIGN_IDENTITY. Keep the same one so macOS keeps the Accessibility grant.
EOF
            exit 0
            ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
done

cd "$root"

agent_running() { pgrep -f "^$agent" >/dev/null 2>&1; }

screen_locked() { ioreg -n Root -d1 2>/dev/null | grep -q '"CGSSessionScreenIsLocked"=Yes'; }

idle_seconds() {
    ioreg -c IOHIDSystem 2>/dev/null \
        | awk '/HIDIdleTime/ { print int($NF / 1000000000); found = 1; exit } END { if (!found) print 0 }'
}

wait_for_exit() {
    for _ in $(seq 1 240); do
        agent_running || return 0
        sleep 0.25
    done
    return 1
}

wait_for_answer() {
    for _ in $(seq 1 60); do
        "$installed/Contents/MacOS/spaceman" ctl status >/dev/null 2>&1 && return 0
        sleep 0.5
    done
    return 1
}

# Puts `$1` in place of the installed app, which stays untouched when any step is refused.
swap_in() {
    local source="$1" folder staged retired
    folder="$(dirname "$installed")"
    staged="$folder/.Spaceman.app.new.$$"
    retired="$folder/.Spaceman.app.old.$$"
    rm -rf "$staged" "$retired"
    if ! ditto "$source" "$staged" || ! codesign --verify --deep --strict "$staged"; then
        rm -rf "$staged"
        return 1
    fi
    if [ -d "$installed" ] && ! mv "$installed" "$retired"; then
        rm -rf "$staged"
        return 1
    fi
    if ! mv "$staged" "$installed"; then
        [ ! -d "$retired" ] || mv "$retired" "$installed"
        rm -rf "$staged"
        return 1
    fi
    rm -rf "$retired"
}

# --- Preconditions -----------------------------------------------------------

if [ -d "$(git rev-parse --git-path rebase-merge)" ] || [ -d "$(git rev-parse --git-path rebase-apply)" ]; then
    die "a rebase is in progress; finish it with 'git rebase --continue' (or '--abort') and run this again."
fi
if [ "$mode" != "check" ]; then
    [ "$(git branch --show-current)" = "main" ] || die "switch to 'main' first."
    [ -z "$(git status --porcelain)" ] || die "commit or stash your changes first."
    identity="${SPACEMAN_LOCAL_CODESIGN_IDENTITY:-$(git config --get spaceman.codesignIdentity || true)}"
    [ -n "$identity" ] || die "no signing identity; see --help."
    lock="$(git rev-parse --git-path update-fork.lock)"
    if ! mkdir "$lock" 2>/dev/null; then
        owner="$(cat "$lock/pid" 2>/dev/null || true)"
        if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then
            die "another update is running or waiting for you to be idle (pid $owner)."
        fi
        rm -rf "$lock"
        mkdir "$lock"
    fi
    echo "$$" > "$lock/pid"
    trap 'rm -rf "$lock"' EXIT
fi
git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$upstream_url"
git show-ref --verify --quiet refs/heads/blood || die "no local 'blood' branch mirroring upstream."

# --- Upstream ----------------------------------------------------------------

git fetch --quiet --no-tags upstream +blood:refs/remotes/upstream/blood
if [ "$target" != "upstream/blood" ]; then
    target="$(git rev-parse --verify --quiet "$target^{commit}")" || die "unknown commit for --to."
    git merge-base --is-ancestor "$target" upstream/blood || die "$target is not on upstream's 'blood'."
fi
missing="$(git rev-list --count "main..$target")"
if [ "$missing" -gt 0 ]; then
    say "$missing new upstream commit(s)"
    git --no-pager log --reverse --format='    %h %s' "main..$target" >&2
else
    say "main already has every commit up to $(git rev-parse --short "$target")"
fi
[ "$mode" != "check" ] || exit 0
if [ "$missing" -eq 0 ] && [ "$mode" != "reinstall" ]; then
    exit 0
fi

before="$(git rev-parse main)"
if [ "$missing" -gt 0 ]; then
    # The fork's own commits start where upstream's end: usually the merge base. When upstream
    # rewrote `blood`, the merge base is older than the mirror, and the mirror marks the start.
    base="$(git merge-base "$target" main || true)"
    if [ -z "$base" ] || ! git merge-base --is-ancestor blood "$base"; then
        base="$(git rev-parse blood)"
    fi
    say "Rebasing $(git rev-list --count "$base..main") commit(s) onto upstream"
    git rebase --onto "$target" "$base" main || fail 2 "conflict: fix the files, 'git add' them, 'git rebase --continue', and run this with --reinstall.
To give up instead: 'git rebase --abort'. Nothing was installed or pushed."
fi
if git merge-base --is-ancestor "$target" main && ! git merge-base --is-ancestor "$target" blood; then
    git branch --force blood "$target" >/dev/null
fi

# --- Test, build, sign -------------------------------------------------------

abandon() {
    die "$1 Nothing was installed or pushed.
main is at $(git rev-parse --short main); to go back: git reset --hard $(git rev-parse --short "$before")"
}

# shellcheck source=scripts/lib.sh
. "$root/scripts/lib.sh"
spaceman_read_toolchain_version "$root"
if ! (spaceman_find_blood "$root" "update-fork.sh") >/dev/null 2>&1; then
    say "Installing Blood $SPACEMAN_BLOOD_VERSION"
    scripts/install-toolchain.sh || abandon "The pinned Blood toolchain could not be installed."
fi

say "Testing"
scripts/build-macos.sh --test || abandon "Tests failed."

say "Building"
SPACEMAN_RELEASE_UNSIGNED=1 scripts/build-macos.sh --release >/dev/null || abandon "The build failed."

say "Signing"
for target in "$built/Contents/MacOS/spaceman" "$built/Contents/MacOS/spaceman-agent" "$built"; do
    extra=()
    [ "$target" != "$built" ] || extra=(--identifier anomaly.spaceman)
    codesign --force --timestamp=none --options runtime --sign "$identity" \
        "${extra[@]+"${extra[@]}"}" "$target" || abandon "Signing failed."
done
codesign --verify --deep --strict "$built" || abandon "The signature does not verify."

if [ -f "$config" ]; then
    "$built/Contents/MacOS/spaceman" config-check "$config" >&2 \
        || abandon "The new version rejects $config."
fi

# --- Publish -----------------------------------------------------------------

if [ "$push" -eq 1 ]; then
    say "Pushing"
    # A rebase rewrites `main`; the lease refuses if someone else pushed in the meantime.
    git push --quiet --force-with-lease origin blood main
fi

# --- Install -----------------------------------------------------------------

undone() {
    fail 3 "$1 main is $(git rev-parse --short main); the installed version is the previous one."
}

if [ "$install" -eq 1 ]; then
    if [ "$wait_idle" -gt 0 ]; then
        say "Waiting for $wait_idle idle seconds"
        while [ "$(idle_seconds)" -lt "$wait_idle" ] || screen_locked; do sleep 5; done
    fi
    say "Installing"
    rm -rf "$previous"
    if [ -d "$installed" ]; then
        mkdir -p "$(dirname "$previous")"
        ditto "$installed" "$previous"
    fi
    if agent_running; then
        # Hidden windows stay where they are; the new version picks them up.
        "$built/Contents/MacOS/spaceman" ctl restart --keep-parked >&2 \
            || undone "Spaceman refused to restart."
        wait_for_exit || undone "Spaceman did not exit."
    fi
    if ! swap_in "$built"; then
        [ ! -d "$installed" ] || open "$installed"
        undone "Could not copy the new version."
    fi
    open "$installed"
    if ! wait_for_answer; then
        if [ -d "$previous" ]; then
            say "The new version does not answer; putting the previous one back"
            pkill -TERM -f "^$agent" || true
            wait_for_exit || true
            swap_in "$previous" && open "$installed"
        fi
        undone "The new version did not start."
    fi
    "$installed/Contents/MacOS/spaceman" ctl status >&2
fi

say "Done: main is $(git rev-parse --short main), $(git rev-list --count blood..main) commit(s) over upstream $(git rev-parse --short blood)"
