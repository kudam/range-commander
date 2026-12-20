#!/usr/bin/env bash
# Publishes the source of one released version to the public repository as one new
# commit. The public repository never receives this repository's history: the commit
# is made from the tag's tree, and its only parent is the previous public commit.
set -euo pipefail

PUBLIC_REPO="kudam/range-commander"
# Tests point this at a local bare repository.
PUBLIC_URL="${PUBLIC_SOURCE_URL_FOR_TESTS:-https://github.com/$PUBLIC_REPO.git}"
# Never let a personal address reach a public commit.
PUBLIC_NAME="kudam"
PUBLIC_EMAIL="22303335+kudam@users.noreply.github.com"
# Local-only material that must never be part of a published tree.
FORBIDDEN_PATHS='^(AGENTS\.md|CLAUDE\.md|GEMINI\.md|\.mcp\.json|\.claude/|\.codex/|docs/)'

usage() {
	echo "Usage: scripts/publish-source.sh v<VERSION> [--check]" >&2
	exit 2
}

[[ "$#" -ge 1 && "$#" -le 2 ]] || usage
TAG="$1"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
CHECK_ONLY=0
if [[ "$#" -eq 2 ]]; then
	[[ "$2" == "--check" ]] || usage
	CHECK_ONLY=1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if ! TREE="$(git rev-parse --verify --quiet "refs/tags/$TAG^{tree}")"; then
	echo "error: tag $TAG does not exist in this repository" >&2
	exit 1
fi

if FOUND="$(git ls-tree -r --name-only "$TREE" | grep -E "$FORBIDDEN_PATHS")"; then
	echo "error: $TAG contains local-only files that must not be published:" >&2
	echo "$FOUND" | head -20 >&2
	exit 1
fi

# `git ls-remote --exit-code` returns 2 when the repository answers but has no such ref.
remote_ref() { # REF -> prints its commit, or nothing when the ref does not exist
	local output status=0
	output="$(git ls-remote --exit-code "$PUBLIC_URL" "$1" 2>/dev/null)" || status=$?
	if [[ "$status" -eq 0 ]]; then
		echo "${output%%[[:space:]]*}"
	elif [[ "$status" -ne 2 ]]; then
		echo "error: could not read $1 from $PUBLIC_URL" >&2
		return 1
	fi
}

PUBLISHED_TAG="$(remote_ref "refs/tags/$TAG")"
if [[ -n "$PUBLISHED_TAG" ]]; then
	echo "error: $TAG is already published in $PUBLIC_REPO" >&2
	exit 1
fi

PARENT="$(remote_ref refs/heads/main)"
PARENT_ARGS=()
if [[ -n "$PARENT" ]]; then
	git fetch --quiet --no-tags "$PUBLIC_URL" refs/heads/main
	if [[ "$(git rev-parse FETCH_HEAD)" != "$PARENT" ]]; then
		echo "error: the public main branch changed while it was being read" >&2
		exit 1
	fi
	if [[ "$(git rev-parse "$PARENT^{tree}")" == "$TREE" ]]; then
		echo "error: the public main branch already has exactly this source" >&2
		exit 1
	fi
	PARENT_ARGS=(-p "$PARENT")
fi

FILES="$(git ls-tree -r --name-only "$TREE" | wc -l | tr -d ' ')"
echo "Source of $TAG: $FILES files, tree $TREE"
echo "Previous public commit: ${PARENT:-none (this will be the first commit)}"

if [[ "$CHECK_ONLY" -eq 1 ]]; then
	echo "Check only; nothing was published."
	exit 0
fi

COMMIT="$(GIT_AUTHOR_NAME="$PUBLIC_NAME" GIT_AUTHOR_EMAIL="$PUBLIC_EMAIL" \
	GIT_COMMITTER_NAME="$PUBLIC_NAME" GIT_COMMITTER_EMAIL="$PUBLIC_EMAIL" \
	git commit-tree "$TREE" ${PARENT_ARGS[@]+"${PARENT_ARGS[@]}"} -m "Range Commander ${TAG#v}")"

# The new commit must add exactly one commit to what is already public.
EXPECTED=1
if [[ -n "$PARENT" ]]; then
	EXPECTED="$(($(git rev-list --count "$PARENT") + 1))"
fi
if [[ "$(git rev-list --count "$COMMIT")" -ne "$EXPECTED" ]]; then
	echo "error: the commit to publish would carry unexpected history" >&2
	exit 1
fi

# Not forced: if the public branch moved meanwhile, the push is refused.
git push --quiet --atomic "$PUBLIC_URL" "$COMMIT:refs/heads/main" "$COMMIT:refs/tags/$TAG"
echo "Published $TAG to $PUBLIC_REPO as commit $COMMIT"
