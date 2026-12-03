#!/usr/bin/env bash
# Verify draft assets against the checksum manifest preserved by this run.
set -euo pipefail

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <checksums.txt> <asset> [<asset> ...]" >&2
    exit 2
fi

manifest=$1
shift
for asset in "$@"; do
    if [[ ! -f "$asset" || -L "$asset" ]]; then
        echo "FAIL: release asset is missing or is not a regular file: $asset" >&2
        exit 1
    fi
    name=${asset##*/}
    expected=$(awk -v name="$name" '$2 == name { print $1 }' "$manifest")
    if [[ ! "$expected" =~ ^[a-f0-9]{64}$ ]]; then
        echo "FAIL: expected exactly one SHA-256 entry for $name" >&2
        exit 1
    fi
    actual=$(sha256sum < "$asset")
    if [[ "${actual%% *}" != "$expected" ]]; then
        echo "FAIL: SHA-256 mismatch for $name" >&2
        exit 1
    fi
done
echo "Verified SHA-256 for $# draft release assets"
