#!/usr/bin/env python3
"""Generate the release SPDX SBOM (sbom.json).

Canonical release step (called by release.yml). Lived inline in workflow YAML
until 2026-07-26 — vendored-dependency versions belong in a reviewable,
venue-independent script, and the venue-parity contract forbids logic in
workflow run-blocks.

Usage: scripts/ci/generate-sbom.py <version>   (e.g. v0.9.1)

SQLite's version comes from the vendored amalgamation. The Graph UI lockfile
provides the Monaco and embedded DOMPurify versions and DOMPurify's declared
license. Keep the remaining versionInfo entries in sync with the vendored
trees. The authoritative
per-grammar license list is internal/cbm/vendored/grammars/MANIFEST.md.
"""
from __future__ import annotations

import datetime
import glob
import json
import os
import re
import sys
from pathlib import Path

if len(sys.argv) != 2 or sys.argv[1] in {"-h", "--help"}:
    print(__doc__.strip(), file=sys.stderr)
    sys.exit(0 if len(sys.argv) == 2 else 2)

def read_sqlite_version(sqlite_source: Path) -> str:
    try:
        definitions = re.findall(
            rb'^#define[ \t]+SQLITE_VERSION[ \t]+"([0-9]+\.[0-9]+\.[0-9]+)"[ \t]*\r?$',
            sqlite_source.read_bytes(),
            re.MULTILINE,
        )
    except OSError as error:
        sys.exit(f"Cannot read SQLite version from {sqlite_source}: {error}")
    if len(definitions) != 1:
        sys.exit(f"Expected one SQLITE_VERSION definition in {sqlite_source}")
    return definitions[0].decode("ascii")


sqlite_version = read_sqlite_version(Path("vendored/sqlite3/sqlite3.c"))
sqlite_header_version = read_sqlite_version(Path("vendored/sqlite3/sqlite3.h"))
if sqlite_version != sqlite_header_version:
    sys.exit(
        f"Vendored SQLite version mismatch: sqlite3.c is {sqlite_version}, "
        f"but sqlite3.h is {sqlite_header_version}"
    )

lockfile = Path("graph-ui/package-lock.json")
try:
    packages = json.loads(lockfile.read_text(encoding="utf-8"))["packages"]
    monaco_path = "node_modules/monaco-editor"
    monaco = packages[monaco_path]
    monaco_version = monaco["version"]
    # Monaco bundles DOMPurify. Resolve the nested entry before the hoisted one.
    dompurify_version = monaco["dependencies"]["dompurify"]
    dompurify = packages.get(f"{monaco_path}/node_modules/dompurify")
    if dompurify is None:
        dompurify = packages["node_modules/dompurify"]
    if dompurify["version"] != dompurify_version:
        raise ValueError(
            f"Monaco requires DOMPurify {dompurify_version}, "
            f"but the lock resolves {dompurify['version']}"
        )
    dompurify_license = dompurify["license"]
    if not isinstance(dompurify_license, str) or not dompurify_license.strip():
        raise ValueError("Missing DOMPurify license declaration")
except (OSError, UnicodeError, ValueError, KeyError, TypeError) as error:
    sys.exit(f"Cannot read embedded editor versions from {lockfile}: {error}")

