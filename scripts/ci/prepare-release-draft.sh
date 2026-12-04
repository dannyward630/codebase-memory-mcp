#!/usr/bin/env bash
# Bind a release version to the dispatch commit before touching its draft.
set -euo pipefail

release_id=$(
    gh api --paginate --slurp "repos/$GITHUB_REPOSITORY/releases?per_page=100" |
        jq -er --arg tag "$VERSION" '
            [.[][] | select(.tag_name == $tag)] |
            if length == 0 then ""
            elif length == 1 and .[0].draft == true then (.[0].id | tostring)
            else error("refusing to modify a published or ambiguous release")
            end
        '
)
if [[ -n "$release_id" && ! "$release_id" =~ ^[1-9][0-9]*$ ]]; then
    echo "::error::Could not resolve a draft release ID for $VERSION" >&2
    exit 1
fi

# A normal push creates the tag or reuses it at the same commit. Git refuses
# to replace a tag pointing elsewhere, including if it changed after preflight.
git -c credential.helper= -c "credential.${GITHUB_SERVER_URL}.helper=!gh auth git-credential" \
    push origin "$GITHUB_SHA:refs/tags/$VERSION"

if [[ "$REPLACE_DRAFT" == true && -n "$release_id" ]]; then
    gh api --method DELETE "repos/$GITHUB_REPOSITORY/releases/$release_id"
fi
