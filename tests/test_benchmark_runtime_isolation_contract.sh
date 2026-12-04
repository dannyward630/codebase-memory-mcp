#!/usr/bin/env bash
set -euo pipefail

# Runtime-isolation contract for the benchmark harnesses (#1696, follow-up to
# #1691).
#
# scripts/benchmark-index.sh and scripts/benchmark-search-graph.sh ran the
# product with no runtime or cache of their own: the index landed in the
# operator's live store, every one-shot joined the operator's account daemon,
# and the timings depended on whatever that daemon was doing. Drive both with
# an environment-probe fixture and require that no product process ever
# receives the caller's runtime or cache, that the index benchmark records
# the setup cost it now pays explicitly, and that a refused index fails the
# run, names its cause, and leaves nothing behind. A daemon that refuses to
# start or to stop fails the run the same way, and a kept runtime is handed
# over only once its daemon stopped.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

normalize_path() {
    local path=${1%$'\r'}
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -u "$path" 2>/dev/null && return 0
    fi
    printf '%s\n' "${path//\\//}"
}

ENV_PROBE="$WORKDIR/environment-probe"
cat > "$ENV_PROBE" <<'EOF'
#!/usr/bin/env bash
printf '%s\t%s\n' "${CBM_CACHE_DIR-}" "${CBM_RUNTIME_DIR-}" >> "$CBM_BENCH_ENV_PROBE"
if [[ "${1-} ${2-}" == "cli index_repository" ]]; then
    [[ -z "${CBM_BENCH_REQUEST_LOG-}" ]] || printf '%s\n' "${3-}" >> "$CBM_BENCH_REQUEST_LOG"
    if [[ -n "${CBM_BENCH_PROBE_PROJECT_JSON-}" ]]; then
        printf '%s\n' "$CBM_BENCH_PROBE_PROJECT_JSON"
        exit 0
    fi
    if [[ -n "${CBM_BENCH_PROBE_INDEX_OK-}" ]]; then
        printf '%s\n' '{"project":"probe"}'
        exit 0
    fi
    echo "probe: index refused" >&2
    exit 1
fi
if [[ "${1-} ${2-}" == "daemon start" && -n "${CBM_BENCH_PROBE_START_REFUSED-}" ]]; then
    echo "probe: daemon start refused" >&2
    exit 1
fi
# The product reports a busy refusal (a committed client still uses the
# daemon) on stdout, so that is where the fixture reports its own.
if [[ "${1-} ${2-}" == "daemon stop" && -n "${CBM_BENCH_PROBE_STOP_REFUSED-}" ]]; then
    echo "probe: daemon NOT stopped, a committed client still uses it"
    exit 1
fi
if [[ "${1-} ${2-}" == "daemon stop" && -n "${CBM_BENCH_PROBE_HANDOFF_DIR-}" ]]; then
    mkdir -p -- "$CBM_BENCH_PROBE_HANDOFF_DIR"
fi
[[ "${1-} ${2-}" == "daemon status" ]] && exit 1
if [[ $# -eq 0 && -n "${CBM_BENCH_GRAPH_LOG-}" ]]; then
    IFS= read -r request || exit 1
    printf '%s\n' "$request" >> "$CBM_BENCH_GRAPH_LOG"
    case "${CBM_BENCH_GRAPH_FAILURE-}" in
        process) echo 'probe: graph process failed' >&2; exit 7 ;;
        rpc) printf '%s\n' '{"error":{"code":-32603,"message":"probe failed"}}' ;;
        tool) printf '%s\n' '{"result":{"isError":true,"content":[{"text":"probe failed"}]}}' ;;
        response) printf '%s\n' '{"result":{"content":[{"text":"no usable count"}]}}' ;;
        *) printf '%s\n' '{"result":{"isError":false,"content":[{"text":"nodes: []\ntotal: 0\n"}]}}' ;;
    esac
fi
exit 0
EOF
chmod +x "$ENV_PROBE"

CALLER_CACHE="$WORKDIR/caller-cache"
CALLER_RUNTIME="$WORKDIR/caller-runtime"
REPO="$WORKDIR/repo"
mkdir -p "$CALLER_CACHE" "$CALLER_RUNTIME" "$REPO"
echo 'def bench(): return 1' > "$REPO/bench.py"
CALLER_CACHE_NORMALIZED=$(normalize_path "$CALLER_CACHE")
CALLER_RUNTIME_NORMALIZED=$(normalize_path "$CALLER_RUNTIME")

