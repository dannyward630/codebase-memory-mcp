#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
mkdir "$WORK/bin" "$WORK/caller" "$WORK/scratch"
export CBM_WRAPPER_PROBE_LOG="$WORK/invocations"

cat > "$WORK/bin/tool-probe" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
tool=${0##*/}
step=${1-}
case "$tool" in
    python | python3)
        if [[ "$step" == -I ]]; then shift; step=${1-}; fi
        if [[ "$step" == -m ]]; then step=${2-}; fi
        ;;
esac
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$tool" "$step" "$HOME" "${CBM_RUNTIME_DIR-}" "${PIP_TARGET-unset}" "${PIP_CONFIG_FILE-unset}" \
    "${PIP_CACHE_DIR-unset}" "$*" \
    >> "$CBM_WRAPPER_PROBE_LOG"
case "$tool:$step" in
    npm:pack) echo probe.tgz ;;
    npm:root) echo "$HOME/modules" ;;
    python*:venv)
        mkdir -p "$3/bin"
        cp "$0" "$3/bin/python"
        ;;
    python*:-c)
        if [[ "${2-}" == *os.devnull* ]]; then echo /dev/null
        else echo 'codebase-memory-mcp 0.0.0-probe'; fi
        ;;
    python*:*smoke-wrapper-run.py) echo 'codebase-memory-mcp 0.0.0-probe' ;;
    node:*) echo 'codebase-memory-mcp 0.0.0-probe' ;;
esac
EOF
chmod +x "$WORK/bin/tool-probe"
for tool in npm node python3 go; do
    cp "$WORK/bin/tool-probe" "$WORK/bin/$tool"
done

CBM_RUNTIME_DIR="$WORK/caller/runtime" CBM_CACHE_DIR="$WORK/caller/cache" \
  HOME="$WORK/caller" PIP_TARGET="$WORK/caller/site" PIP_CONFIG_FILE="$WORK/caller/pip.conf" \
  PIP_CACHE_DIR="$WORK/caller/pip-cache" \
  TMPDIR="$WORK/scratch" PATH="$WORK/bin:$PATH" SMOKE_REQUIRE_WRAPPERS=1 \
    "$ROOT/scripts/smoke-wrappers.sh" http://127.0.0.1:1 > "$WORK/output" 2>&1 ||
    { cat "$WORK/output"; exit 1; }

for command in npm:pack npm:install npm:root node:run python3:venv python:pip python:-c go:build python3:go; do
    case "$command" in
        node:run) pattern='^node[[:space:]]' ;;
        python3:go) pattern='^python3[[:space:]].*smoke-wrapper-run\.py' ;;
        *) pattern="^${command%:*}[[:space:]]${command#*:}[[:space:]]" ;;
    esac
    grep -qE "$pattern" "$CBM_WRAPPER_PROBE_LOG" || { echo "FAIL: missing $command probe"; exit 1; }
done

while IFS=$'\t' read -r tool step home runtime pip_target pip_config pip_cache args; do
    if [[ "$home" != "$WORK/scratch/cbm-smoke-wrappers."*/home || "$runtime" != "${home%/*}/runtime" ]]; then
        echo "FAIL: $tool $step used the caller's profile or runtime"
        exit 1
    fi
    if [[ "$tool:$step" == npm:* && "$args" != *"--cache ${home%/*}/cache/npm"* ]]; then
        echo "FAIL: npm $step did not select its private cache"
        exit 1
    fi
    if [[ "$tool:$step" == python:pip ]] &&
       [[ "$pip_target" != unset || "$pip_config" != /dev/null || "$pip_cache" != "${home%/*}/cache/pip" ||
          "$args" != *"${home%/*}/source"* ]]; then
        echo "FAIL: pip used caller configuration, target, or the original checkout"
        exit 1
    fi
    [[ ! -e "${home%/*}" ]] || { echo "FAIL: wrapper fixture was not removed"; exit 1; }
done < "$CBM_WRAPPER_PROBE_LOG"

echo "PASS: every package wrapper step uses its own disposable profile"
