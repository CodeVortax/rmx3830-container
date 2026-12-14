#!/usr/bin/env python3
"""Parse every YAML file in the repo, including dot-directories.

Separate file rather than a heredoc in the Makefile/CI: recipe heredocs need a
shell that supports <<'EOF' (dash does not handle it the way one expects inside
a recipe) and it keeps the check runnable directly.

Uses os.walk, not glob: glob's `**` does not descend into directories whose
name starts with a dot, so .github/workflows/*.yml were silently skipped by an
earlier version of this check.
"""
import os
import sys

try:
    import yaml
except ImportError:
    print("  yaml: PyYAML not installed (pip install pyyaml / pkg install python-pyyaml)")
    sys.exit(2)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKIP_DIRS = {".git", "__pycache__", "out", "build", "node_modules", ".tmp"}


def yaml_files():
    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for name in sorted(filenames):
            if name.endswith((".yml", ".yaml")):
                yield os.path.join(dirpath, name)


def main():
    bad = 0
    checked = 0
    for path in yaml_files():
        rel = os.path.relpath(path, ROOT)
        checked += 1
        try:
            with open(path, encoding="utf-8") as fh:
                docs = list(yaml.safe_load_all(fh))
            print(f"  yaml ok: {rel} ({len(docs)} doc)")
        except Exception as e:  # noqa: BLE001 - any parse failure is our failure
            print(f"  yaml FAIL: {rel}: {type(e).__name__}: {e}")
            bad = 1

    # Guard against this check silently doing nothing, which is how the
    # .github/ workflows went unvalidated.
    if checked == 0:
        print("  yaml FAIL: no YAML files found - the walker is broken")
        return 1
    print(f"  {checked} yaml file(s) checked")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
