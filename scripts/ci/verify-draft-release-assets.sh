#!/usr/bin/env bash
# Verify the draft assets and print the release ID only after all checks pass.
set -euo pipefail

version="$1"
repository="$2"
shift 2
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

release_id=$(gh release view "$version" --repo "$repository" \
  --json databaseId,isDraft --jq 'select(.isDraft) | .databaseId')
if [[ ! "$release_id" =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::Could not resolve the draft release for $version" >&2
  exit 1
fi

gh api --paginate --slurp "repos/$repository/releases/$release_id/assets?per_page=100" |
  python3 "$script_dir/verify-release-asset-digests.py" "$@" >&2

tag_sha=$(gh api "repos/$repository/git/ref/tags/$version" \
  --jq 'select(.object.type == "commit") | .object.sha')
if [[ "$tag_sha" != "${GITHUB_SHA:?Missing release commit}" ]]; then
  echo "::error::Release tag $version does not point to the dispatch commit" >&2
  exit 1
fi

printf '%s\n' "$release_id"