# The fixture answers nothing, so the search benchmark stops once the index
# reports no project; only the environment handed to the product is under test.
assert_isolated() {
    local harness="$1" env_log="$2" private_root=""
    [[ -s "$env_log" ]] || fail "$harness did not execute the environment-probe fixture"
    while IFS=$'\t' read -r child_cache_raw child_runtime_raw; do
        local child_cache child_runtime
        child_cache=$(normalize_path "$child_cache_raw")
        child_runtime=$(normalize_path "$child_runtime_raw")
        if [[ -z "$child_runtime" || "$child_runtime" == "$CALLER_RUNTIME_NORMALIZED" ]]; then
            fail "$harness exposed the caller CBM_RUNTIME_DIR to a product process"
        fi
        if [[ -z "$child_cache" || "$child_cache" == "$CALLER_CACHE_NORMALIZED" ]]; then
            fail "$harness exposed the caller CBM_CACHE_DIR to a product process"
        fi
        if [[ "${child_runtime%/*}" != "${child_cache%/*}" ||
              "${child_runtime##*/}" != "runtime" || "${child_cache##*/}" != "cache" ]]; then
            fail "$harness runtime/cache were not isolated beneath one private root"
        fi
        if [[ -n "$private_root" && "$private_root" != "${child_runtime%/*}" ]]; then
            fail "$harness switched private roots mid-run"
        fi
        private_root="${child_runtime%/*}"
    done < "$env_log"
    [[ ! -e "$private_root" ]] || fail "$harness left its private root behind: $private_root"
}

# The fixture refuses the index. That must fail the run — after the timing
# files are written, so the caller keeps its figures — and name its cause: the
# fixture's one stderr line has to reach the output.
INDEX_LOG="$WORKDIR/index-environment.log"
index_rc=0
CBM_CACHE_DIR="$CALLER_CACHE" \
CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
CBM_BENCH_ENV_PROBE="$INDEX_LOG" \
    "$ROOT/scripts/benchmark-index.sh" "$ENV_PROBE" probe "$REPO" "$WORKDIR/results" \
    > "$WORKDIR/index.out" 2>&1 || index_rc=$?
[[ "$index_rc" -ne 0 ]] || fail "benchmark-index exited 0 after a refused index"
assert_isolated "benchmark-index" "$INDEX_LOG"
for metric in setup-time total-time index-time; do
    [[ -s "$WORKDIR/results/probe/$metric.txt" ]] ||
        fail "benchmark-index did not record $metric.txt"
done
grep -q -- '--- index stderr ---' "$WORKDIR/index.out" ||
    fail "benchmark-index hid the index stderr behind its own message"
grep -q 'probe: index refused' "$WORKDIR/index.out" ||
    fail "benchmark-index did not surface the cause of the index failure"

# The evaluation plan indexes a language and then reads that index from its own
# MCP session (docs/EVALUATION_PLAN.md §7). Asked to keep the runtime, a
# successful run must leave its root behind and record the paths as JSON
# that reach it — and they must be the paths the product processes actually
# used. Unasked, the root is gone (asserted above). The fixture answers this
# index with a minimal envelope, so what is kept is an index that succeeded.
KEEP_LOG="$WORKDIR/keep-environment.log"
KEEP_RESULTS="$WORKDIR/kept results"
mkdir -p "$KEEP_RESULTS/keep"
printf '%s\n' 'CBM_BENCH_RUNTIME_ROOT=/stale/root/from/an/earlier/run' > "$KEEP_RESULTS/keep/runtime-root.txt"
keep_rc=0
CBM_CACHE_DIR="$CALLER_CACHE" \
CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
CBM_BENCH_ENV_PROBE="$KEEP_LOG" \
CBM_BENCH_PROBE_INDEX_OK=1 \
CBM_BENCH_KEEP_RUNTIME=1 \
    "$ROOT/scripts/benchmark-index.sh" "$ENV_PROBE" keep "$REPO" "$KEEP_RESULTS" \
    > "$WORKDIR/keep.out" 2>&1 || keep_rc=$?
