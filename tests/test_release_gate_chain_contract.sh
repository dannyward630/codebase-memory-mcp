#!/usr/bin/env bash
# Contract: making a release phase optional must not silently make the phases
# AFTER it optional too, and a draft must require smoke to have actually run.
#
# This exists because it nearly shipped untested binaries. `skip_tests: true`
# skipped `test`, and GitHub propagates "skipped" TRANSITIVELY down the needs
# graph: `build` overrode the condition and ran, but `smoke` and `soak` had no
# override and were skipped. Nothing failed. Nothing said so. `release-draft`
# then ran anyway, because `!cancelled() && !failure()` is fail-OPEN — a skipped
# job is neither cancelled nor failed — so the pipeline was one gate away from
# publishing artifacts nobody had smoke-tested or soaked.
#
# Two properties are pinned:
#   1. every job downstream of an optional phase carries the
#      `!cancelled() && !failure()` override, so it runs when an ancestor was
#      deliberately skipped;
#   2. release-draft requires both smoke and soak to succeed explicitly, so a
#      skipped runtime gate BLOCKS the draft instead of sailing past it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WF="$ROOT/.github/workflows/release.yml"
BUILD_WF="$ROOT/.github/workflows/_build.yml"
DRY_WF="$ROOT/.github/workflows/dry-run.yml"
SOAK_WF="$ROOT/.github/workflows/_soak.yml"
[ -f "$WF" ] || { echo "FAIL: $WF not found" >&2; exit 2; }
[ -f "$BUILD_WF" ] || { echo "FAIL: $BUILD_WF not found" >&2; exit 2; }
[ -f "$DRY_WF" ] || { echo "FAIL: $DRY_WF not found" >&2; exit 2; }
[ -f "$SOAK_WF" ] || { echo "FAIL: $SOAK_WF not found" >&2; exit 2; }

python3 - "$WF" "$BUILD_WF" "$DRY_WF" "$SOAK_WF" <<'PY'
import pathlib
import re
import sys

text = pathlib.Path(sys.argv[1]).read_text()
build_text = pathlib.Path(sys.argv[2]).read_text()
dry_text = pathlib.Path(sys.argv[3]).read_text()
soak_text = pathlib.Path(sys.argv[4]).read_text()

# Slice the file into top-level job blocks: two-space indented "name:".
blocks, current, name = {}, [], None
for line in text.splitlines():
    m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
    if m:
        if name:
            blocks[name] = "\n".join(current)
        name, current = m.group(1), []
        continue
    if name is not None:
        current.append(line)
if name:
    blocks[name] = "\n".join(current)

failures = []

def cond(job):
    """The job's `if:` expression, block scalars folded onto one line."""
    body = blocks.get(job, "")
    m = re.search(r"^    if:\s*(>-|>|\|-|\|)?\s*(.*?)(?=^    [a-z_-]+:|\Z)",
                  body, re.S | re.M)
    if not m:
        return ""
    return " ".join(m.group(2).split())

# 1. Gate conditions: tolerate ONLY the sanctioned skip, fail closed otherwise.
#    `test` is the optional phase (if: !inputs.skip_tests). The old contract
#    required the bare `!cancelled() && !failure()` idiom — but failure() does
#    NOT cover a needed job that was CANCELLED (e.g. a lint timeout), so that
#    idiom let a cancelled gate cascade test into 'skipped' and publish with
#    the whole test matrix silently gone (v0.10.7 incident, 2026-08-18).
#    Each gate must name the results it accepts explicitly.
GATE_REQUIREMENTS = {
    "build": [
        "!cancelled()",
        "needs.lint.result == 'success'",
        "needs.test.result == 'success'",
        "inputs.skip_tests && needs.test.result == 'skipped'",
    ],
    "smoke": ["!cancelled()", "needs.build.result == 'success'"],
    "soak": ["!cancelled()", "needs.build.result == 'success'"],
    "release-draft": ["!cancelled()", "!failure()"],
}
for job, required in GATE_REQUIREMENTS.items():
    if job not in blocks:
        failures.append(f"{job}: job missing from release.yml — update this contract")
        continue
    c = cond(job)
    for fragment in required:
        if fragment not in c:
            failures.append(
                f"{job}: `if:` must contain `{fragment}` (got: {c or '<none>'}).\n"
                f"      Explicit results only: failure() misses CANCELLED needed\n"
                f"      jobs, and a bare tolerate-skip idiom is fail-open.")