for package, locked_version in (("monaco-editor", monaco_version), ("dompurify", dompurify_version)):
    if not isinstance(locked_version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", locked_version):
        sys.exit(f"Expected an exact {package} version in {lockfile}, got {locked_version!r}")

version = sys.argv[1]
n_grammars = len(
    [d for d in glob.glob("internal/cbm/vendored/grammars/*") if os.path.isdir(d)]
)
sbom = {
    "spdxVersion": "SPDX-2.3",
    "dataLicense": "CC0-1.0",
    "SPDXID": "SPDXRef-DOCUMENT",
    "name": f"codebase-memory-mcp-{version}",
    "documentNamespace": f"https://github.com/DeusData/codebase-memory-mcp/releases/{version}",
    "creationInfo": {
        "created": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "creators": ["Tool: codebase-memory-mcp-release-pipeline"],
    },
    "packages": [
        {
            "SPDXID": "SPDXRef-Package-monaco-editor",
            "name": "monaco-editor",
            "versionInfo": monaco_version,
            "licenseDeclared": "MIT",
            "downloadLocation": f"https://registry.npmjs.org/monaco-editor/-/monaco-editor-{monaco_version}.tgz",
            "externalRefs": [
                {
                    "referenceCategory": "PACKAGE-MANAGER",
                    "referenceType": "purl",
                    "referenceLocator": f"pkg:npm/monaco-editor@{monaco_version}",
                },
            ],
            "filesAnalyzed": False,
            "comment": "Bundled into the CBM Lens frontend.",
        },
        {
            "SPDXID": "SPDXRef-Package-dompurify",
            "name": "dompurify",
            "versionInfo": dompurify_version,
            "licenseDeclared": dompurify_license,
            "downloadLocation": f"https://registry.npmjs.org/dompurify/-/dompurify-{dompurify_version}.tgz",
            "externalRefs": [
                {
                    "referenceCategory": "PACKAGE-MANAGER",
                    "referenceType": "purl",
                    "referenceLocator": f"pkg:npm/dompurify@{dompurify_version}",
                },
            ],
            "filesAnalyzed": False,
            "comment": "Version embedded by Monaco Editor.",
        },
        {"SPDXID": "SPDXRef-Package-sqlite3", "name": "sqlite3", "versionInfo": sqlite_version, "licenseDeclared": "blessing", "downloadLocation": "https://sqlite.org", "filesAnalyzed": False},
        {"SPDXID": "SPDXRef-Package-yyjson", "name": "yyjson", "versionInfo": "0.13.0", "licenseDeclared": "MIT", "downloadLocation": "https://github.com/ibireme/yyjson", "filesAnalyzed": False},
        {"SPDXID": "SPDXRef-Package-mimalloc", "name": "mimalloc", "versionInfo": "3.7.1", "licenseDeclared": "MIT", "downloadLocation": "https://github.com/microsoft/mimalloc", "filesAnalyzed": False},
        {"SPDXID": "SPDXRef-Package-xxhash", "name": "xxhash", "versionInfo": "0.8.3", "licenseDeclared": "BSD-2-Clause", "downloadLocation": "https://github.com/Cyan4973/xxHash", "filesAnalyzed": False},
        {"SPDXID": "SPDXRef-Package-tre", "name": "tre", "versionInfo": "0.8.0", "licenseDeclared": "BSD-2-Clause", "downloadLocation": "https://github.com/laurikari/tre", "filesAnalyzed": False},
        {
            "SPDXID": "SPDXRef-Package-tree-sitter",
            "name": "tree-sitter",
            "versionInfo": "0.26.6",
            "licenseDeclared": "MIT",
            "downloadLocation": "https://github.com/tree-sitter/tree-sitter/archive/534c4a074cd461ab30d1c8a54bf733d3050221a0.tar.gz",
            "filesAnalyzed": False,
            "comment": "Subset of the upstream runtime with two local changes. See THIRD_PARTY.md.",
        },
        {"SPDXID": "SPDXRef-Package-lz4", "name": "lz4", "versionInfo": "1.10.0", "licenseDeclared": "BSD-2-Clause", "downloadLocation": "https://github.com/lz4/lz4", "filesAnalyzed": False},
        {"SPDXID": "SPDXRef-Package-zstd", "name": "zstd", "versionInfo": "1.6.0", "licenseDeclared": "BSD-3-Clause", "downloadLocation": "https://github.com/facebook/zstd", "filesAnalyzed": False},
        {"SPDXID": "SPDXRef-Package-simplecpp", "name": "simplecpp", "versionInfo": "1.x", "licenseDeclared": "0BSD", "downloadLocation": "https://github.com/danmar/simplecpp", "filesAnalyzed": False},
        {"SPDXID": "SPDXRef-Package-verstable", "name": "verstable", "versionInfo": "2.2.1", "licenseDeclared": "MIT", "downloadLocation": "https://github.com/JacksonAllan/Verstable", "filesAnalyzed": False},
        {"SPDXID": "SPDXRef-Package-wyhash", "name": "wyhash", "versionInfo": "final-4.3", "licenseDeclared": "Unlicense", "downloadLocation": "https://github.com/wangyi-fudan/wyhash", "filesAnalyzed": False},
        {"SPDXID": "SPDXRef-Package-adobe-glyph-list", "name": "adobe-glyph-list", "versionInfo": "2.0", "licenseDeclared": "BSD-3-Clause", "downloadLocation": "https://github.com/adobe-type-tools/agl-aglfn", "filesAnalyzed": False, "comment": "Glyph-name subset in internal/cbm/pdf/pdf_tables.c (PDF text layer); see THIRD_PARTY.md"},
        {"SPDXID": "SPDXRef-Package-adobe-core14-metrics", "name": "adobe-core14-afm-metrics", "versionInfo": "1997", "licenseDeclared": "NOASSERTION", "downloadLocation": "NOASSERTION", "filesAnalyzed": False, "comment": "Printable-ASCII advance widths of Helvetica and Times-Roman in internal/cbm/pdf/pdf_tables.c; (c) 1985-1997 Adobe Systems Incorporated; the AFM files are not distributed; see THIRD_PARTY.md"},
        {"SPDXID": "SPDXRef-Package-unicode-ucd", "name": "unicode-character-database", "versionInfo": "16.0.0", "licenseDeclared": "Unicode-3.0", "downloadLocation": "https://www.unicode.org/Public/16.0.0/ucd/", "filesAnalyzed": False, "comment": "NFKC, compositions and character classes in internal/cbm/pdf/pdf_unicode.c, generated by scripts/gen-pdf-unicode.py; see THIRD_PARTY.md"},
        {"SPDXID": "SPDXRef-Package-nomic-embed-code", "name": "nomic-embed-code-token-embeddings", "versionInfo": "1.0", "licenseDeclared": "Apache-2.0", "downloadLocation": "https://huggingface.co/nomic-ai/nomic-embed-code", "filesAnalyzed": False, "comment": "Derived int8 token embeddings; see vendored/nomic/NOTICE"},
        {"SPDXID": "SPDXRef-Package-tree-sitter-grammars", "name": "tree-sitter-grammars-aggregate", "versionInfo": f"{n_grammars}-grammars", "licenseDeclared": "NOASSERTION", "downloadLocation": "NOASSERTION", "filesAnalyzed": False, "comment": f"Aggregate of {n_grammars} vendored tree-sitter grammars, compiled statically. Predominantly MIT; non-MIT families present include CC0-1.0 (clojure, fennel), Apache-2.0 (elixir, erlang, gleam, hcl, ini, jinja2, just, pkl, sway, wit), ISC (pine, templ), Unlicense (fish); first-party grammars (c) DeusData, MIT. This summary is non-exhaustive; the authoritative complete per-grammar license list is internal/cbm/vendored/grammars/MANIFEST.md, and full license texts ship in THIRD_PARTY_NOTICES.md inside each archive."},
    ],
    "relationships": [
        {
            "spdxElementId": "SPDXRef-Package-monaco-editor",
            "relationshipType": "CONTAINS",
            "relatedSpdxElement": "SPDXRef-Package-dompurify",
        },
    ],
}
sbom["documentDescribes"] = [package["SPDXID"] for package in sbom["packages"]]
json.dump(sbom, open("sbom.json", "w"), indent=2)
print(f"sbom.json written ({n_grammars} grammars, version {version})")