[[ "$keep_rc" -eq 0 ]] || fail "benchmark-index failed a run whose index succeeded (exit $keep_rc)"
KEPT_PROJECT=$(cat "$KEEP_RESULTS/keep/project.txt" 2>/dev/null || true)
[[ "${KEPT_PROJECT%$'\r'}" == "probe" ]] ||
    fail "benchmark-index did not record the project the index reported: '${KEPT_PROJECT:-<none>}'"
HANDOFF="$KEEP_RESULTS/keep/runtime-root.json"
[[ -s "$HANDOFF" ]] || fail "benchmark-index was asked to keep its runtime but recorded no handoff"
[[ ! -e "$KEEP_RESULTS/keep/runtime-root.txt" ]] || fail "benchmark-index left a legacy shell handoff behind"
handoff_value() {
    python3 -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8"))[sys.argv[2]])' "$HANDOFF" "$1"
}
KEPT_ROOT=$(handoff_value CBM_BENCH_RUNTIME_ROOT)
KEPT_RUNTIME=$(handoff_value CBM_RUNTIME_DIR)
KEPT_CACHE=$(handoff_value CBM_CACHE_DIR)
[[ -n "$KEPT_ROOT" && -d "$KEPT_ROOT" && ! -L "$KEPT_ROOT" ]] ||
    fail "benchmark-index did not keep its runtime root: ${KEPT_ROOT:-<none>}"
[[ -d "$KEPT_ROOT/cache" && -d "$KEPT_ROOT/runtime" ]] ||
    fail "the kept root $KEPT_ROOT lost its cache or runtime directory"
grep -qF -- "${KEPT_CACHE}"$'\t'"${KEPT_RUNTIME}" "$KEEP_LOG" ||
    fail "runtime-root.json does not name the runtime and cache the product processes used"
rm -rf -- "$KEPT_ROOT"

# If the destination is unusable after a successful stop, the harness still
# owns the private root and must clean up without publishing a partial file.
COLLISION_LOG="$WORKDIR/keep-handoff-collision-environment.log"
COLLISION_OUT="$WORKDIR/results/keep-handoff-collision"
collision_rc=0
CBM_CACHE_DIR="$CALLER_CACHE" \
CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
CBM_BENCH_ENV_PROBE="$COLLISION_LOG" \
CBM_BENCH_PROBE_INDEX_OK=1 \
CBM_BENCH_PROBE_HANDOFF_DIR="$COLLISION_OUT/runtime-root.json" \
CBM_BENCH_KEEP_RUNTIME=1 \
    "$ROOT/scripts/benchmark-index.sh" "$ENV_PROBE" keep-handoff-collision "$REPO" "$WORKDIR/results" \
    > "$WORKDIR/keep-handoff-collision.out" 2>&1 || collision_rc=$?
[[ "$collision_rc" -ne 0 ]] || fail "benchmark-index exited 0 without publishing a handoff"
assert_isolated "benchmark-index (keep, handoff collision)" "$COLLISION_LOG"
[[ -d "$COLLISION_OUT/runtime-root.json" ]] || fail "benchmark-index removed the colliding directory"
[[ -z $(find "$COLLISION_OUT" -name '.runtime-root.*' -print -quit) ]] ||
    fail "benchmark-index left a staged handoff behind"

# The handoff promises a stopped daemon, so a kept runtime is handed over only
# once `daemon stop` succeeded. A refused stop fails the run, writes no handoff
# and keeps the root: the daemon may still be using it, so removing it is not
# the harness's call. The refusal itself has to reach the output.
STOP_LOG="$WORKDIR/keep-stop-refused-environment.log"
STOP_HANDOFF="$WORKDIR/results/keep-stop-refused/runtime-root.json"
stop_rc=0
CBM_CACHE_DIR="$CALLER_CACHE" \
CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
CBM_BENCH_ENV_PROBE="$STOP_LOG" \
CBM_BENCH_PROBE_INDEX_OK=1 \
CBM_BENCH_PROBE_STOP_REFUSED=1 \
CBM_BENCH_KEEP_RUNTIME=1 \
    "$ROOT/scripts/benchmark-index.sh" "$ENV_PROBE" keep-stop-refused "$REPO" "$WORKDIR/results" \
    > "$WORKDIR/keep-stop-refused.out" 2>&1 || stop_rc=$?
