#!/usr/bin/env bash
set -euo pipefail

# Runtime-isolation contract for the memlab harness (#1696, follow-up to #1691).
#
# scripts/memlab.sh starts the product over stdio to attribute retained memory
# and then removes its work directory. It used to give the run a private
# CBM_CACHE_DIR only, but only CBM_RUNTIME_DIR moves the daemon rendezvous
# (docs/CONFIGURATION.md), so the profiled process joined the operator's
# account daemon — refused with a cache-root conflict when one was live, or
# left as the account daemon with its cache deleted underneath it otherwise.
#
# memlab launches the product through its Python driver, and the driver hands
# the product the environment it inherited (memlab-drive.py passes no env= to
# Popen). Recording the environment at the driver boundary therefore observes
# exactly what the product receives, on every host — including Windows, whose
# native Python cannot exec a shell fixture — so a python3 shim stands in for
# the driver and no product process is started at all.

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

if grep -q 'env=' "$ROOT/scripts/memlab-drive.py"; then
    fail "memlab-drive.py no longer passes the harness environment through unchanged"
fi

SHIM_DIR="$WORKDIR/bin"
mkdir -p "$SHIM_DIR"
cat > "$SHIM_DIR/python3" <<'EOF'
#!/usr/bin/env bash
printf '%s\t%s\n' "${CBM_CACHE_DIR-}" "${CBM_RUNTIME_DIR-}" >> "$CBM_MEMLAB_ENV_PROBE"
echo "served=0 failed=0"
exit 1
EOF
DUMMY_BINARY="$WORKDIR/dummy-binary"
# Select the native-Windows staging path when running under MSYS.
if command -v cygpath >/dev/null 2>&1 && ! command -v winepath >/dev/null 2>&1; then
    DUMMY_BINARY+=".exe"
fi
printf '#!/usr/bin/env bash\nexit 0\n' > "$DUMMY_BINARY"
chmod +x "$SHIM_DIR/python3" "$DUMMY_BINARY"

CALLER_CACHE="$WORKDIR/caller-cache"
CALLER_RUNTIME="$WORKDIR/caller-runtime"
ENV_LOG="$WORKDIR/environment.log"
mkdir -p "$CALLER_CACHE" "$CALLER_RUNTIME" "$WORKDIR/cwd"

# memlab writes its profile and log into $PWD, hence the cwd change. It is
# tracked without an executable bit, so run it through bash.
(
    cd "$WORKDIR/cwd"
    PATH="$SHIM_DIR:$PATH" \
    CBM_CACHE_DIR="$CALLER_CACHE" \
    CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
    CBM_MEMLAB_ENV_PROBE="$ENV_LOG" \
        bash "$ROOT/scripts/memlab.sh" "$DUMMY_BINARY" 1 probe > "$WORKDIR/memlab.out" 2>&1 || true
)

[[ -s "$ENV_LOG" ]] || fail "memlab did not reach its driver"

CALLER_CACHE_NORMALIZED=$(normalize_path "$CALLER_CACHE")
CALLER_RUNTIME_NORMALIZED=$(normalize_path "$CALLER_RUNTIME")
private_root=""
while IFS=$'\t' read -r child_cache_raw child_runtime_raw; do
    child_cache=$(normalize_path "$child_cache_raw")
    child_runtime=$(normalize_path "$child_runtime_raw")
    if [[ -z "$child_runtime" || "$child_runtime" == "$CALLER_RUNTIME_NORMALIZED" ]]; then
        fail "memlab exposed the caller CBM_RUNTIME_DIR to the product"
    fi
    if [[ -z "$child_cache" || "$child_cache" == "$CALLER_CACHE_NORMALIZED" ]]; then
        fail "memlab exposed the caller CBM_CACHE_DIR to the product"
    fi
    if [[ "${child_runtime%/*}" != "${child_cache%/*}" ||
          "${child_runtime##*/}" != "runtime" || "${child_cache##*/}" != "cache" ]]; then
        fail "memlab runtime/cache were not isolated beneath one private root"
    fi
    private_root="${child_runtime%/*}"
done < "$ENV_LOG"

[[ ! -e "$private_root" ]] || fail "memlab left its private root behind: $private_root"

echo "PASS: memlab harness isolates its daemon runtime and cache from the caller"

# The memory-waste profiler also starts a product process. Its reports
# directory can be reused, so the profiler must leave existing cache data
# there alone and clean only its own temporary state.
WASTE_PROBE="$WORKDIR/memwaste-probe"
if command -v cygpath >/dev/null 2>&1 && ! command -v winepath >/dev/null 2>&1; then
    WASTE_PROBE+=".exe"
fi
cat > "$WASTE_PROBE" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == cli ]]; then
    printf '%s\t%s\n' "$CBM_CACHE_DIR" "$CBM_RUNTIME_DIR" >> "$WASTE_PROBE_LOG"
    touch "$CBM_RUNTIME_DIR/probe-endpoint"
    exit 42
fi
if [[ "$1 $2" == 'daemon status' ]]; then
    if [[ "$WASTE_PROBE_STATE" == muted ]]; then
        echo 'daemon: not responding (endpoint held by pid 123)'
    else
        echo 'daemon: not running'
    fi
    exit 1
fi
exit 2
EOF
chmod +x "$WASTE_PROBE"
WASTE_OUT="$WORKDIR/memwaste-output"
mkdir -p "$WASTE_OUT/cache"
touch "$WASTE_OUT/cache/caller-data"

for state in muted stopped; do
    rc=0
    CBM_MEMWASTE_KEEP=0 CBM_RUNTIME_DIR="$CALLER_RUNTIME" CBM_CACHE_DIR="$CALLER_CACHE" \
    WASTE_PROBE_LOG="$WORKDIR/waste-$state.log" WASTE_PROBE_STATE="$state" \
        bash "$ROOT/scripts/memwaste.sh" "$WORKDIR" --binary "$WASTE_PROBE" --out "$WASTE_OUT" \
        > "$WORKDIR/waste-$state.out" 2>&1 || rc=$?
    [[ "$rc" -eq 1 && -s "$WORKDIR/waste-$state.log" ]] ||
        fail "memwaste did not report the fixture index failure"
    [[ -f "$WASTE_OUT/cache/caller-data" ]] || fail "memwaste removed existing output cache data"
    IFS=$'\t' read -r cache runtime < "$WORKDIR/waste-$state.log"
    cache=$(normalize_path "$cache")
    runtime=$(normalize_path "$runtime")
    [[ "$runtime" != "$CALLER_RUNTIME_NORMALIZED" && "$cache" != "$CALLER_CACHE_NORMALIZED" ]] ||
        fail "memwaste handed caller state to the product"
    if [[ "$state" == muted ]]; then
        [[ -d "$cache" && -d "$runtime" ]] ||
            fail "memwaste discarded state without confirming daemon shutdown"
        private_root=$(cd "$runtime/.." && pwd -P)
        case "${private_root##*/}" in
            cbmrt.?*|cbmrt-?*) ;;
            *) fail "unexpected memwaste fixture root: $private_root" ;;
        esac
        [[ "$runtime" == "$private_root/runtime" && "$cache" == "$private_root/cache" &&
           -f "$runtime/probe-endpoint" ]] || fail "unexpected memwaste fixture paths"
        rm -rf -- "$private_root"
    elif [[ -e "$cache" || -e "$runtime" ]]; then
        fail "memwaste left private state after confirmed shutdown"
    fi
done
echo "PASS: memwaste preserves caller data and confirms shutdown before private cleanup"