# 1b. The preflight input guard must exist and gate the whole chain: the tag is
#     inputs.version verbatim, and a bare (non-v-prefixed) version publishes a
#     release installers can never resolve — unrecoverable under immutability.
if "preflight" not in blocks:
    failures.append("preflight: job missing — the version-input guard must exist")
lint_needs = re.search(r"^    needs:\s*(.*)$", blocks.get("lint", ""), re.M)
if not lint_needs or "preflight" not in lint_needs.group(1):
    failures.append(
        "lint: must `needs: [preflight]` so a malformed version stops the\n"
        "      chain before any gate runs.")

# 2. The draft must require both runtime gates to have genuinely succeeded.
draft = cond("release-draft")
if "needs.smoke.result == 'success'" not in draft:
    failures.append(
        "release-draft: `if:` must require needs.smoke.result == 'success'.\n"
        "      `!cancelled() && !failure()` alone is fail-open: a SKIPPED smoke\n"
        "      passes it, and the draft gets cut from unsmoked binaries.")

if "needs.soak.result == 'success'" not in draft:
    failures.append(
        "release-draft: `if:` must require needs.soak.result == 'success'.\n"
        "      Every production release must soak the exact selected bytes; a\n"
        "      skipped soak must block the draft.")

soak_input = re.search(
    r"^      soak_level:\s*\n(?P<body>(?:^        .*\n?)*)", text, re.M)
if not soak_input or "none" in soak_input.group("body"):
    failures.append(
        "release: production soak_level must not expose a 'none' choice.\n"
        "      The explicit bypass belongs only to dry-run; selected release\n"
        "      bytes must always complete soak before drafting.")

# The MCP registry validates every package URL it is handed by FETCHING it, and
# a DRAFT release's assets are not publicly readable. publish-final is the job
# that un-drafts. Both jobs used to need only publish-registries, so they raced
# and the registry was told its own .mcpb URL was a 404 (v0.10.3). The registry
# must therefore run AFTER the release is public — while still never gating it.
def needs(job):
    """The job's `needs:` list as a single line."""
    m = re.search(r"^    needs:\s*(.*)$", blocks.get(job, ""), re.M)
    return m.group(1).strip() if m else ""

if "publish-mcp-registry" not in blocks:
    failures.append("publish-mcp-registry: job missing from release.yml — update this contract")
elif "publish-final" not in needs("publish-mcp-registry"):
    failures.append(
        "publish-mcp-registry: must `needs:` publish-final. The registry fetches\n"
        "      the .mcpb URLs it validates, and a draft release's assets 404 —\n"
        "      running it in parallel with the un-draft is a race it loses.")

# ...and the reverse must NEVER hold: a registry outage must not block shipping.
if "publish-final" in blocks and "publish-mcp-registry" in needs("publish-final"):
    failures.append(
        "publish-final: must NOT depend on publish-mcp-registry. The binary\n"
        "      release is the product and the registry entry is metadata; a\n"
        "      registry-preview outage must never hold up a release.")

# A draft's assets must be public before Go can advertise the wrapper version.
go_publish = blocks.get("publish-go", "")
if (needs("publish-go") != "[publish-final]"
        or "needs.publish-final.result == 'success'" not in cond("publish-go")):
    failures.append("publish-go: require the public release job to succeed before tagging")
if "pkg/go/" in blocks.get("release-draft", ""):
    failures.append("release-draft: must not publish the Go module tag")
if 'push origin "$GITHUB_SHA:refs/tags/pkg/go/$VERSION"' not in go_publish:
    failures.append("publish-go: push the nested module tag at the dispatched SHA without force")
if "ls-remote --refs" not in blocks.get("preflight", "") or "refs/tags/pkg/go/" not in blocks.get("preflight", ""):
    failures.append("preflight: check whether the Go module version already exists")

