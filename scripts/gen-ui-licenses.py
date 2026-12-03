#!/usr/bin/env python3
"""Emit a markdown license appendix for the embedded Graph UI.

Usage: gen-ui-licenses.py <graph-ui-dir>

Walks the PRODUCTION dependency tree (npm ls --omit=dev) — the packages
whose code is compiled into the UI bundle — and prints, for each unique
package, its declared license and the verbatim license file text found in
node_modules. Build-time tooling (vite, tailwind, lightningcss, ...) is
excluded unless shipped. Monaco and its embedded npm packages are included
explicitly because the editor is classified as a development dependency.

Called by gen-third-party-notices.sh when node_modules is present (the
with-ui packaging path). Output is deterministic (sorted by name@version).
"""
import json
import os
from pathlib import Path
import sys

from ui_browser_licenses import installed_npm_package, npm_production_tree


def collect(ui_dir, dep_tree, out, excluded):
    for name, info in (dep_tree or {}).items():
        version = info.get("version")
        if not version:
            continue  # unmet optional peer — not installed, nothing shipped
        pkg_dir, meta = installed_npm_package(ui_dir, name, info)
        # Platform-restricted packages (os/cpu fields) are native build
        # tooling (esbuild/rollup/lightningcss/oxide binaries). They cannot
        # be part of a browser bundle — exclude them and do not recurse into
        # their dependency subtrees (wasm runtime shims etc.).
        if meta.get("os") or meta.get("cpu"):
            excluded.add((name, version))
            continue
        out[(name, version)] = pkg_dir
        collect(ui_dir, info.get("dependencies"), out, excluded)


def license_text(pkg_dir):
    if not os.path.isdir(pkg_dir):
        return None
    for fname in sorted(os.listdir(pkg_dir)):
        if fname.upper().startswith(("LICENSE", "LICENCE", "COPYING", "NOTICE")):
            try:
                with open(os.path.join(pkg_dir, fname), encoding="utf-8", errors="replace") as fh:
                    return fh.read().strip()
            except OSError:
                continue
    return None


def declared_license(pkg_dir):
    try:
        with open(os.path.join(pkg_dir, "package.json"), encoding="utf-8") as fh:
            d = json.load(fh)
    except (OSError, ValueError):
        return "UNKNOWN"
    lic = d.get("license", "UNKNOWN")
    if isinstance(lic, dict):
        lic = lic.get("type", "UNKNOWN")
    return str(lic)


def bundled_editor_notices(ui_dir):
    root = Path(ui_dir)
    lock = json.loads((root / "package-lock.json").read_text(encoding="utf-8"))
    monaco = lock.get("packages", {}).get("node_modules/monaco-editor")
    if monaco is None:
        return []

    editor = root / "node_modules/monaco-editor"
    editor_version = monaco["version"]
    installed = json.loads((editor / "package.json").read_text(encoding="utf-8"))
    if installed["version"] != editor_version:
        raise ValueError(f"Installed Monaco version differs from the lockfile ({editor_version})")

    notices = [
        ("monaco-editor", editor_version, installed["license"], [
            (editor / "LICENSE").read_text(encoding="utf-8").strip(),
            (editor / "ThirdPartyNotices.txt").read_text(encoding="utf-8").strip(),
        ]),
    ]
    for name in ("dompurify", "marked", "@vscode/diff"):
        version = monaco["dependencies"][name]
        package = editor / "node_modules" / name
        if not (package / "package.json").is_file():
            package = root / "node_modules" / name
        metadata = json.loads((package / "package.json").read_text(encoding="utf-8"))
        if metadata["version"] != version:
            raise ValueError(f"Installed {name} version differs from the bundled version ({version})")
        text = license_text(package)
        if not text:
            raise ValueError(f"Missing license text for bundled {name} {version}")
        notices.append((name, version, metadata["license"], [text]))
    return notices


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    ui_dir = sys.argv[1]
    try:
        tree = npm_production_tree(ui_dir)
    except (OSError, ValueError) as error:
        sys.exit(f"Cannot inventory Graph UI dependencies: {error}")
    pkgs = {}
    excluded = set()
    try:
        collect(ui_dir, tree.get("dependencies"), pkgs, excluded)
    except (OSError, ValueError, TypeError, KeyError) as error:
        sys.exit(f"Cannot read Graph UI package metadata: {error}")

    try:
        editor_notices = bundled_editor_notices(ui_dir)
    except (OSError, ValueError, KeyError, TypeError) as error:
        sys.exit(f"Cannot generate embedded editor notices: {error}")

    print("## Embedded Graph UI — bundled npm packages")
    print()
    print("This list covers the production dependency tree and the bundled editor.")
    print("License texts are reproduced from the installed packages.")
    print()

    for name, version, license_id, texts in editor_notices:
        pkgs.pop((name, version), None)
        print(f"### {name}@{version} — {license_id}")
        print()
        print("\n\n".join(texts))
        print()

    for (name, version), pkg_dir in sorted(pkgs.items()):
        lic = declared_license(pkg_dir)
        text = license_text(pkg_dir)
        print(f"### {name}@{version} — {lic}")
        print()
        if text:
            print(text)
        else:
            print(f"(no license file shipped in the package; declared license: {lic})")
        print()

    if excluded:
        print("### Platform-specific build tooling (not part of the bundle)")
        print()
        print("Resolved in the dependency tree but excluded above: these are")
        print("native per-platform build binaries whose code does not ship in")
        print("the browser bundle.")
        print()
        for name, version in sorted(excluded):
            print(f"- {name}@{version}")
        print()


if __name__ == "__main__":
    main()
