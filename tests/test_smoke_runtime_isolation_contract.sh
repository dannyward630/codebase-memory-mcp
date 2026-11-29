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
printf '%s\t%s\n' "${CBM_CACHE_DIR-}" "${CBM_RUNTIME_DIR-}" >> "$CBM_SMOKE_ENV_PROBE"
case "${1-}" in
    --version) echo "v0.0.0-probe"; exit 0 ;;
    daemon) [[ "${2-}" != status ]] && exit 0; echo "daemon: not running"; exit 1 ;;
esac
echo '{}'
exit 0
EOF
chmod +x "$ENV_PROBE"

CALLER_CACHE="$WORKDIR/caller-cache"
CALLER_RUNTIME="$WORKDIR/caller-runtime"
ENV_LOG="$WORKDIR/environment.log"
mkdir -p "$CALLER_CACHE" "$CALLER_RUNTIME"

SANDBOX="$WORKDIR/cbm-smoke-server-fixture"
mkdir -p "$SANDBOX"/{home,xdg-config,appdata,localappdata,temp}
PROFILE="$SANDBOX"
SMOKE_SCRATCH="$SANDBOX/temp"
if command -v cygpath >/dev/null 2>&1; then
    PROFILE=$(cygpath -m "$SANDBOX")
    SMOKE_SCRATCH="$SANDBOX"
fi
SMOKE_ENV=(
    "HOME=$PROFILE/home"
    "USERPROFILE=$PROFILE/home"
    "XDG_CONFIG_HOME=$PROFILE/xdg-config"
    "APPDATA=$PROFILE/appdata"
    "LOCALAPPDATA=$PROFILE/localappdata"
    "TMPDIR=$SANDBOX/temp"
    "TMP=$PROFILE/temp"
    "TEMP=$PROFILE/temp"
    "SMOKE_TEMP_ROOT=$SMOKE_SCRATCH"
)

check_profile_refused() {
    local label="$1" status=0
    shift
    : > "$ENV_LOG"
    env -u SMOKE_PROFILE_ROOT "${SMOKE_ENV[@]}" "CBM_SMOKE_ENV_PROBE=$ENV_LOG" "$@" \
        "$ROOT/scripts/smoke-test.sh" "$ENV_PROBE" --agent-config-only \
        > "$WORKDIR/refused.out" 2>&1 || status=$?
    [[ ! -s "$ENV_LOG" ]] || fail "$label launched the product"
    [[ "$status" == 2 ]] || fail "$label returned $status instead of rejecting the setup"
    grep -qF 'disposable smoke profile' "$WORKDIR/refused.out" ||
        fail "$label did not explain why the profile was refused"
}
check_profile_refused "missing wrapper profile"
check_profile_refused "external agent profile" "SMOKE_PROFILE_ROOT=$SANDBOX" "APPDATA=$WORKDIR"
check_profile_refused "external smoke scratch" "SMOKE_PROFILE_ROOT=$SANDBOX" "SMOKE_TEMP_ROOT=$WORKDIR"
if ! command -v cygpath >/dev/null 2>&1; then
    ln -s "$WORKDIR" "$SANDBOX/linked-profile"
    check_profile_refused "linked agent profile outside the wrapper root" \
        "SMOKE_PROFILE_ROOT=$SANDBOX" "APPDATA=$SANDBOX/linked-profile"
fi

# The fixture answers nothing beyond --version, so the smoke fails early; only
# the environment it handed to the product is under test here.
env "${SMOKE_ENV[@]}" "SMOKE_PROFILE_ROOT=$SANDBOX" "CBM_CACHE_DIR=$CALLER_CACHE" \
    "CBM_RUNTIME_DIR=$CALLER_RUNTIME" "CBM_SMOKE_ENV_PROBE=$ENV_LOG" \
    "$ROOT/scripts/smoke-test.sh" "$ENV_PROBE" > "$WORKDIR/smoke.out" 2>&1 || true