# 3. Candidate selection is part of the reusable build boundary. Native jobs
#    may upload only candidate pairs; the reusable workflow must not complete
#    until one candidate in each of the eight immutable target tuples has been
#    scanned, selected, and packaged under the historical binaries-* names.
def workflow_jobs(source):
    result, current, current_name = {}, [], None
    for line in source.splitlines():
        match = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if match:
            if current_name:
                result[current_name] = "\n".join(current)
            current_name, current = match.group(1), []
            continue
        if current_name is not None:
            current.append(line)
    if current_name:
        result[current_name] = "\n".join(current)
    return result

build_jobs = workflow_jobs(build_text)
select = build_jobs.get("select-package", "")
native_jobs = ["build-unix", "build-windows", "build-windows-arm64",
               "build-linux-portable"]

if not re.search(r"(?m)^      scan_candidates:\s*\n(?:        [^\n]*\n)*?        default:\s*true\s*$",
                 build_text):
    failures.append(
        "_build.yml: workflow_call must expose scan_candidates with default true;\n"
        "      an omitted input must fail toward scanning, never toward bypass.")

if not select:
    failures.append(
        "_build.yml: select-package job is missing. Candidate scanning, tuple-local\n"
        "      selection, and packaging must finish inside the reusable build.")
else:
    needs_match = re.search(r"^    needs:\s*\[([^]]+)\]", select, re.M)
    selected_needs = set()
    if needs_match:
        selected_needs = {part.strip() for part in needs_match.group(1).split(",")}
    missing = [job for job in native_jobs if job not in selected_needs]
    if missing:
        failures.append(
            "select-package: must need every native candidate producer; missing "
            + ", ".join(missing))

    timeout = re.search(r"^    timeout-minutes:\s*(\d+)\s*$", select, re.M)
    if not timeout or int(timeout.group(1)) < 300:
        failures.append(
            "select-package: timeout-minutes must be at least 300 so the bounded\n"
            "      four-hour VirusTotal poll can complete before job cleanup.")

    for token in ("--expect-targets 8", "--expect-candidates 24",
                  "VT_POLL_TIMEOUT_SECONDS: 14400",
                  "scripts/ci/select-release-candidates.py",
                  "scripts/ci/verify-release-selection.py",
                  'if ($i == "selected_sha256") sha_col = i',
                  '--expected-sha256 "$selected_sha"'):
        if token not in select:
            failures.append(f"select-package: missing required exact-set token: {token}")

    if "release-candidate-scan/objects/*" not in select:
        failures.append(
            "select-package: VirusTotal must scan only the staged 16 candidate\n"
            "      objects, not archives, sidecars, or unrelated artifacts.")
    if "--default-stripped" not in select or "unscanned-dry-run" not in select:
        failures.append(
            "select-package: the dry-run-only scan bypass must explicitly select\n"
            "      stripped candidates and record policy state unscanned-dry-run.")

    for artifact in (
        "binaries-linux-amd64",
        "binaries-linux-arm64",
        "binaries-linux-amd64-portable",
        "binaries-linux-arm64-portable",
        "binaries-darwin-amd64",
        "binaries-darwin-arm64",
        "binaries-windows-amd64",
        "binaries-windows-arm64",
        "release-selection-evidence",
    ):
        if f"name: {artifact}" not in select:
            failures.append(
                f"select-package: missing canonical output artifact {artifact}")

for job in native_jobs:
    body = build_jobs.get(job, "")
    if not body:
        failures.append(f"_build.yml: native producer job {job} is missing")
        continue
    if "release-candidates-" not in body:
        failures.append(f"{job}: must upload release-candidates-* pair artifact")
    if "name: binaries-" in body:
        failures.append(
            f"{job}: must not upload binaries-* before central VirusTotal selection")

# 4. Release cannot opt out of candidate scanning. Dry-run may do so only via
#    its explicit, visible skip_virustotal input; either way smoke and soak see
#    the reusable build only after selection/default-selection and packaging.
release_build = blocks.get("build", "")
if "scan_candidates: true" not in release_build or "secrets: inherit" not in release_build:
    failures.append(
        "release build: must pass scan_candidates: true and inherit the VT secret;\n"
        "      a release has no candidate-scan bypass.")

dry_jobs = workflow_jobs(dry_text)
dry_build = dry_jobs.get("build", "")
if "scan_candidates: ${{ !inputs.skip_virustotal }}" not in dry_build:
    failures.append(
        "dry-run build: scan_candidates must be exactly !inputs.skip_virustotal.")
