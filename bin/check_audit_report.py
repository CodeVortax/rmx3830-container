#!/usr/bin/env python3
"""Validate audit reports committed from real devices and check them for
internal contradictions.

A report can be schema-valid and still be nonsense: `result: pass` while
`failed` lists a requirement, or a device report tagged `scope: ci` (which
means it was collected on a runner and cannot describe the phone). Those are
the checks that matter, so they live here rather than in workflow YAML where
they cannot be tested.

Usage:
  bin/check_audit_report.py <report.json> [...]

Exit 0 = all reports sound, 1 = at least one is not, 2 = usage.
"""
import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCHEMA = os.path.join(ROOT, "config", "audit.schema.json")
VALIDATOR = os.path.join(ROOT, "bin", "validate.py")


def check_one(path):
    print(f"== {path} ==")
    problems = []

    # 1. Schema. Reuse bin/validate.py so there is one definition of valid.
    r = subprocess.run([sys.executable, VALIDATOR, SCHEMA, path],
                       capture_output=True, text=True)
    sys.stdout.write(r.stdout)
    if r.returncode != 0:
        problems.append("does not validate against config/audit.schema.json")
        for p in problems:
            print(f"  ! {p}")
        return 1

    obj = json.load(open(path, encoding="utf-8"))

    # 2. A committed device report must not claim to be a runner run.
    if obj["scope"] == "ci":
        problems.append(
            "scope=ci: this is a runner simulation, not a device measurement. "
            "A real report from the phone has scope=device.")

    # 3. Contradictions between result and the lists.
    if obj["result"] == "pass" and obj["failed"]:
        problems.append(f"result=pass but failed={obj['failed']}")

    # 4. A pass while the device had no root is not a measurement.
    if obj["result"] == "pass" and not obj["root"]:
        problems.append("result=pass with root=false: the audit could not "
                        "read the system, so a pass is not meaningful")

    # 5. Sanity: the kernel should look like the device profile's family.
    #    Warning only - other SoCs are allowed, they just need a new profile.
    if "5.15" not in obj.get("kernel", ""):
        print(f"  note: kernel {obj.get('kernel')!r} is not 5.15.x; "
              f"the profile's expected kernel is 5.15.x")

    print(f"  result={obj['result']} model={obj.get('model')} "
          f"kernel={obj.get('kernel')} root={obj['root']}")
    print(f"  failed={obj['failed']}")
    print(f"  warnings={obj['warnings']}")

    if problems:
        for p in problems:
            print(f"  ! {p}")
        return 1
    print("  sound")
    return 0


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    bad = 0
    for path in argv[1:]:
        if not os.path.exists(path):
            print(f"  MISSING {path}")
            bad = 1
            continue
        bad |= check_one(path)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