[[ -s "$STOP_LOG" ]] || fail "benchmark-index (keep, refused stop) did not execute the environment-probe fixture"
STOP_RUNTIME=$(normalize_path "$(tail -n 1 "$STOP_LOG" | cut -f2)")
STOP_ROOT="${STOP_RUNTIME%/*}"
stop_root_kept=0
[[ ! -d "$STOP_ROOT/runtime" ]] || stop_root_kept=1
# Removed here, before any verdict, so a failing assertion leaks no root.
case "${STOP_ROOT##*/}" in
cbmrt.?* | cbmrt-?*) rm -rf -- "$STOP_ROOT" ;;
*) fail "benchmark-index (keep, refused stop) used an unexpected private root: $STOP_ROOT" ;;
esac
[[ "$stop_rc" -ne 0 ]] || fail "benchmark-index exited 0 although its daemon refused to stop"
[[ ! -e "$STOP_HANDOFF" ]] || fail "benchmark-index handed over a runtime whose daemon refused to stop"
(( stop_root_kept )) || fail "benchmark-index removed a runtime root whose daemon refused to stop"
grep -q 'probe: daemon NOT stopped' "$WORKDIR/keep-stop-refused.out" ||
    fail "benchmark-index did not surface why its daemon refused to stop"

# A controller timeout has the same ownership outcome as a refused stop.
# Simulate the deadline without starting a daemon or waiting for 20 seconds.
TIMER_DIR="$WORKDIR/timer-bin"
mkdir "$TIMER_DIR"
cat > "$TIMER_DIR/timeout" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$CBM_BENCH_TIMER_LOG"
exit 124
EOF
chmod +x "$TIMER_DIR/timeout"
TIMED_LOG="$WORKDIR/keep-stop-timeout-environment.log"
timed_rc=0
PATH="$TIMER_DIR:$PATH" \
CBM_BENCH_TIMER_LOG="$WORKDIR/timer.args" \
CBM_BENCH_ENV_PROBE="$TIMED_LOG" \
CBM_BENCH_PROBE_INDEX_OK=1 \
CBM_BENCH_KEEP_RUNTIME=1 \
    "$ROOT/scripts/benchmark-index.sh" "$ENV_PROBE" keep-stop-timeout "$REPO" "$WORKDIR/results" \
    > "$WORKDIR/keep-stop-timeout.out" 2>&1 || timed_rc=$?
[[ -s "$TIMED_LOG" ]] || fail "benchmark-index did not execute the timed-stop fixture"
TIMED_RUNTIME=$(normalize_path "$(tail -n 1 "$TIMED_LOG" | cut -f2)")
TIMED_ROOT="${TIMED_RUNTIME%/*}"
timed_root_kept=0
[[ ! -d "$TIMED_ROOT/runtime" ]] || timed_root_kept=1
case "${TIMED_ROOT##*/}" in
cbmrt.?* | cbmrt-?*) rm -rf -- "$TIMED_ROOT" ;;
*) fail "benchmark-index used an unexpected private root: $TIMED_ROOT" ;;
esac
[[ "$timed_rc" -ne 0 ]] || fail "benchmark-index exited 0 after a timed-out stop"
[[ ! -e "$WORKDIR/results/keep-stop-timeout/runtime-root.json" ]] ||
    fail "benchmark-index handed over a runtime after a timed-out stop"
(( timed_root_kept )) || fail "benchmark-index removed a runtime root after a timed-out stop"
grep -Fq -- '-s KILL 20' "$WORKDIR/timer.args" || fail "benchmark-index missed the stop deadline"

# Asked to keep the runtime and refused the index, the harness has nothing worth
# keeping: the run fails, no root survives, and no handoff is written — nor left
# over from an earlier run, since the evaluation loop reuses the results
# directory.
REFUSED_LOG="$WORKDIR/keep-refused-environment.log"
REFUSED_HANDOFF="$WORKDIR/results/keep-refused/runtime-root.json"
mkdir -p "${REFUSED_HANDOFF%/*}"
echo '{"CBM_BENCH_RUNTIME_ROOT":"/stale/root/from/an/earlier/run"}' > "$REFUSED_HANDOFF"
refused_rc=0
CBM_CACHE_DIR="$CALLER_CACHE" \
CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
CBM_BENCH_ENV_PROBE="$REFUSED_LOG" \
CBM_BENCH_KEEP_RUNTIME=1 \
    "$ROOT/scripts/benchmark-index.sh" "$ENV_PROBE" keep-refused "$REPO" "$WORKDIR/results" \
    > "$WORKDIR/keep-refused.out" 2>&1 || refused_rc=$?