if "secrets: inherit" not in dry_build:
    failures.append("dry-run build: must inherit the VirusTotal API secret")
if "virustotal" in dry_jobs:
    failures.append(
        "dry-run: obsolete post-smoke virustotal job must be removed; candidate\n"
        "      scanning/selection belongs before smoke inside the build job.")
for caller_name, caller_jobs in (("release", blocks), ("dry-run", dry_jobs)):
    for downstream in ("smoke", "soak"):
        body = caller_jobs.get(downstream, "")
        if not re.search(r"^    needs:\s*\[?build\]?\s*$", body, re.M):
            failures.append(
                f"{caller_name} {downstream}: must depend directly on completed build/select")
    if "use_release_artifacts: true" not in caller_jobs.get("soak", ""):
        failures.append(
            f"{caller_name} soak: release-bound soak must consume the selected binaries-* artifacts")

soak_jobs = workflow_jobs(soak_text)
for job in ("soak-quick", "soak-quick-windows", "soak-quick-windows-arm64"):
    body = soak_jobs.get(job, "")
    for token in ("inputs.use_release_artifacts", "actions/download-artifact@", "cbm-selected-artifact"):
        if token not in body:
            failures.append(f"_soak.yml {job}: selected-artifact mode is missing {token}")
portable_soak = soak_jobs.get("soak-quick-linux-portable", "")
for token in ("if: ${{ inputs.use_release_artifacts }}",
              "binaries-linux-${{ matrix.arch }}-portable",
              "cbm-selected-artifact"):
    if token not in portable_soak:
        failures.append(f"_soak.yml portable soak: missing selected tuple token {token}")

# The draft must not merge all workflow artifacts: that would accidentally
# publish rejected candidates. Download canonical release containers by their
# historical name, and preserve only the small selection evidence separately.
draft_body = blocks.get("release-draft", "")
tag_guard = "scripts/ci/prepare-release-draft.sh"
release_action = "uses: softprops/action-gh-release@"
if (tag_guard not in draft_body or release_action not in draft_body or
        draft_body.index(tag_guard) > draft_body.index(release_action)):
    failures.append("release-draft: bind the release tag and check draft status before uploading")
if "push origin" in draft_body or "--cleanup-tag" in draft_body:
    failures.append("release-draft: delegate version tag handling to the non-force draft helper")
if "group: release-${{ inputs.version }}" not in text or "cancel-in-progress: false" not in text:
    failures.append("release: serialize runs targeting the same version")

if "pattern: binaries-*" not in draft_body:
    failures.append(
        "release-draft: canonical container download must be narrowed to binaries-*")
if "name: release-selection-evidence" not in draft_body:
    failures.append(
        "release-draft: selection/VT provenance must be downloaded separately")
if re.search(r"uses:\s*actions/download-artifact@[^\n]+\n\s+with:\s*\n\s+merge-multiple:\s*true",
             draft_body):
    failures.append(
        "release-draft: an unfiltered merge-multiple download could place rejected\n"
        "      candidate binaries in the public release staging directory.")

verify_body = blocks.get("verify", "")
if "needs.security.result == 'success'" not in verify_body:
    failures.append(
        "release verify: an explicitly skipped security dependency must block publication")
for token in ("--pattern 'release-selection.tsv'",
              "scripts/ci/verify-release-selection.py",
              '--selection "$RUNNER_TEMP/release-selection.tsv"',
              "--require-policy virustotal-v2",
              '--archive-dir "$ARCHIVE_DIR"'):
    if token not in verify_body:
        failures.append(
            f"release verify: final draft-byte selection binding is missing token: {token}")

# The post-package scan is REQUIRED, not forbidden. It is not a duplicate of the
# candidate scan: that one covers executables only, while this one covers every
# distinct object extracted from the 14 shipped containers - install.sh,
# install.ps1, LICENSE, THIRD_PARTY_NOTICES.md, the MCPB manifest.json and the
# unpacked UI assets. Those are the bytes users pipe into a shell, and dropping
# them would narrow the promise made in README.md and SECURITY.md.
for token in ("crazy-max/ghaction-virustotal", "scripts/ci/check-virustotal.sh",
              "files: binaries/objects/*"):
    if token not in verify_body:
        failures.append(
            f"release verify: full-surface VirusTotal pass is missing: {token}")
