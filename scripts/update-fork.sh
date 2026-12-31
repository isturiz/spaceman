#!/usr/bin/env bash
# Rebase this fork's commits onto upstream's `blood` branch, then test, build, sign, install, and
# push the result.
#
# Usage:
#   scripts/update-fork.sh [--check | --reinstall] [--no-install] [--no-push]
#
# `blood` mirrors `upstream/blood` and never holds commits of its own. `main` is `blood` plus this
# fork's commits, so `git log blood..main` is always the whole difference.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
upstream_url="https://github.com/anomalyco/spaceman.git"
installed="/Applications/Spaceman.app"
agent="$installed/Contents/MacOS/spaceman-agent"
built="$root/out/Spaceman.app"
previous="$root/out/previous/Spaceman.app"
config="${SPACEMAN_CONFIG:-$HOME/Library/Application Support/Spaceman/config.toml}"
mode="update"
install=1
push=1

say() { printf '\n==> %s\n' "$*" >&2; }
die() {
    printf 'update-fork.sh: %s\n' "$*" >&2
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check) mode="check"; shift ;;
        --reinstall) mode="reinstall"; shift ;;
        --no-install) install=0; shift ;;
        --no-push) push=0; shift ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/update-fork.sh [--check | --reinstall] [--no-install] [--no-push]

  (no option)    Rebase `main` onto upstream's `blood`, then test, build, sign, install, and push.
                 Does nothing when upstream has no new commits.
  --check        Only list the upstream commits `main` does not have yet.
  --reinstall    Build and install `main` even when upstream has no new commits.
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

swap_in() {
    local source="$1" staged="/Applications/.Spaceman.app.new.$$"
    rm -rf "$staged"
    if ! ditto "$source" "$staged" || ! codesign --verify --deep --strict "$staged"; then
        rm -rf "$staged"
        return 1
    fi
    rm -rf "$installed"
    mv "$staged" "$installed"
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
fi
git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$upstream_url"
git show-ref --verify --quiet refs/heads/blood || die "no local 'blood' branch mirroring upstream."

# --- Upstream ----------------------------------------------------------------

git fetch --quiet --no-tags upstream +blood:refs/remotes/upstream/blood
missing="$(git rev-list --count main..upstream/blood)"
if [ "$missing" -gt 0 ]; then
    say "$missing new upstream commit(s)"
    git --no-pager log --reverse --format='    %h %s' main..upstream/blood >&2
else
    say "main already has every upstream commit"
fi
[ "$mode" != "check" ] || exit 0
if [ "$missing" -eq 0 ] && [ "$mode" != "reinstall" ]; then
    exit 0
fi

before="$(git rev-parse main)"
if [ "$missing" -gt 0 ]; then
    # The fork's own commits start where upstream's end: usually the merge base. When upstream
    # rewrote `blood`, the merge base is older than the mirror, and the mirror marks the start.
    base="$(git merge-base upstream/blood main || true)"
    if [ -z "$base" ] || ! git merge-base --is-ancestor blood "$base"; then
        base="$(git rev-parse blood)"
    fi
    say "Rebasing $(git rev-list --count "$base..main") commit(s) onto upstream"
    git rebase --onto upstream/blood "$base" main || die "conflict: fix the files, 'git add' them, 'git rebase --continue', and run this with --reinstall.
To give up instead: 'git rebase --abort'. Nothing was installed or pushed."
fi
git branch --force blood upstream/blood >/dev/null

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

# --- Install -----------------------------------------------------------------

if [ "$install" -eq 1 ]; then
    say "Installing"
    rm -rf "$previous"
    if [ -d "$installed" ]; then
        mkdir -p "$(dirname "$previous")"
        ditto "$installed" "$previous"
    fi
    if agent_running; then
        # Hidden windows stay where they are; the new version picks them up.
        "$built/Contents/MacOS/spaceman" ctl restart --keep-parked >&2 \
            || abandon "Spaceman refused to restart."
        wait_for_exit || abandon "Spaceman did not exit."
    fi
    if ! swap_in "$built"; then
        [ ! -d "$installed" ] || open "$installed"
        abandon "Could not copy the new version."
    fi
    open "$installed"
    if ! wait_for_answer; then
        if [ -d "$previous" ]; then
            say "The new version does not answer; putting the previous one back"
            pkill -TERM -f "^$agent" || true
            wait_for_exit || true
            swap_in "$previous" && open "$installed"
        fi
        abandon "The new version did not start."
    fi
    "$installed/Contents/MacOS/spaceman" ctl status >&2
fi

# --- Publish -----------------------------------------------------------------

if [ "$push" -eq 1 ]; then
    say "Pushing"
    # A rebase rewrites `main`; the lease refuses if someone else pushed in the meantime.
    git push --quiet --force-with-lease origin blood main
fi
say "Done: main is $(git rev-parse --short main), $(git rev-list --count blood..main) commit(s) over upstream $(git rev-parse --short blood)"
