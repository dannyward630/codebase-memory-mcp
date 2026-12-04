#!/usr/bin/env python3
"""Compare GitHub release asset digests (paginated JSON on stdin) to trusted checksums."""
import json
from pathlib import Path
import re
import sys


def expected_digests(manifests: list[Path]) -> dict[str, str]:
    entries = {}
    for manifest in manifests:
        for line in manifest.read_text(encoding="ascii").splitlines():
            match = re.fullmatch(r"([a-f0-9]{64})  ([A-Za-z0-9._-]+)", line)
            if not match:
                raise ValueError("malformed checksum entry")
            digest, name = match.groups()
            if name in entries:
                raise ValueError(f"duplicate checksum name: {name}")
            entries[name] = f"sha256:{digest}"
    for required in ("checksums.txt", "sbom.json"):
        if required not in entries:
            raise ValueError(f"complete asset manifest is missing {required}")
    return entries


def verify_assets(expected: dict[str, str], pages: list[list[dict]]) -> None:
    assets = {}
    for page in pages:
        for asset in page:
            name = asset["name"]
            if name not in expected:
                raise ValueError(f"unexpected release asset: {name}")
            if name in assets:
                raise ValueError(f"duplicate release asset: {name}")
            assets[name] = asset
    for name, digest in expected.items():
        asset = assets.get(name)
        if not asset or asset.get("state") != "uploaded":
            raise ValueError(f"missing or incomplete release asset: {name}")
        if asset.get("digest") != digest:
            raise ValueError(f"release asset digest mismatch: {name}")


if len(sys.argv) < 2:
    raise SystemExit(f"Usage: {sys.argv[0]} MANIFEST [MANIFEST ...]")
try:
    expected = expected_digests([Path(arg) for arg in sys.argv[1:]])
    verify_assets(expected, json.load(sys.stdin))
except (OSError, ValueError, TypeError, KeyError) as error:
    raise SystemExit(f"FAIL: {error}") from error
print(f"Verified GitHub digests for {len(expected)} release assets")