prepare_body = blocks.get("prepare-publication", "")
for token in ("release-candidates.tsv", "virustotal-candidate-results.tsv",
              "release-selection.tsv", "scripts/ci/append-vt-notes.sh"):
    if token not in prepare_body:
        failures.append(
            f"prepare-publication: existing candidate evidence is not reused: {token}")

if not re.search(r"^    permissions:\n      contents: read\n    steps:", verify_body, re.M):
    failures.append("release verify: scanner job must have read-only contents permissions")
for token in ("scripts/ci/publish-vt-evidence.sh", "scripts/ci/append-vt-notes.sh"):
    if token in verify_body:
        failures.append(f"release verify: draft edits must run outside the scanner job: {token}")

evidence_handoff = (
    "scripts/ci/check-virustotal.sh",
    "Stage verified scan evidence for publication",
    "name: verified-scan-evidence",
)
positions = [verify_body.find(step) for step in evidence_handoff]
if -1 in positions or positions != sorted(positions):
    failures.append("release verify: preserve scan evidence after the scan gate succeeds")

draft_checks = (
    "name: release-checksums",
    'cmp -s "$TRUSTED_CHECKSUMS" "$RUNNER_TEMP/checksums.txt"',
    "scripts/ci/verify-release-checksums.sh",
    "scripts/ci/extract-release-archives.sh",
)
positions = [verify_body.find(token) for token in draft_checks]
if -1 in positions or positions != sorted(positions):
    failures.append("release verify: check the draft manifest and assets against the same-run checksums before extraction")

asset_manifest_steps = (
    "name: Sign artifacts",
    "sha256sum checksums.txt sbom.json *.bundle >> release-asset-checksums.txt",
    "name: release-asset-checksums",
    "uses: softprops/action-gh-release@",
)
positions = [draft_body.find(token) for token in asset_manifest_steps]
if -1 in positions or positions != sorted(positions):
    failures.append("release-draft: record and preserve the complete asset manifest after signing")

for name in ("release-checksums", "release-asset-checksums"):
    upload = re.search(rf"^          name: {name}\n((?: {{10}}[^\n]+\n)+)", draft_body, re.M)
    if not upload or not all(flag in upload.group(1) for flag in
                             ("if-no-files-found: error", "overwrite: true")):
        failures.append(f"release-draft: {name} must be required and refreshable on retry")
if "name: virustotal-evidence-release-${{ github.run_id }}-attempt-${{ github.run_attempt }}" not in verify_body:
    failures.append("release verify: keep scan diagnostics separate for each retry")

for job, dependencies in (
    ("prepare-publication", ("verify",)),
    ("prepare-registries", ("prepare-publication",)),
    ("publish-npm", ("prepare-registries",)),
    ("publish-pypi", ("prepare-registries", "publish-npm")),
    ("publish-final", ("prepare-publication", "publish-pypi")),
):
    if needs(job) != "[" + ", ".join(dependencies) + "]":
        failures.append(f"{job}: must depend on {', '.join(dependencies)}")
    for dependency in dependencies:
        if f"&& needs.{dependency}.result == 'success'" not in cond(job):
            failures.append(f"{job}: must require {dependency} to succeed")

registry_prep = blocks.get("prepare-registries", "")
npm_publish = blocks.get("publish-npm", "")
pypi_publish = blocks.get("publish-pypi", "")
for job, body in (("prepare-registries", registry_prep), ("publish-pypi", pypi_publish)):
    if not re.search(r"^    permissions:\n      contents: read\n    steps:", body, re.M):
        failures.append(f"{job}: must have read-only GitHub permissions")
if "secrets." in registry_prep or "secrets.PYPI_TOKEN" in npm_publish or "secrets.NPM_TOKEN" in pypi_publish:
    failures.append("registry jobs: only the intended upload job can receive each registry secret")
if "name: npm-wrapper" not in npm_publish or "name: pypi-wrapper" not in pypi_publish:
    failures.append("registry jobs: both publishers must consume the same-run package artifacts")
if "-m build" in npm_publish or "-m build" in pypi_publish:
    failures.append("registry jobs: build PyPI distributions only in the preparation job")

