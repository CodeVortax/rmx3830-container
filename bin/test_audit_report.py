#!/usr/bin/env python3
"""Self-tests for bin/check_audit_report.py.

Same principle as bin/test_validate.py: a report checker that accepts
everything is indistinguishable from no check. We prove it rejects the
contradictions it exists to catch.

Run: bin/test_audit_report.py
"""
import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHECKER = os.path.join(ROOT, "bin", "check_audit_report.py")

BASE = {
    "schema": "rmx3830-audit/1",
    "scope": "device",
    "device": "rmx3830",
    "model": "RMX3830",
    "soc": "ums9230",
    "android": "15",
    "sdk": "35",
    "kernel": "5.15.148-android13",
    "arch": "aarch64",
    "config_source": "/proc/config.gz (zcat)",
    "root": True,
    "selinux": "Enforcing",
    "requirements": {
        "namespaces": True, "pid_ns": True, "ipc_ns": True, "uts_ns": True,
        "net_ns": True, "mount_ns": True, "binderfs": True, "binder_ipc": True,
        "overlayfs": True, "procfs": True,
        "cgroup_freeze": False, "cgroup_v2": True,
    },
    "drm_nodes": "card0 ",
    "binder_mounts": "",
    "failed": [],
    "warnings": [],
    "result": "pass",
}

failures = []


def run(obj, label, expect_ok, reason=""):
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump(obj, f)
        path = f.name
    try:
        r = subprocess.run([sys.executable, CHECKER, path],
                           capture_output=True, text=True)
        ok = r.returncode == 0
        if ok == expect_ok and (expect_ok or reason in r.stdout):
            print(f"  ok    {label}")
        else:
            print(f"  FAIL  {label}: exit={r.returncode} expected_ok={expect_ok}")
            print("        " + (r.stdout + r.stderr).strip().replace("\n", "\n        "))
            failures.append(label)
    finally:
        os.unlink(path)


def mutate(path, value):
    import copy
    out = copy.deepcopy(BASE)
    node = out
    for p in path[:-1]:
        node = node[p]
    node[path[-1]] = value
    return out


print("== sound and unsound device reports ==")
run(BASE, "a plausible passing device report", True)

run(mutate(["scope"], "ci"),
    "runner simulation committed as a device report", False, "scope=ci")
run(mutate(["failed"], ["CONFIG_ANDROID_BINDERFS"]),
    "pass with a failed requirement listed", False, "result=pass but failed")
run(mutate(["root"], False),
    "pass from a device with no root", False, "root=false")
run(mutate(["result"], "fail"),
    "fail result is accepted (it is a measurement, not an error)", True)
run(mutate(["kernel"], "4.19.191"),
    "older kernel is allowed, with a note", True)
run(mutate(["result"], "maybe"),
    "result outside the enum", False, "does not validate")

print("== multiple reports in one run ==")
with tempfile.TemporaryDirectory() as d:
    good = os.path.join(d, "good.json")
    bad = os.path.join(d, "bad.json")
    json.dump(BASE, open(good, "w"))
    json.dump(mutate(["scope"], "ci"), open(bad, "w"))
    r = subprocess.run([sys.executable, CHECKER, good, bad],
                       capture_output=True, text=True)
    if r.returncode == 1:
        print("  ok    one bad report fails the whole run")
    else:
        print(f"  FAIL  one bad report did not fail the run (exit {r.returncode})")
        failures.append("mixed run")

print()
if failures:
    print(f"FAILED: {len(failures)} case(s): {failures}")
    sys.exit(1)
print("all audit-report cases behaved")
