#!/usr/bin/env bash
# Verify the exact set of uploaded draft assets against the same-run manifest.
set -euo pipefail

version="$1"
repository="$2"
manifest="$3"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

release_id=$(gh release view "$version" --repo "$repository" \
  --json databaseId,isDraft --jq 'select(.isDraft) | .databaseId')
if [[ ! "$release_id" =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::Could not resolve the draft release for $version" >&2
  exit 1
fi

gh api --paginate --slurp "repos/$repository/releases/$release_id/assets?per_page=100" |
  python3 "$script_dir/verify-release-asset-digests.py" "$manifest"
