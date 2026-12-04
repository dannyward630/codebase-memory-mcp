#!/usr/bin/env bash
# benchmark-search-graph.sh — Time search_graph name_pattern= queries against a
# codebase-memory-mcp binary to measure the regex / LIKE pre-filter performance.
#
# Usage:
#   scripts/benchmark-search-graph.sh <binary-path> <repo-path>
#
# Example:
#   scripts/benchmark-search-graph.sh ./build/c/codebase-memory-mcp ~/src/my-project
#
# The repository is indexed (untimed) into a private runtime and cache first;
# the queries then run against that index through a daemon this run keeps warm,
# so a timing never includes daemon activation and never touches the operator's
# live store (#1696).

set -euo pipefail

BINARY="${1:?Usage: $0 <binary-path> <repo-path>}"
REPO="${2:?Usage: $0 <binary-path> <repo-path>}"
REPO=$(cd "$REPO" && pwd -P)

# shellcheck source=test-runtime.sh
source "$(dirname "${BASH_SOURCE[0]}")/test-runtime.sh"
cbm_test_runtime_init
BENCH_TMP=""
trap 'cbm_test_runtime_cleanup "$BINARY"; [ -z "$BENCH_TMP" ] || rm -rf -- "$BENCH_TMP"' EXIT
BENCH_TMP=$(mktemp -d)
INDEX_ERR="$BENCH_TMP/index-stderr.log"
DAEMON_START_LOG="$BENCH_TMP/daemon-start.log"
QUERY_ERR="$BENCH_TMP/query-stderr.log"

# Its output is kept for the failure path: the product names why a daemon did
# not start, and that is the part an operator needs.
if ! "$BINARY" daemon start >"$DAEMON_START_LOG" 2>&1; then
    echo "private daemon did not start" >&2
    if [ -s "$DAEMON_START_LOG" ]; then
        echo "--- daemon start output ---" >&2
        cat "$DAEMON_START_LOG" >&2
    fi
    exit 1
fi
# One pre-escaped spelling of the path, the way the soak harness builds its
# own: a repository path may legitimately contain a quote or a backslash, and
# hand-built JSON turns that into a parse error.
REPO_JSON=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$REPO")
# Index and parse keep their stderr instead of discarding it: without it the
# failure below names only its symptom, and the cause — an unreadable
# repository, a refused daemon, a malformed envelope — is unrecoverable.
INDEX_JSON=$("$BINARY" cli index_repository "{\"repo_path\":$REPO_JSON,\"mode\":\"full\"}" \
    2>"$INDEX_ERR" || echo '{}')
PROJECT_JSON=$(printf '%s\n' "$INDEX_JSON" | python3 -c "
import json, sys
d = json.load(sys.stdin)
if 'content' in d:
    d = json.loads(d['content'][0]['text'])
project = d.get('project')
if not isinstance(project, str) or not project:
    sys.exit('index response has no project name')
print(json.dumps(project))
" 2>>"$INDEX_ERR" || echo "")
if [ -z "$PROJECT_JSON" ]; then
    echo "index of $REPO did not report a project" >&2
    if [ -s "$INDEX_ERR" ]; then
        echo "--- index/parse stderr ---" >&2
        cat "$INDEX_ERR" >&2
    fi
    if [ -n "$INDEX_JSON" ]; then
        echo "--- index response (first 500 bytes) ---" >&2
        printf '%.500s\n' "$INDEX_JSON" >&2
    fi
    exit 1
fi

echo "Binary:  $BINARY"
printf 'Project: %s (indexed from %s)\n' "$PROJECT_JSON" "$REPO"
echo ""

run_case() {
    local label="$1"
    local request="$2"
    local start end elapsed_ms result rc=0 count

    start=$(date +%s%3N)
    result=$(printf '%s\n' "$request" | "$BINARY" 2>"$QUERY_ERR") || rc=$?
    end=$(date +%s%3N)
    elapsed_ms=$(( end - start ))
    if [ "$rc" -ne 0 ]; then
        printf 'Benchmark query %s failed with exit status %s\n' "$label" "$rc" >&2
        cat "$QUERY_ERR" >&2
        return 1
    fi

    if ! count=$(printf '%s\n' "$result" | python3 -c '
import json
import re
import sys

response = json.load(sys.stdin)
result = response.get("result")
if "error" in response or not isinstance(result, dict) or result.get("isError"):
    sys.exit("search_graph did not succeed")
text = result["content"][0]["text"]
try:
    payload = json.loads(text)
except json.JSONDecodeError:
    match = re.search(r"^total:[ \t]+([0-9]+)[ \t]*$", text, re.MULTILINE)
    total = int(match[1]) if match else None
else:
    total = payload.get("total", payload.get("count"))
if type(total) is not int or total < 0:
    sys.exit("search_graph returned no valid result count")
print(total)
'); then
        printf 'Benchmark query %s returned no usable result\n' "$label" >&2
        return 1
    fi

    printf "  %-55s %5dms  (total=%s)\n" "$label" "$elapsed_ms" "$count"
}

sg() {
    printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_graph","arguments":{"project":%s,%s}}}' \
        "$PROJECT_JSON" "$1"
}

echo "=== search_graph name_pattern= benchmarks ==="
run_case "name_pattern=.*Controller.*"         "$(sg '"name_pattern":".*Controller.*","limit":20')"
run_case "name_pattern=.*Service.*"            "$(sg '"name_pattern":".*Service.*","limit":20')"
run_case "name_pattern=.*Repository.*"         "$(sg '"name_pattern":".*Repository.*","limit":20')"
run_case "name_pattern=specificFunctionName"   "$(sg '"name_pattern":"specificFunctionName","limit":20')"
run_case "label=Method + name_pattern=.*get.*" "$(sg '"label":"Method","name_pattern":".*get.*","limit":20')"

echo ""
echo "=== search_graph query= benchmarks (BM25 path) ==="
run_case "query=controller service handler"                   "$(sg '"query":"controller service handler","limit":20')"
run_case "query=user authentication permission role"          "$(sg '"query":"user authentication permission role","limit":20')"
run_case "query=create update delete manage list view admin"  "$(sg '"query":"create update delete manage list view admin","limit":20')"