[[ "$refused_rc" -ne 0 ]] || fail "benchmark-index exited 0 after a refused index it was asked to keep"
for metric in setup-time total-time index-time; do
    [[ -s "$WORKDIR/results/keep-refused/$metric.txt" ]] ||
        fail "benchmark-index did not record $metric.txt for a refused index"
done
assert_isolated "benchmark-index (keep, refused index)" "$REFUSED_LOG"
[[ ! -e "$REFUSED_HANDOFF" ]] || fail "benchmark-index left a handoff for an index that failed"

# The same holds for a run that never reaches the index: one whose repository
# does not exist fails during setup, and an earlier run's handoff in the reused
# results directory must already be gone by then.
SETUP_HANDOFF="$WORKDIR/results/setup-failed/runtime-root.json"
mkdir -p "${SETUP_HANDOFF%/*}"
echo '{"CBM_BENCH_RUNTIME_ROOT":"/stale/root/from/an/earlier/run"}' > "$SETUP_HANDOFF"
setup_rc=0
CBM_CACHE_DIR="$CALLER_CACHE" \
CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
CBM_BENCH_ENV_PROBE="$WORKDIR/setup-failed-environment.log" \
CBM_BENCH_KEEP_RUNTIME=1 \
    "$ROOT/scripts/benchmark-index.sh" "$ENV_PROBE" setup-failed "$WORKDIR/no-such-repo" "$WORKDIR/results" \
    > "$WORKDIR/setup-failed.out" 2>&1 || setup_rc=$?
[[ "$setup_rc" -ne 0 ]] || fail "benchmark-index exited 0 for a repository that does not exist"
[[ ! -e "$SETUP_HANDOFF" ]] ||
    fail "benchmark-index left an earlier handoff behind after a run that failed during setup"

SEARCH_LOG="$WORKDIR/search-environment.log"
CBM_CACHE_DIR="$CALLER_CACHE" \
CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
CBM_BENCH_ENV_PROBE="$SEARCH_LOG" \
    "$ROOT/scripts/benchmark-search-graph.sh" "$ENV_PROBE" "$REPO" \
    > "$WORKDIR/search.out" 2>&1 || true
assert_isolated "benchmark-search-graph" "$SEARCH_LOG"

# A refused index must name its cause. The fixture writes one line to stderr and
# exits non-zero; discarding it leaves "did not report a project" as the only
# thing an operator sees.
grep -q -- '--- index/parse stderr ---' "$WORKDIR/search.out" ||
    fail "benchmark-search-graph hid the index stderr behind its own message"
grep -q 'probe: index refused' "$WORKDIR/search.out" ||
    fail "benchmark-search-graph did not surface the cause of the index failure"

# A private daemon that does not start fails either harness, and the product's
# own explanation has to reach the output: "did not start" alone leaves the
# operator with the symptom only.
for harness in benchmark-index benchmark-search-graph; do
    if [[ "$harness" == benchmark-index ]]; then
        harness_args=("$ENV_PROBE" start-refused "$REPO" "$WORKDIR/results")
    else
        harness_args=("$ENV_PROBE" "$REPO")
    fi
    start_rc=0
    CBM_CACHE_DIR="$CALLER_CACHE" \
    CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
    CBM_BENCH_ENV_PROBE="$WORKDIR/$harness-start-refused-environment.log" \
    CBM_BENCH_PROBE_START_REFUSED=1 \
        "$ROOT/scripts/$harness.sh" "${harness_args[@]}" \
        > "$WORKDIR/$harness-start-refused.out" 2>&1 || start_rc=$?
    [[ "$start_rc" -ne 0 ]] || fail "$harness exited 0 although its private daemon did not start"
    assert_isolated "$harness (daemon start refused)" "$WORKDIR/$harness-start-refused-environment.log"
    grep -q 'probe: daemon start refused' "$WORKDIR/$harness-start-refused.out" ||
        fail "$harness did not surface why its private daemon did not start"
done

