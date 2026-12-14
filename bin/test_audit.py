#!/usr/bin/env python3
"""Self-tests for bin/check_kernel.sh's --json output.

The audit is the project's measuring instrument, so a bug in it silently
misinforms every decision downstream. These tests run the script against the
host's own /proc and assert the things that were actually wrong during
development:

  1. empty-grep false OK      - `if x=$(grep ...)` passes on empty output
  2. requirements as ints     - 0/1 leaked into JSON where booleans belong
  3. unquoted string values   - drm_nodes emitted bare, breaking the JSON
  4. raw enforce value        - selinux reported "0" instead of "Permissive"
  5. missing markers          - script died before the writer ran

Run: bin/test_audit.py      exit 0 = all invariants held
"""
import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "bin", "check_kernel.sh")

failures = []


def check(name, condition, detail=""):
    if condition:
        print(f"  ok    {name}")
    else:
        print(f"  FAIL  {name}" + (f"\n           {detail}" if detail else ""))
        failures.append(name)


def run_audit(scope="ci", extra_env=None):
    """Run the audit on this host, returning (returncode, raw stdout, json|None)."""
    tmp = tempfile.mkdtemp(prefix="rmx3830-audit-test-")
    env = dict(os.environ)
    env["OUT"] = os.path.join(tmp, "audit")
    env["AUDIT_SCOPE"] = scope
    if extra_env:
        env.update(extra_env)
    proc = subprocess.run(
        ["sh", SCRIPT, "--json"],
        capture_output=True, text=True, env=env, cwd=ROOT, timeout=120,
    )
    raw = proc.stdout + proc.stderr
    obj = None
    if ">>>JSON-BEGIN\n" in raw and "\n>>>JSON-END" in raw:
        blob = raw.split(">>>JSON-BEGIN\n", 1)[1].split("\n>>>JSON-END", 1)[0]
        try:
            obj = json.loads(blob)
        except json.JSONDecodeError as e:
            obj = e  # keep the error so the caller can report it
    return proc.returncode, raw, obj


print("== invocation contract ==")
rc, raw, obj = run_audit()

check("JSON markers emitted", obj is not None and not isinstance(obj, json.JSONDecodeError),
      f"obj={obj!r}" if isinstance(obj, json.JSONDecodeError) else "no markers")
if isinstance(obj, dict):
    check("JSON parses", True)
    check("schema id", obj.get("schema") == "rmx3830-audit/1", obj.get("schema"))
    check("scope honoured", obj.get("scope") == "ci", obj.get("scope"))
    check("result is pass|fail", obj.get("result") in ("pass", "fail"), obj.get("result"))

    # (2) The bug that shipped once: integers in the requirements block.
    reqs = obj.get("requirements", {})
    non_bool = {k: v for k, v in reqs.items() if not isinstance(v, bool)}
    check("every requirement is a JSON boolean", not non_bool, non_bool)

    # (3) Unquoted string values: these must be strings, not bare tokens.
    for key in ("drm_nodes", "binder_mounts"):
        check(f"{key} is a string", isinstance(obj.get(key), str), repr(obj.get(key)))

    # (4) SELinux must be a word, never the raw 0/1 from /sys/fs/selinux.
    check("selinux is a word not 0/1", obj.get("selinux") not in ("0", "1"),
          repr(obj.get("selinux")))

    check("failed is a list", isinstance(obj.get("failed"), list))
    check("warnings is a list", isinstance(obj.get("warnings"), list))
    check("failed entries are bare symbols",
          all(f.startswith("CONFIG_") or f.startswith("SELinux") for f in obj["failed"]),
          obj["failed"])

    # (1) Empty-grep false OK. Proven directly: 9p filesystems are not built
    # into a typical Android or CI kernel, so a check that reports them
    # present would be lying. We assert the negative this script controls -
    # a filesystem absent from /proc/filesystems must never report true.
    try:
        fss = open("/proc/filesystems", encoding="utf-8", errors="replace").read()
    except OSError:
        fss = ""
    has_binder = "binder" in fss.split()
    check("binderfs reflects /proc/filesystems",
          reqs.get("binderfs") is has_binder,
          f"reported {reqs.get('binderfs')}, /proc/filesystems says {has_binder}")

print("\n== unknown argument handling ==")
proc = subprocess.run(["sh", SCRIPT, "--nonsense"], capture_output=True, text=True,
                      cwd=ROOT, timeout=60)
check("unknown arg exits 2", proc.returncode == 2, proc.returncode)
check("unknown arg explains", "usage" in (proc.stdout + proc.stderr).lower(),
      proc.stdout + proc.stderr)

print("\n== absence of --json suppresses the block ==")
tmp = tempfile.mkdtemp(prefix="rmx3830-plain-")
env = dict(os.environ, OUT=os.path.join(tmp, "a"), AUDIT_SCOPE="ci")
proc = subprocess.run(["sh", SCRIPT], capture_output=True, text=True, env=env,
                      cwd=ROOT, timeout=120)
check("no JSON block without --json", ">>>JSON-BEGIN" not in proc.stdout)
check("human report still present", "SUMMARY" in proc.stdout)

print()
if failures:
    print(f"FAILED: {len(failures)} invariant(s): {failures}")
    sys.exit(1)
print("all audit harness invariants held")
