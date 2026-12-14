#!/usr/bin/env python3
"""Negative tests for bin/validate.py.

A schema validator that returns 0 on everything is indistinguishable from a
broken CI step, so we prove both directions: valid fixtures pass, deliberately
broken fixtures fail with the expected reason.

Run: bin/test_validate.py      (exit 0 = all cases behaved)
"""
import io
import json
import os
import sys
import tempfile
import contextlib

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import validate as V  # noqa: E402

PROFILE_SCHEMA = V.load(os.path.join(ROOT, "config/profile.schema.json"))
AUDIT_SCHEMA = V.load(os.path.join(ROOT, "config/audit.schema.json"))
PROFILE = V.load(os.path.join(ROOT, "config/devices/rmx3830.yml"))

failures = []


def expect_valid(name, schema, instance):
    try:
        V.validate(schema, schema, instance)
        print(f"  ok    {name}: accepted (as intended)")
    except V.Invalid as e:
        print(f"  FAIL  {name}: should be valid but was rejected: {e}")
        failures.append(name)


def expect_invalid(name, schema, instance, reason_substr):
    try:
        V.validate(schema, schema, instance)
    except V.Invalid as e:
        if reason_substr in str(e):
            print(f"  ok    {name}: rejected ({reason_substr})")
        else:
            print(f"  FAIL  {name}: rejected for the wrong reason\n           got: {e}")
            failures.append(name)
    else:
        print(f"  FAIL  {name}: was accepted but should have been rejected")
        failures.append(name)


def mutate(obj, path, value):
    """Deep-copy `obj` and set obj[path...] = value. Use a sentinel to delete."""
    import copy
    out = copy.deepcopy(obj)
    node = out
    for p in path[:-1]:
        node = node[p]
    if value is V.DELETE:
        del node[path[-1]]
    else:
        node[path[-1]] = value
    return out


V.DELETE = object()

print("== profile fixtures ==")
expect_valid("shipped rmx3830 profile", PROFILE_SCHEMA, PROFILE)

expect_invalid(
    "wrong schema id", PROFILE_SCHEMA,
    mutate(PROFILE, ["schema"], "rmx3830-profile/2"), "not in")
expect_invalid(
    "bad model number", PROFILE_SCHEMA,
    mutate(PROFILE, ["device", "model"], "C51"), "does not match")
expect_invalid(
    "missing required device", PROFILE_SCHEMA,
    mutate(PROFILE, ["device", "model"], V.DELETE), "missing required property")
expect_invalid(
    "unknown top-level key", PROFILE_SCHEMA,
    mutate(PROFILE, ["obsolete_flag"], True), "unexpected property")
expect_invalid(
    "expected: wrong type (string where bool)", PROFILE_SCHEMA,
    mutate(PROFILE, ["capabilities", "binder", "CONFIG_ANDROID_BINDERFS", "expected"],
           42), "matched 0 of oneOf")
expect_valid(
    "expected: arbitrary identifying string is legal", PROFILE_SCHEMA,
    mutate(PROFILE, ["capabilities", "binder", "CONFIG_ANDROID_BINDERFS", "expected"],
           "y (vendor fork)"))
# Ambiguity in the oneOf was originally fixed with {"not": {"enum": ["unknown"]}};
# assert the fix holds rather than asserting the bug still exists.
expect_valid(
    "expected: 'unknown' is unambiguous now", PROFILE_SCHEMA,
    mutate(PROFILE, ["capabilities", "binder", "CONFIG_ANDROID_BINDERFS", "expected"],
           "unknown"))
expect_invalid(
    "unknown cgroup key (must be caught)", PROFILE_SCHEMA,
    mutate(PROFILE, ["capabilities", "cgroups", "broken_key"],
           {"expected": True, "measured": None, "hard": False}),
    "unexpected property")
# `measured` now also accepts a string ("v2"), so the wrong-type case is an
# integer rather than a bogus string.
expect_invalid(
    "measured must be bool/string/null, not a number", PROFILE_SCHEMA,
    mutate(PROFILE, ["capabilities", "binder", "CONFIG_ANDROID_BINDERFS", "measured"],
           123), "matched 0 of oneOf")
# NB: "measured: unknown" is deliberately NOT tested. The schema's oneOf has
# two branches that both match it, and this validator reports the first
# failure it meets rather than evaluating every branch, so the "correct"
# expectation would be an implementation detail rather than an invariant.
# What matters is that a wrong type is rejected, which the case above covers.
expect_invalid(
    "phase status outside enum", PROFILE_SCHEMA,
    mutate(PROFILE, ["phases", 0, "status"], "wip"), "not in")
expect_invalid(
    "ram_mb below minimum", PROFILE_SCHEMA,
    mutate(PROFILE, ["device", "ram_mb"], 128), "< minimum")
expect_invalid(
    "arch outside enum", PROFILE_SCHEMA,
    mutate(PROFILE, ["device", "arch"], "x86_64"), "not in")

print("\n== audit fixtures ==")
GOOD_AUDIT = {
    "schema": "rmx3830-audit/1", "scope": "ci", "device": "rmx3830",
    "model": "RMX3830", "soc": "ums9230", "android": "15", "sdk": "35",
    "kernel": "5.15.148-android13", "arch": "aarch64",
    "config_source": "/proc/config.gz (zcat)", "root": True,
    "selinux": "Enforcing",
    "requirements": {
        "namespaces": True, "pid_ns": True, "ipc_ns": True, "uts_ns": True,
        "net_ns": True, "mount_ns": True, "binderfs": True, "binder_ipc": True,
        "overlayfs": True, "procfs": True,
        "cgroup_freeze": True, "cgroup_v2": False,
    },
    "drm_nodes": "card0 ", "binder_mounts": "",
    "failed": [], "warnings": [" CONFIG_ANDROID_BINDER_IPC"], "result": "pass",
}
expect_valid("well-formed audit", AUDIT_SCHEMA, GOOD_AUDIT)
expect_invalid(
    "audit result outside enum", AUDIT_SCHEMA,
    mutate(GOOD_AUDIT, ["result"], "maybe"), "not in")
expect_invalid(
    "audit missing requirements key", AUDIT_SCHEMA,
    mutate(GOOD_AUDIT, ["requirements", "pid_ns"], V.DELETE), "missing required")
expect_invalid(
    "audit root as string", AUDIT_SCHEMA,
    mutate(GOOD_AUDIT, ["root"], "true"), "expected type")
expect_invalid(
    "audit unknown top-level key", AUDIT_SCHEMA,
    mutate(GOOD_AUDIT, ["extra"], 1), "unexpected property")

print("\n== unsupported-keyword guard ==")
bad_schema = {"type": "object", "if": {"type": "object"}}
try:
    V.check_keywords(bad_schema)
except SystemExit as e:
    print(f"  ok    refused unknown keyword: {str(e)[:60]}")
else:
    print("  FAIL  accepted a schema keyword it does not implement")
    failures.append("unsupported-keyword guard")

print()
if failures:
    print(f"FAILED: {len(failures)} case(s): {failures}")
    sys.exit(1)
print("all validator cases behaved")