# The request carrying the repository path has to be built as JSON. A path may
# legitimately contain a quote or a backslash — hand-built JSON turns that into
# a payload the server cannot parse, or one that means something else. NTFS
# rejects both characters in a path component, so this case is POSIX-only.
case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN*) ;;
*)
    QUIRKY_REPO="$WORKDIR/re\"po\\dir"
    mkdir -p "$QUIRKY_REPO"
    echo 'def bench(): return 1' > "$QUIRKY_REPO/bench.py"
    QUIRKY_RESOLVED=$(cd "$QUIRKY_REPO" && pwd -P)
    REQUEST_LOG="$WORKDIR/requests.log"
    CBM_CACHE_DIR="$CALLER_CACHE" \
    CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
    CBM_BENCH_ENV_PROBE="$WORKDIR/quirky-environment.log" \
    CBM_BENCH_REQUEST_LOG="$REQUEST_LOG" \
        "$ROOT/scripts/benchmark-search-graph.sh" "$ENV_PROBE" "$QUIRKY_REPO" \
        > "$WORKDIR/quirky.out" 2>&1 || true
    python3 - "$REQUEST_LOG" "$QUIRKY_RESOLVED" <<'PY' || fail "benchmark-search-graph built an index request that is not valid JSON for a quoted path"
import json
import sys

request_log, expected = sys.argv[1], sys.argv[2]
try:
    lines = [line for line in open(request_log).read().splitlines() if line.strip()]
except OSError:
    sys.exit("the search benchmark sent no index request")
if not lines:
    sys.exit("the search benchmark sent no index request")
payload = json.loads(lines[0])
if payload.get("repo_path") != expected:
    sys.exit(f"repo_path is {payload.get('repo_path')!r}, expected {expected!r}")
PY
    ;;
esac

GRAPH_LOG="$WORKDIR/graph-requests.log"
GRAPH_ENV_LOG="$WORKDIR/graph-environment.log"
CBM_CACHE_DIR="$CALLER_CACHE" \
CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
CBM_BENCH_ENV_PROBE="$GRAPH_ENV_LOG" \
CBM_BENCH_GRAPH_LOG="$GRAPH_LOG" \
CBM_BENCH_PROBE_PROJECT_JSON='{"project":"repo \"notes\" \\ draft"}' \
    "$ROOT/scripts/benchmark-search-graph.sh" "$ENV_PROBE" "$REPO" \
    > "$WORKDIR/graph.out" 2>&1 || fail "benchmark-search-graph rejected a valid project name"
assert_isolated "benchmark-search-graph (JSON project)" "$GRAPH_ENV_LOG"
[[ $(grep -c '(total=0)' "$WORKDIR/graph.out") -eq 8 ]] ||
    fail "graph benchmark did not report the result counts from tree responses"
python3 - "$GRAPH_LOG" <<'PY' || fail "graph benchmark changed the project name in its requests"
import json
import sys

with open(sys.argv[1], encoding='utf-8') as requests:
    calls = [json.loads(line)['params'] for line in requests]
assert len(calls) == 8, calls
assert all(call['name'] == 'search_graph' for call in calls), calls
assert all(call['arguments']['project'] == 'repo "notes" \\ draft' for call in calls), calls
PY

for failure in process rpc tool response; do
    graph_output="$WORKDIR/graph-$failure.out"
    if CBM_BENCH_ENV_PROBE="$WORKDIR/graph-$failure-environment.log" \
        CBM_BENCH_GRAPH_LOG="$WORKDIR/graph-$failure-requests.log" \
        CBM_BENCH_PROBE_PROJECT_JSON='{"project":"probe"}' \
        CBM_BENCH_GRAPH_FAILURE="$failure" \
        "$ROOT/scripts/benchmark-search-graph.sh" "$ENV_PROBE" "$REPO" \
        > "$graph_output" 2>&1; then
        fail "graph benchmark accepted a $failure failure"
    fi
    grep -q 'Benchmark query name_pattern=' "$graph_output" ||
        fail "graph benchmark did not name the failed $failure query"
    if grep -q '(total=' "$graph_output"; then
        fail "graph benchmark reported a timing for the failed $failure query"
    fi
done
grep -q 'probe: graph process failed' "$WORKDIR/graph-process.out" ||
    fail "graph benchmark lost the failed process stderr"

echo "PASS: benchmark harnesses isolate their daemon runtime and cache from the caller"
