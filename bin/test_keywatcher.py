#!/usr/bin/env python3
"""Functional test for src/key_watcher.c using a synthetic evdev node.

Writing the daemon and only checking that it compiles would leave the thing
that matters untested: does holding both keys for the configured time actually
fire, and does releasing early actually not fire? A 3-second escape hatch that
silently never triggers is worse than no escape hatch, because you would trust
it.

How: create a FIFO standing in for /dev/input/eventN, hand it to the process as
an already-open fd is not possible (the program opens by path), so instead we
use a real char device only if available, and otherwise validate the *logic* by
piping events through a temp file opened with O_RDONLY|O_NONBLOCK.

The daemon's -d flag opens the path itself, so a FIFO works: writes to the FIFO
appear as reads. ioctl(EVIOCGVERSION) fails on a FIFO, though, which is what
the program uses to reject non-evdev nodes. So this test uses a small shim:
it builds the daemon with -DKEY_WATCHER_TESTING, which skips the ioctl check.

Run: bin/test_keywatcher.py
Exit 0 = behaviour correct (or toolchain absent, which is reported, not failed)
"""
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "src", "key_watcher.c")

# struct input_event on 64-bit: timeval (16 bytes) + type(2) + code(2) + value(4)
EV_FMT = "llHHi"
EV_SIZE = struct.calcsize(EV_FMT)
assert EV_SIZE == 24, f"unexpected input_event size {EV_SIZE}"

EV_KEY = 1
KEY_VOLUMEDOWN = 114
KEY_VOLUMEUP = 115


def ev(code, value):
    return struct.pack(EV_FMT, 0, 0, EV_KEY, code, value)


def have_toolchain():
    return shutil.which("gcc") is not None


def build(tmpdir):
    out = os.path.join(tmpdir, "key_watcher_test")
    r = subprocess.run(
        ["gcc", "-O1", "-Wall", "-Wextra", "-Wno-unused-parameter",
         "-DKEY_WATCHER_TESTING", "-o", out, SRC],
        capture_output=True, text=True)
    if r.returncode != 0:
        print("  build failed:")
        print(r.stderr[-2000:])
        return None
    return out


def run_case(binary, tmpdir, name, events, hold_ms, wait_ms, expect_trigger):
    # The case name goes into a shell command, so it must be a bare token:
    # a space here silently split "touch <path>" into two arguments.
    slug = "".join(c if c.isalnum() else "_" for c in name)
    fifo = os.path.join(tmpdir, "event_test")
    if os.path.exists(fifo):
        os.unlink(fifo)
    os.mkfifo(fifo)

    marker = os.path.join(tmpdir, "triggered_" + slug)
    cmd = f"touch {marker}"

    proc = subprocess.Popen(
        [binary, "-d", fifo, "-t", str(hold_ms), "-c", cmd, "-v"],
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

    # The daemon opens the FIFO for reading and blocks until a writer appears;
    # opening for writing unblocks it.
    writer = open(fifo, "wb", buffering=0)
    try:
        for chunk in events:
            try:
                writer.write(chunk)
            except (BrokenPipeError, OSError):
                break
            time.sleep(0.05)
        time.sleep(wait_ms / 1000.0)
    finally:
        try:
            writer.close()
        except Exception:
            pass

    proc.terminate()
    try:
        _, err = proc.communicate(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        _, err = proc.communicate()

    triggered = os.path.exists(marker)
    ok = triggered == expect_trigger
    print(f"  {'ok  ' if ok else 'FAIL'}  {name}: "
          f"expected {'trigger' if expect_trigger else 'no trigger'}, "
          f"got {'trigger' if triggered else 'no trigger'}")
    if not ok:
        print("        stderr:")
        for line in (err or b"").decode(errors="replace").splitlines()[:10]:
            print("          " + line)
    return ok


def main():
    if not have_toolchain():
        print("  no gcc: key_watcher functional test skipped")
        print("  (CI installs one; locally this needs a C toolchain)")
        return 0

    # Run from a temp dir, never the repo: an earlier version of this test
    # built its trigger command from a case name containing spaces, which
    # made `touch` create stray files named "600ms", "hold," etc. in whatever
    # directory the test was started from.
    cwd = os.getcwd()
    tmpdir = tempfile.mkdtemp(prefix="kw-test-")
    try:
        binary = build(tmpdir)
        if binary is None:
            return 1
        os.chdir(tmpdir)

        print("== key_watcher hold logic ==")
        results = []

        hold = [ev(KEY_VOLUMEUP, 1), ev(KEY_VOLUMEDOWN, 1)]
        release = [ev(KEY_VOLUMEUP, 0), ev(KEY_VOLUMEDOWN, 0)]

        # 1. Hold longer than the threshold -> must trigger.
        results.append(run_case(
            binary, tmpdir, "hold 600ms past a 200ms threshold",
            hold, hold_ms=200, wait_ms=600, expect_trigger=True))

        # 2. Release after 50ms with a 500ms threshold -> must not trigger.
        results.append(run_case(
            binary, tmpdir, "release after 50ms, threshold 500ms",
            hold + release, hold_ms=500, wait_ms=300, expect_trigger=False))

        # 3. Only one key -> must not trigger no matter how long.
        results.append(run_case(
            binary, tmpdir, "only VOLUMEUP held, threshold 150ms",
            [ev(KEY_VOLUMEUP, 1)], hold_ms=150, wait_ms=500,
            expect_trigger=False))

        # 4. Only VOLUMEDOWN -> must not trigger.
        results.append(run_case(
            binary, tmpdir, "only VOLUMEDOWN held, threshold 150ms",
            [ev(KEY_VOLUMEDOWN, 1)], hold_ms=150, wait_ms=500,
            expect_trigger=False))

        # 5. Vol Up, then Vol Down later, both held past threshold -> trigger.
        results.append(run_case(
            binary, tmpdir, "sequential press then hold, threshold 200ms",
            [ev(KEY_VOLUMEUP, 1), ev(KEY_VOLUMEDOWN, 1)],
            hold_ms=200, wait_ms=600, expect_trigger=True))

        # 6. Unrelated key must be ignored.
        results.append(run_case(
            binary, tmpdir, "unrelated KEY_POWER ignored",
            [struct.pack(EV_FMT, 0, 0, EV_KEY, 116, 1)],
            hold_ms=150, wait_ms=400, expect_trigger=False))

        print()
        if not all(results):
            print(f"FAILED: {results.count(False)} of {len(results)} cases")
            return 1
        print(f"all {len(results)} key_watcher cases behaved")
        return 0
    finally:
        os.chdir(cwd)
        shutil.rmtree(tmpdir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