npm_uploads = re.findall(r"^\s+npm publish ([^\n]+)$", npm_publish, re.M)
if not npm_uploads or any(not {'"$TARBALL"', "--ignore-scripts"} <= set(args.split())
                          for args in npm_uploads):
    failures.append("publish-npm: uploads must use the prepacked tarball and disable lifecycle scripts")

for job, steps in (
    ("prepare-registries", ("npm pack --ignore-scripts",
                            "name: npm-wrapper",
                            "Sync the PyPI version to the release version",
                            "-m build --no-isolation",
                            "-m twine check dist/*",
                            "name: pypi-wrapper")),
    ("prepare-publication", ("name: release-asset-checksums",
                             "name: verified-scan-evidence",
                             "VT_ASSET_CHECKSUMS_PATH:",
                             "scripts/ci/publish-vt-evidence.sh",
                             "scripts/ci/append-vt-notes.sh",
                             "scripts/ci/publish-legacy-aliases.sh",
                             "scripts/ci/verify-draft-release-assets.sh",
                             "/vt-asset-checksums.txt\"",
                             "name: vt-asset-checksums")),
    ("publish-final", ("name: release-asset-checksums",
                       "name: vt-asset-checksums",
                       "release_id=$(bash scripts/ci/verify-draft-release-assets.sh",
                       "/vt-asset-checksums.txt\"",
                       'gh api --method PATCH "repos/$GITHUB_REPOSITORY/releases/$release_id"',
                       "--field draft=false")),
):
    body = blocks.get(job, "")
    positions = [body.find(step) for step in steps]
    if -1 in positions or positions != sorted(positions):
        failures.append(f"{job}: must verify the uploaded assets in the expected step order")

if failures:
    for f in failures:
        print("FAIL: " + f, file=sys.stderr)
    print(f"release gate-chain contract FAILED with {len(failures)} violation(s)",
          file=sys.stderr)
    sys.exit(1)
print("PASS: optional phases cannot silently disable the phases after them")
PY

scratch=$(mktemp -d)
trap 'rm -f "$scratch/bundle.zip" "$scratch/release-selection.tsv" "$scratch/checksums.txt" "$scratch/result"; rmdir "$scratch"' EXIT
verifier="$ROOT/scripts/ci/verify-release-checksums.sh"
(
    cd "$scratch"
    printf 'reference archive bytes\n' > bundle.zip
    printf 'reference selection\n' > release-selection.tsv
    sha256sum bundle.zip release-selection.tsv > checksums.txt
    bash "$verifier" checksums.txt bundle.zip release-selection.tsv

    printf 'different selection\n' > release-selection.tsv
    if bash "$verifier" checksums.txt bundle.zip release-selection.tsv > result 2>&1 ||
        ! grep -Fq 'SHA-256 mismatch for release-selection.tsv' result; then
        echo "FAIL: draft checksum gate did not reject different evidence" >&2
        exit 1
    fi
    sha256sum bundle.zip > checksums.txt
    if bash "$verifier" checksums.txt bundle.zip release-selection.tsv > result 2>&1 ||
        ! grep -Fq 'expected exactly one SHA-256 entry for release-selection.tsv' result; then
        echo "FAIL: draft checksum gate accepted an asset missing from the manifest" >&2
        exit 1
    fi
    sha256sum bundle.zip >> checksums.txt
    if bash "$verifier" checksums.txt bundle.zip > result 2>&1 ||
        ! grep -Fq 'expected exactly one SHA-256 entry for bundle.zip' result; then
        echo "FAIL: draft checksum gate accepted duplicate checksum entries" >&2
        exit 1
    fi
)
echo "PASS: draft checksum validation rejects changed, unlisted, and duplicate assets"

python3 - "$ROOT/scripts/ci/verify-release-asset-digests.py" "$scratch/checksums.txt" <<'PY'
import hashlib
import json
from pathlib import Path
import subprocess
import sys

script, manifest = map(Path, sys.argv[1:])
files = {
    "cbm.zip": b"fixture container",
    "cbm-ui.zip": b"fixture container",
    "checksums.txt": b"fixture public checksums",
    "sbom.json": b"fixture SBOM",
    "cbm.zip.bundle": b"fixture signature bundle",
}
digests = {name: hashlib.sha256(contents).hexdigest() for name, contents in files.items()}
manifest.write_text("".join(f"{digest}  {name}\n" for name, digest in digests.items()), encoding="ascii")
archive, alias, checksums, sbom, signature = (
    {"name": name, "state": "uploaded", "digest": f"sha256:{digest}"}
    for name, digest in digests.items()
)

