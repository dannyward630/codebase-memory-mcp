#!/usr/bin/env bash
set -euo pipefail

# Runtime-isolation contract for the smoke harness (#1696, follow-up to #1691).
#
# scripts/smoke-test.sh is the process that actually starts the product during
# a smoke run, and it retires "the account daemon" seven times through
# `daemon stop`. Its wrappers sandbox HOME/XDG/TMPDIR and CBM_CACHE_DIR, but
# only CBM_RUNTIME_DIR moves the daemon rendezvous (docs/CONFIGURATION.md), so
# without a private runtime every one of those stops lands on the operator's
# live daemon. Drive the harness with an environment-probe fixture and require
# that no product process ever receives the caller's runtime or cache.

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
printf '%s\t%s\t%s %s\n' "${CBM_CACHE_DIR-}" "${CBM_RUNTIME_DIR-}" "${1-}" "${2-}" \
    >> "$CBM_SMOKE_ENV_PROBE"
case "${1-}" in
    --version) echo "v0.0.0-probe"; exit 0 ;;
    daemon)
        if [[ "${2-}" == status ]]; then
            echo "daemon: not running"
            exit 1
        fi
        exit 0
        ;;
    cli) touch "$CBM_RUNTIME_DIR/probe-marker" || exit 1 ;;
esac
if [[ $# -eq 0 ]]; then
    while IFS= read -r line; do
        printf '{}\n'
    done
    exit 0
fi
echo '{}'
exit 0
EOF
chmod +x "$ENV_PROBE"

CALLER_CACHE="$WORKDIR/caller-cache"
CALLER_RUNTIME="$WORKDIR/caller-runtime"
ENV_LOG="$WORKDIR/environment.log"
mkdir -p "$CALLER_CACHE" "$CALLER_RUNTIME"

CALLER_CACHE_NORMALIZED=$(normalize_path "$CALLER_CACHE")
CALLER_RUNTIME_NORMALIZED=$(normalize_path "$CALLER_RUNTIME")

check_runtime_isolation() {
    local harness="$1" private_root="" child_cache_raw child_runtime_raw child_cache child_runtime
    local invocation saw_cli=0 saw_status=0
    : > "$ENV_LOG"
    # The probe cannot pass the product checks. The environment of every
    # invocation and the private root's retirement are under test here.
    CBM_CACHE_DIR="$CALLER_CACHE" \
    CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
    CBM_SMOKE_ENV_PROBE="$ENV_LOG" \
        "$ROOT/scripts/$harness.sh" "$ENV_PROBE" > "$WORKDIR/$harness.out" 2>&1 || true

    if [[ ! -s "$ENV_LOG" ]]; then
        cat "$WORKDIR/$harness.out" >&2
        fail "$harness did not execute the environment-probe fixture"
    fi
    while IFS=$'\t' read -r child_cache_raw child_runtime_raw invocation; do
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
        [[ "$invocation" != cli\ * ]] || saw_cli=1
        [[ "$invocation" != "daemon status" ]] || saw_status=1
    done < "$ENV_LOG"

    if [[ "$harness" == smoke-invariants ]] && (( ! saw_cli || ! saw_status )); then
        fail "$harness did not exercise a CLI call followed by private daemon cleanup"
    fi
    [[ ! -e "$private_root" ]] || fail "$harness left its private root behind: $private_root"
}

check_runtime_isolation smoke-test
check_runtime_isolation smoke-invariants

# The run above exits through the fixture trap, so it cannot show what happens
# to the private root when the harness dies before that trap exists — the
# fixture mktemp and its cygpath conversion are in that window, and under
# `set -e` either can end the run. Reproducing that failure would mean scanning
# the shared /tmp parent for orphaned roots, which races every other harness
# test in the same suite, so pin the ordering instead: the cleanup trap is
# armed between the init call and the first fixture work.
smoke="$ROOT/scripts/smoke-test.sh"
smoke_line_of() {
    # A missing pattern is the failure this check reports, not a reason to end
    # the test silently under `set -e`.
    grep -n "$1" "$smoke" | head -1 | cut -d: -f1 || true
}
init_line=$(smoke_line_of '^cbm_test_runtime_init$')
early_trap_line=$(smoke_line_of "^trap 'cbm_test_runtime_cleanup \"\$BINARY\"' EXIT\$")
fixture_line=$(smoke_line_of '^TMPDIR=\$(smoke_mktemp_dir)$')
if [[ -z "$init_line" || -z "$early_trap_line" || -z "$fixture_line" ]] ||
    ((early_trap_line < init_line || early_trap_line > fixture_line)); then
    fail "smoke-test must arm the runtime cleanup trap between cbm_test_runtime_init and its first fixture"
fi

echo "PASS: smoke harnesses isolate their daemon runtime and cache from the caller"
