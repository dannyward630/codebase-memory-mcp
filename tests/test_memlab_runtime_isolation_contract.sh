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
printf '%s\n' "$2" > "$CBM_MEMLAB_ENV_PROBE.binary"
echo "served=0 failed=0"
exit 7
EOF
DUMMY_BINARY="$WORKDIR/dummy-binary"
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) DUMMY_BINARY+=".exe" ;;
esac
printf '#!/usr/bin/env bash\nexit 0\n' > "$DUMMY_BINARY"
chmod +x "$SHIM_DIR/python3" "$DUMMY_BINARY"

CALLER_CACHE="$WORKDIR/caller-cache"
CALLER_RUNTIME="$WORKDIR/caller-runtime"
ENV_LOG="$WORKDIR/environment.log"
mkdir -p "$CALLER_CACHE" "$CALLER_RUNTIME" "$WORKDIR/cwd"

# The driver can be called directly. It must refuse inherited account paths
# before opening even its diagnostic output, independently of the shell shim.
if CBM_CACHE_DIR="$CALLER_CACHE" CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
    python3 "$ROOT/scripts/memlab-drive.py" "$DUMMY_BINARY" "$WORKDIR" 0 \
        --stderr "$WORKDIR/direct.stderr" > "$WORKDIR/direct.out" 2>&1; then
    fail "memlab driver accepted the caller runtime"
fi
grep -q 'run this driver through scripts/memlab.sh' "$WORKDIR/direct.out" ||
    fail "memlab driver did not report the missing private runtime"
[[ ! -e "$WORKDIR/direct.stderr" ]] ||
    fail "memlab driver passed runtime validation and attempted to start its binary"

# memlab writes its profile and log into $PWD, hence the cwd change. It is
# tracked without an executable bit, so run it through bash.
for label in 'nested/profile' 'nested\profile' 'profile:notes' $'profile\nnotes'; do
    memlab_rc=0
    (
        cd "$WORKDIR/cwd"
        PATH="$SHIM_DIR:$PATH" CBM_MEMLAB_ENV_PROBE="$ENV_LOG" \
            bash "$ROOT/scripts/memlab.sh" "$DUMMY_BINARY" 1 "$label" > "$WORKDIR/label.out" 2>&1
    ) || memlab_rc=$?
    [[ "$memlab_rc" -eq 2 ]] || fail "memlab accepted an invalid output label"
    grep -q 'label must be a single portable filename component' "$WORKDIR/label.out" ||
        fail "memlab did not diagnose the invalid output label"
done
[[ ! -e "$ENV_LOG" ]] || fail "memlab reached its driver with an invalid output label"

memlab_rc=0
(
    cd "$WORKDIR/cwd"
    PATH="$SHIM_DIR:$PATH" \
    CBM_CACHE_DIR="$CALLER_CACHE" \
    CBM_RUNTIME_DIR="$CALLER_RUNTIME" \
    CBM_MEMLAB_ENV_PROBE="$ENV_LOG" \
        bash "$ROOT/scripts/memlab.sh" "$DUMMY_BINARY" 1 'probe notes' > "$WORKDIR/memlab.out" 2>&1
) || memlab_rc=$?
[[ "$memlab_rc" -eq 7 ]] || fail "memlab did not propagate the driver's exit status"
[[ -f "$WORKDIR/cwd/memlab-probe notes.log" ]] || fail "memlab did not write a log for a label with spaces"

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

case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
        binary_path=$(normalize_path "$(cat "$ENV_LOG.binary")")
        [[ "$binary_path" == "$private_root/memlab/codebase-memory-mcp.exe" ]] ||
            fail "Windows memlab used a binary outside the protected runtime root"
        ;;
esac
[[ ! -e "$private_root" ]] || fail "memlab left its private root behind: $private_root"

# Drive only simple child processes to check request and shutdown behavior.
python3 - "$ROOT/scripts/memlab-drive.py" <<'PY'
import contextlib
import io
import runpy
import subprocess
import sys
from unittest.mock import patch

main = runpy.run_path(sys.argv[1])["main"]
popen = subprocess.Popen
replying = '''
import json
import sys
for line in sys.stdin:
    request = json.loads(line)
    print(json.dumps({"id": request["id"], "result": {}}), flush=True)
'''
waiting = "import sys, time; sys.stdin.readline(); time.sleep(30)"


def exercise(source, timeout):
    processes = []

    def launch(_, **kwargs):
        process = popen([sys.executable, "-u", "-c", source], **kwargs)
        processes.append(process)
        return process

    output = io.StringIO()
    errors = io.StringIO()
    try:
        with patch.object(subprocess, "Popen", launch), \
             patch.object(sys, "argv", ["memlab-drive.py", "fixture", ".", "2", "--skip-index"]), \
             patch.dict(main.__globals__, {"REQUEST_TIMEOUT_SECONDS": timeout, "has_private_runtime": lambda: True}), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
            status = main()
        assert len(processes) == 1 and processes[0].returncode is not None
        return status, output.getvalue(), errors.getvalue()
    finally:
        for process in processes:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)


status, output, errors = exercise(replying, 10)
assert status == 0 and "served=2 failed=0" in output, (status, output, errors)
status, output, errors = exercise(waiting, 0.1)
assert status == 1 and "timed out waiting for initialize" in errors, (status, output, errors)
print("PASS: profiling requests are bounded and the child is reaped")
PY

echo "PASS: memlab harness isolates its daemon runtime and cache from the caller"
