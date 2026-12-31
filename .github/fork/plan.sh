#!/usr/bin/env bash
# plan.sh <out>: decides whether this run publishes a version of the fork, and from which commit.
#
#   schedule           an upstream stable version this fork has not published yet, or commits on
#                      `main` whose own run did not get to publish them
#   workflow_dispatch  the same, or `main` again when there is none; with a version, `main` as that
#   push               `main` with the fork's own new commits
#
# Only upstream's stable versions count, never betas or commits, and only those written in Blood:
# the Rust 0.3 line shares the stable channel.
#
# Versions are upstream's with a counter: 0.4.1-fork.2 is this fork's second build of 0.4.1. Every
# published commit carries a `v<version>` tag, which is all the state there is.
#
# Writes `build`, `version`, `upstream`, `commit`, and `mirror` to $GITHUB_OUTPUT and, when there is
# something to build, source.tar.gz, notes.md, and (for a rebased `main`) candidate.bundle to <out>.
#
# Environment: EVENT, GH_TOKEN, GITHUB_OUTPUT, GITHUB_REPOSITORY, REQUESTED_VERSION (optional).
set -euo pipefail

out=$1
upstream_url=${UPSTREAM_URL:-https://github.com/anomalyco/spaceman.git}
manifest_url=${MANIFEST_URL:-https://anoma.ly/release/spaceman/desktop/stable.json}
mkdir -p "$out"

result() { printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; }
skip() {
  echo "Nothing to publish: $*"
  result build false
  exit 0
}
die() {
  echo "::error::$*"
  exit 1
}

main=$(git rev-parse HEAD)
requested=${REQUESTED_VERSION:-}
if [ -n "$requested" ]; then
  [[ "$requested" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9A-Za-z.-]+\.[0-9]+$ ]] || die "'$requested' is not like 0.4.0-fork.1."
  [ -z "$(git tag --list "v$requested")" ] || die "$requested is already published."
fi
if [ "$EVENT" = push ] && [ -n "$(git tag --points-at "$main" --list 'v*')" ]; then
  skip "$main is already published."
fi

mirror=$(git rev-parse origin/blood)
latest=$(git tag --list 'v*' --sort=-v:refname | head -n 1)

# Whether an open issue already covers upstream version $1.
blocked() {
  [ "$(gh issue list -R "$GITHUB_REPOSITORY" --label fork-release --state open --json body \
    --jq "[.[] | select(.body | contains(\"upstream-version: $1 \"))] | length")" != 0 ]
}
# Opens an issue about upstream version $1, titled $2 with its body on stdin, unless there is one.
report() {
  local stable=$1 title=$2
  blocked "$stable" && return 0
  { cat; printf '\n<!-- upstream-version: %s -->\n' "$stable"; } > "$out/issue.md"
  gh issue create -R "$GITHUB_REPOSITORY" --label fork-release --title "$title" --body-file "$out/issue.md"
}

# --- Upstream's stable version and its commit --------------------------------

manifest=$(curl -fsS --retry 3 -m 30 "$manifest_url")
stable=$(jq -r '.release.version' <<< "$manifest")
[[ "$stable" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Unexpected stable version '$stable'."
revoked=$(jq -r --arg stable "$stable" '.release.revoked_versions // [] | index($stable) != null' <<< "$manifest")

commit=""
fresh=false
tagged=0
git ls-remote --exit-code "$upstream_url" "refs/tags/v$stable" > /dev/null || tagged=$?
if [ "$tagged" = 0 ]; then
  git fetch --quiet --no-tags "$upstream_url" "+refs/tags/v$stable:refs/upstream-release"
  if git cat-file -e refs/upstream-release:workspace.blood 2>/dev/null; then
    commit=$(git rev-parse 'refs/upstream-release^{commit}')
    if [ "$revoked" = false ] && [ -z "$(git tag --list "v$stable-fork.*")" ]; then
      fresh=true
    fi
    echo "Upstream stable $stable is ${commit:0:7}."
  else
    echo "Upstream stable $stable is not written in Blood."
  fi
elif [ "$tagged" != 2 ]; then
  die "Could not reach $upstream_url."
else
  report "$stable" "Cannot find the commit of upstream $stable" <<< \
    "Upstream published **$stable** without a \`v$stable\` tag, so this fork cannot follow it by itself."
fi
if [ -n "$requested" ]; then
  fresh=false
fi
if [ "$EVENT" = schedule ]; then
  # The same paths a push ignores.
  if [ "$fresh" = false ] && { [ -z "$latest" ] ||
    git diff --quiet "refs/tags/$latest" "$main" -- . ':(exclude)*.md' ':(exclude)docs' ':(exclude).github'; }; then
    skip "no new stable version written in Blood, and main is published."
  fi
  ! blocked "$stable" || skip "an open issue already covers $stable; close it to try again."
fi

# --- The commit to build -----------------------------------------------------

candidate=$main
if [ "$EVENT" != push ] && [ "$fresh" = true ] && ! git merge-base --is-ancestor "$commit" "$main"; then
  # The fork's commits start where upstream's end: usually the merge base. When upstream rewrote
  # its history, the merge base is older than the mirror, and the mirror marks the start.
  base=$(git merge-base "$commit" "$main" || true)
  if [ -z "$base" ] || ! git merge-base --is-ancestor origin/blood "$base"; then
    base=$(git rev-parse origin/blood)
  fi
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git switch --quiet -c candidate "$main"
  if ! git rebase --quiet --onto "$commit" "$base" candidate; then
    files=$(git diff --name-only --diff-filter=U | sed 's/^/- `/; s/$/`/')
    git rebase --abort
    report "$stable" "Upstream $stable conflicts with this fork" << BODY
Upstream published **$stable** (${commit:0:7}), and it changes the same lines as this fork.

Files in conflict:

$files

The installed version keeps working. Rebase \`main\` onto ${commit:0:7}, push it, and close this issue.
BODY
    skip "$stable conflicts with this fork."
  fi
  candidate=$(git rev-parse candidate)
  git bundle create --quiet "$out/candidate.bundle" refs/heads/candidate --not "$main" "$commit"
  mirror=$commit
fi

# --- Its version -------------------------------------------------------------

if [ -n "$requested" ]; then
  name=${requested%.*}
elif [ "$revoked" = false ] && [ -n "$commit" ] && git merge-base --is-ancestor "$commit" "$candidate"; then
  name=$stable-fork
elif [ -n "$latest" ]; then
  name=${latest#v}
  name=${name%.*}
else
  die "main has no published version to count from."
fi
count=$(git tag --list "v$name.*" | sed "s/^v$name\.//" | grep -xE '[0-9]+' | sort -n | tail -n 1 || true)
version=${requested:-$name.$((${count:-0} + 1))}

# --- What goes into the build ------------------------------------------------

git archive --format=tar.gz --output "$out/source.tar.gz" "$candidate"
{
  if [ "$mirror" != "$(git rev-parse origin/blood)" ]; then
    printf '## New from upstream (%s)\n\n' "$stable"
    git log --reverse --format='- %s' "origin/blood..$mirror" | sed -E 's/ \(#[0-9]+\)//g'
    printf '\n'
  fi
  printf '## In this fork\n\n'
  git log --reverse --format='- %s' "$mirror..$candidate" | sed -E 's/ \(#[0-9]+\)//g'
} > "$out/notes.md"

echo "Publishing $version from $candidate."
result build true
result version "$version"
result upstream "$stable"
result commit "$candidate"
result mirror "$mirror"