for pages, expected_status, diagnostic in (
    ([[archive, signature], [alias, checksums, sbom]], 0, "Verified GitHub digests for 5 release assets"),
    ([[archive, checksums, sbom, signature]], 1, "missing or incomplete release asset: cbm-ui.zip"),
    ([[archive, {**alias, "state": "starter"}, checksums, sbom, signature]], 1, "missing or incomplete release asset: cbm-ui.zip"),
    ([[archive, {**alias, "digest": None}, checksums, sbom, signature]], 1, "release asset digest mismatch: cbm-ui.zip"),
    ([[archive, alias, {**checksums, "digest": archive["digest"]}, sbom, signature]], 1, "release asset digest mismatch: checksums.txt"),
    ([[archive, alias, checksums, {**sbom, "digest": archive["digest"]}, signature]], 1, "release asset digest mismatch: sbom.json"),
    ([[archive, alias, checksums, sbom, {**signature, "digest": None}]], 1, "release asset digest mismatch: cbm.zip.bundle"),
    ([[archive, alias, checksums, sbom, signature], [{**archive, "name": "notes.txt"}]], 1, "unexpected release asset: notes.txt"),
):
    result = subprocess.run([sys.executable, script, manifest], input=json.dumps(pages),
                            text=True, capture_output=True)
    assert result.returncode == expected_status and diagnostic in result.stdout + result.stderr, result
print("PASS: final asset verification checks every upload and rejects unexpected assets")
PY

python3 - "$BASH" "$ROOT/scripts/ci" "$scratch/checksums.txt" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

bash, scripts, package_manifest = map(Path, sys.argv[1:])
verifier = scripts / "verify-release-asset-digests.py"
with TemporaryDirectory() as directory:
    work = Path(directory)
    uploaded = work / "uploaded"
    uploaded.mkdir()
    gh = work / "gh"
    gh.write_text(
        '#!/usr/bin/env bash\nset -euo pipefail\n'
        '[[ "$1 $2" == "release upload" ]]\nshift 3\n'
        'cp -- "${@:1:4}" "$UPLOADED/"\n'
    )
    gh.chmod(0o755)
    env = dict(os.environ, PATH=os.pathsep.join((str(work), os.environ["PATH"])),
               UPLOADED=uploaded.as_posix(),
               VERSION="v1.2.3", GITHUB_REPOSITORY="example/project", GH_TOKEN="fixture")
    for variable, marker in (
        ("VT_ASSOCIATIONS", "cbm-release-scan-associations-v3"),
        ("VT_EXPECTED_SCAN_SET", "cbm-release-scan-set-v2"),
        ("VT_RESULTS_PATH", "cbm-virustotal-results-v2"),
    ):
        path = work / variable
        path.write_text(f"# {marker}\nfixture evidence\n")
        env[variable] = path.as_posix()
    evidence_manifest = work / "vt-asset-checksums.txt"
    env["VT_ASSET_CHECKSUMS_PATH"] = evidence_manifest.as_posix()
    subprocess.run([bash, scripts / "publish-vt-evidence.sh"], env=env, check=True)

    packaged = [{"name": name, "state": "uploaded", "digest": f"sha256:{digest}"}
                for digest, name in (line.split() for line in package_manifest.read_text().splitlines())]
    evidence = [{"name": path.name, "state": "uploaded",
                 "digest": "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()}
                for path in sorted(uploaded.iterdir())]
    assert len(evidence) == 4
    command = [sys.executable, verifier, package_manifest, evidence_manifest]
    subprocess.run(command, input=json.dumps([packaged, evidence]), text=True, check=True)
    for index, asset in enumerate(evidence):
        altered = {**asset, "digest": "sha256:" + "0" * 64}
        pages = [packaged, evidence[:index] + [altered] + evidence[index + 1:]]
        result = subprocess.run(command, input=json.dumps(pages), text=True, capture_output=True)
        assert result.returncode == 1 and f"digest mismatch: {asset['name']}" in result.stderr, result
print("PASS: complete release verification covers all uploaded VirusTotal evidence bytes")
PY
