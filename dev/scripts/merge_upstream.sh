#!/usr/bin/env bash
# Merges an upstream Mealie release into this fork, on a separate branch.
#
# Usage: dev/scripts/merge_upstream.sh <tag>     e.g. dev/scripts/merge_upstream.sh v3.34.0
#
# If the merge has conflicts, fix and commit them, then run the same command again.
# Nothing is pushed.
set -euo pipefail

BASE_BRANCH="mealie-next"
REMOTE="upstream"
VERSIONS_DIR="mealie/alembic/versions"

info() { printf '\n==> %s\n' "$*"; }
die() { printf '\nError: %s\n' "$*" >&2; exit 1; }

# Without PRODUCTION=false, Mealie expects its data in /app/data
alembic() { PRODUCTION=false uv run alembic --config mealie/alembic/alembic.ini "$@"; }

[[ $# -eq 1 && $1 != -* ]] || die "usage: $0 <upstream tag>, e.g. $0 v3.34.0"
tag="$1"
branch="update-$tag"

cd "$(git rev-parse --show-toplevel)"

if git rev-parse -q --verify MERGE_HEAD >/dev/null; then
    die "a merge is still in progress. Fix the conflicts, 'git add' the files and 'git commit', then run this again."
fi
[[ -z "$(git status --porcelain)" ]] || die "you have uncommitted changes. Commit or stash them first."

info "Fetching $tag from $REMOTE"
# Fetching into FETCH_HEAD keeps upstream's tags out of this repository
git fetch --no-tags "$REMOTE" "refs/tags/$tag" || die "could not fetch tag '$tag' from '$REMOTE'."
release="$(git rev-parse 'FETCH_HEAD^{commit}')"

if git show-ref -q --verify "refs/heads/$branch"; then
    info "Continuing on the existing branch $branch"
    git switch "$branch"
elif git merge-base --is-ancestor "$release" "$BASE_BRANCH"; then
    info "$BASE_BRANCH already contains $tag, nothing to do"
    exit 0
else
    info "Creating $branch from $BASE_BRANCH"
    git switch -c "$branch" "$BASE_BRANCH"
fi

info "Merging $tag"
if ! git merge --no-edit --no-stat -m "chore: merge upstream $tag" "$release"; then
    cat >&2 <<MSG

The merge needs your help. Either fix it:
  1. edit the files listed above, then 'git add' them
  2. git commit --no-edit
  3. $0 $tag
or cancel it:
  git merge --abort && git switch $BASE_BRANCH && git branch -D $branch
MSG
    exit 1
fi

info "Checking the database migrations"
heads="$(alembic heads)"
count="$(grep -c '(head)' <<<"$heads" || true)"

if [[ "$count" -eq 0 ]]; then
    die "could not read the migration heads: $heads"
elif [[ "$count" -eq 1 ]]; then
    echo "One head, no merge migration needed."
else
    echo "$heads"
    info "Joining $count migration heads"
    alembic merge heads -m "merge upstream $tag"

    migration="$(git ls-files --others --exclude-standard -- "$VERSIONS_DIR")"
    [[ -f "$migration" ]] || die "expected one new migration in $VERSIONS_DIR, found: ${migration:-none}"
    # The template's type only allows a single parent, but a merge migration has several
    sed -i.bak 's/^down_revision: str | None/down_revision: str | tuple[str, ...] | None/' "$migration"
    rm "$migration.bak"
    uv run ruff check --quiet --fix "$migration"
    uv run ruff format "$migration"

    [[ "$(alembic heads | grep -c '(head)')" -eq 1 ]] || die "there is still more than one migration head."
    git add -- "$migration"
    git commit -m "chore: merge migrations of upstream $tag"
fi

info "Done: $tag is merged into $branch. Nothing was pushed."
cat <<MSG

Next steps:
  1. Run the tests:    mise run py:test && mise run ui:test
  2. Start Mealie with a COPY of your data, to check that the migrations run
  3. Take it over:     git switch $BASE_BRANCH && git merge --ff-only $branch
  4. Push it:          git push origin $BASE_BRANCH
  5. Back up your real data before you deploy

To discard it instead:
  git switch $BASE_BRANCH && git branch -D $branch
MSG
