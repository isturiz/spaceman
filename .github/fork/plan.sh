#!/usr/bin/env bash
# plan.sh <out>: decides whether this run publishes a version of the fork, and from which commit.
#
#   schedule           an upstream beta this fork has not published yet
#   workflow_dispatch  the same, or `main` again when there is none
#   push               `main` with the fork's own new commits
#
# Versions are upstream's with a counter: 0.4.0-beta.3.2 is this fork's second build of
# 0.4.0-beta.3. Every published commit carries a `v<version>` tag, which is all the state there is.
#
# Writes `build`, `version`, `beta`, `commit`, and `mirror` to $GITHUB_OUTPUT and, when there is
# something to build, source.tar.gz, notes.md, and (for a rebased `main`) candidate.bundle to <out>.
#
# Environment: EVENT, GH_TOKEN, GITHUB_OUTPUT, GITHUB_REPOSITORY.
set -euo pipefail

out=$1
upstream=anomalyco/spaceman
manifest_url=https://anoma.ly/release/spaceman/desktop/beta.json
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
if [ "$EVENT" = push ] && [ -n "$(git tag --points-at "$main" --list 'v*')" ]; then
  skip "$main is already published."
fi

git fetch --quiet --no-tags "https://github.com/$upstream.git" +blood:refs/remotes/upstream/blood
mirror=$(git rev-parse origin/blood)
latest=$(git tag --list 'v*' --sort=-v:refname | head -n 1)

# --- The latest upstream beta and its commit ---------------------------------

manifest=$(curl -fsS --retry 3 -m 30 "$manifest_url")
beta=$(jq -r '.release.version' <<< "$manifest")
published=$(jq -r '.published_at' <<< "$manifest")
[[ "$beta" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9A-Za-z.-]+$ ]] || die "Unexpected beta version '$beta'."
[[ "$published" =~ ^[0-9T:.-]+Z$ ]] || die "Unexpected beta date '$published'."
revoked=$(jq -r --arg beta "$beta" '.release.revoked_versions // [] | index($beta) != null' <<< "$manifest")

# The manifest names no commit, but exactly one successful release run was going on when the beta
# was published, and that run does.
commit=$(gh api "repos/$upstream/actions/workflows/release.yml/runs?branch=blood&per_page=100" |
  jq -r --arg at "$published" '
    [.workflow_runs[]
     | select(.conclusion == "success" and .created_at <= $at and .updated_at >= $at)
     | .head_sha] | unique | if length == 1 then .[0] else "" end')
if [ -n "$commit" ] && ! git merge-base --is-ancestor "$commit" upstream/blood; then
  commit=""
fi
echo "Upstream beta $beta, published $published from ${commit:-an unknown commit}."

fresh=false
if [ "$revoked" = false ] && [ -n "$commit" ] && [ -z "$(git tag --list "v$beta.*")" ]; then
  fresh=true
fi
if [ "$EVENT" = schedule ]; then
  [ "$fresh" = true ] || skip "$beta is published, revoked, or its release run has not finished."
  blocked=$(gh issue list -R "$GITHUB_REPOSITORY" --label fork-release --state open --json body \
    --jq "[.[] | select(.body | contains(\"upstream-beta: $beta \"))] | length")
  [ "$blocked" = 0 ] || skip "an open issue already covers $beta; close it to try again."
fi

# --- The commit to build -----------------------------------------------------

candidate=$main
if [ "$EVENT" != push ] && [ "$fresh" = true ] && ! git merge-base --is-ancestor "$commit" "$main"; then
  # The fork's commits start where upstream's end: usually the merge base. When upstream rewrote
  # `blood`, the merge base is older than the mirror, and the mirror marks the start.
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
    {
      printf 'Upstream published **%s** (%s), and it changes the same lines as this fork.\n\n' "$beta" "${commit:0:7}"
      printf 'Files in conflict:\n\n%s\n\n' "$files"
      printf 'The installed version keeps working. Rebase `main` onto %s, push it, and close this issue.\n\n' "${commit:0:7}"
      printf '<!-- upstream-beta: %s -->\n' "$beta"
    } > "$out/issue.md"
    gh issue create -R "$GITHUB_REPOSITORY" --label fork-release \
      --title "$beta conflicts with this fork" --body-file "$out/issue.md"
    skip "$beta conflicts with this fork."
  fi
  candidate=$(git rev-parse candidate)
  git bundle create --quiet "$out/candidate.bundle" refs/heads/candidate --not "$main" "$commit"
  mirror=$commit
fi

# --- Its version -------------------------------------------------------------

if [ "$revoked" = false ] && [ -n "$commit" ] && git merge-base --is-ancestor "$commit" "$candidate"; then
  name=$beta
elif [ -n "$latest" ]; then
  name=${latest#v}
  name=${name%.*}
else
  die "main does not contain a published upstream beta yet."
fi
count=$(git tag --list "v$name.*" | sed "s/^v$name\.//" | grep -xE '[0-9]+' | sort -n | tail -n 1 || true)
version="$name.$((${count:-0} + 1))"

# --- What goes into the build ------------------------------------------------

git archive --format=tar.gz --output "$out/source.tar.gz" "$candidate"
{
  if [ "$mirror" != "$(git rev-parse origin/blood)" ]; then
    printf '## New from upstream (%s)\n\n' "$beta"
    git log --reverse --format='- %s' "origin/blood..$mirror" | sed -E 's/ \(#[0-9]+\)//g'
    printf '\n'
  fi
  printf '## In this fork\n\n'
  git log --reverse --format='- %s' "$mirror..$candidate" | sed -E 's/ \(#[0-9]+\)//g'
} > "$out/notes.md"

echo "Publishing $version from $candidate."
result build true
result version "$version"
result beta "$name"
result commit "$candidate"
result mirror "$mirror"