[[ -s "$ENV_LOG" ]] || fail "smoke-test did not execute the environment-probe fixture"

CALLER_CACHE_NORMALIZED=$(normalize_path "$CALLER_CACHE")
CALLER_RUNTIME_NORMALIZED=$(normalize_path "$CALLER_RUNTIME")
private_root=""
while IFS=$'\t' read -r child_cache_raw child_runtime_raw; do
    child_cache=$(normalize_path "$child_cache_raw")
    child_runtime=$(normalize_path "$child_runtime_raw")
    if [[ -z "$child_runtime" || "$child_runtime" == "$CALLER_RUNTIME_NORMALIZED" ]]; then
        fail "smoke-test exposed the caller CBM_RUNTIME_DIR to a product process"
    fi
    if [[ -z "$child_cache" || "$child_cache" == "$CALLER_CACHE_NORMALIZED" ]]; then
        fail "smoke-test exposed the caller CBM_CACHE_DIR to a product process"
    fi
    if [[ "${child_runtime%/*}" != "${child_cache%/*}" ||
          "${child_runtime##*/}" != "runtime" || "${child_cache##*/}" != "cache" ]]; then
        fail "smoke runtime/cache were not isolated beneath one private root"
    fi
    if [[ -n "$private_root" && "$private_root" != "${child_runtime%/*}" ]]; then
        fail "smoke-test switched private roots mid-run"
    fi
    private_root="${child_runtime%/*}"
done < "$ENV_LOG"

[[ ! -e "$private_root" ]] || fail "smoke-test left its private root behind: $private_root"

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

# Exercise the retirement step with a stand-in for the product. The smoke
# harness exits early with the environment probe above, before reaching it.
retire_probe="$WORKDIR/retire-probe"
cat > "$retire_probe" <<'EOF'
#!/usr/bin/env bash
case "$2" in
    status)
        if [[ "$PROBE_INITIAL_STATUS" == stopped ]]; then
            echo 'daemon: not running'
            exit 1
        fi
        if [[ -e "$PROBE_STOP_REQUESTED" || "$PROBE_INITIAL_STATUS" == muted ]]; then
            echo 'daemon: not responding (endpoint held by pid 123)'
            exit 1
        fi
        echo 'daemon: running'
        ;;
    stop) touch "$PROBE_STOP_REQUESTED" ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$retire_probe"

for initial_status in stopped active muted; do
    retire_rc=0
    BINARY="$retire_probe" smoke="$smoke" ROOT="$ROOT" PROBE_INITIAL_STATUS="$initial_status" \
        PROBE_STOP_REQUESTED="$WORKDIR/$initial_status-stop-requested" \
        bash -c '
            set -euo pipefail
            source "$ROOT/scripts/test-runtime.sh"
            sleep() { :; }
            source <(sed -n "/^retire_account_daemon() {$/,/^}$/p" "$smoke")
            retire_account_daemon probe
        ' > "$WORKDIR/retire-$initial_status.out" 2>&1 || retire_rc=$?
    if [[ "$initial_status" == stopped ]]; then
        [[ "$retire_rc" -eq 0 ]] || fail "smoke rejected a confirmed stopped daemon"
        continue
    fi
    [[ "$retire_rc" -ne 0 ]] || fail "smoke accepted unconfirmed retirement from $initial_status"
    grep -q 'account daemon shutdown could not be confirmed' "$WORKDIR/retire-$initial_status.out" ||
        fail "smoke did not explain the unconfirmed shutdown from $initial_status"
done
[[ -e "$WORKDIR/active-stop-requested" ]] || fail "smoke did not stop its active daemon"
[[ ! -e "$WORKDIR/stopped-stop-requested" ]] || fail "smoke attempted to stop a stopped daemon"
[[ ! -e "$WORKDIR/muted-stop-requested" ]] || fail "smoke attempted to stop an unverifiable daemon"

echo "PASS: smoke harness isolates its daemon runtime and cache from the caller"
