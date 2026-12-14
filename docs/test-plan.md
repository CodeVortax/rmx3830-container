# Test plan

Phases are gates, not a schedule. A phase is entered only when the previous
one's exit criteria have been met **on hardware**, and each criterion is
something you can check, not something you feel.

The phases live in machine-readable form in
[`config/devices/rmx3830.yml`](../config/devices/rmx3830.yml) under `phases:`,
and CI cross-checks that every hard capability the profile claims is actually
measurable by the audit. Keep both in step.

---

## Preconditions (all phases)

Do these before phase 1. They are not optional.

- [ ] Full off-device backup of accounts and photos. **Not** to the same device.
- [ ] Screen lock removed: Settings › Security › Screen lock › None or Swipe.
      No PIN, pattern, password, fingerprint or face.
- [ ] Root confirmed working across a reboot.
- [ ] ≥ 8 GB free on `/data`.
- [ ] `bin/check_kernel.sh` run and its JSON committed to
      `config/devices/rmx3830.audit.json` (see below).

Recording the audit:

```sh
adb shell su -c 'sh /data/local/tmp/check_kernel.sh --json' > audit.txt
# extract the block between >>>JSON-BEGIN and >>>JSON-END
python3 bin/validate.py config/audit.schema.json audit.json
```

Then correct `config/devices/rmx3830.yml`: every `measured: null` that the
audit answers, gets the answer. Where `expected` disagrees with `measured`, the
**audit wins** and `expected` is corrected — it is not an argument to be won.

---

## Phase 0 — audit

**Status:** in progress.

**Entry:** phone is on the bench, root works.

**Exit criteria:**

- [ ] `check_kernel.sh --json` produces schema-valid JSON.
- [ ] Every `hard: true` capability in the profile has a non-null `measured`.
- [ ] `cgroup_version` is recorded (v1 or v2), not `unknown`.
- [ ] `unshare --help` is recorded verbatim in the profile's `tooling.unshare`.
- [ ] `magiskpolicy` presence recorded.
- [ ] `selinux.expected` corrected to what `getenforce` actually says.

**If a hard requirement fails here,** stop and reassess. Specifically:

- No binderfs → Flavour B is out of reach without a custom kernel. Decide
  whether that ends the project before writing boot code.
- No `magiskpolicy` on an enforcing host → same conclusion.

---

## Phase 1 — headless guest (Flavour A)

**Status:** blocked on phase 0.

The goal is *not* a usable system. It is: a second Android `init` runs in its
own namespaces on the host's kernel, with an isolated binder, and can be
cleanly killed without touching the host.

**Entry:** phase 0 exit criteria met.

**Steps:**

1. `setup_guest.sh` with a known-good aarch64 GSI `system.img`.
2. Boot the guest's `/system/bin/init` in the namespace set.
3. `nsenter` into the guest and inspect `/proc`, `/dev/binderfs`, mounts.
4. Return: kill namespace, unmount, confirm the host is intact.

**Exit criteria:**

- [ ] Guest `init` reaches PID 1 and stays up 60 s.
- [ ] `cat /proc/version` **inside** the guest shows the host kernel version
      (proves sharing, not a second kernel).
- [ ] `ls -l /dev/binder` inside the guest points at the guest's own
      `binderfs`, and `ls -l /dev/binder*` on the **host** is unchanged.
- [ ] Host `/proc/mounts` shows no guest path after return.
- [ ] `kill -9` on the guest's PID 1 leaves the host's `zygote` and
      `system_server` untouched (`getprop init.svc.zygote` still `running`).
- [ ] Host free memory after return is within 50 MB of before the run.
- [ ] `/data` checksum of a known file is unchanged after the run.

That last one is not paranoia: it is the check that R3 has not happened.

---

## Phase 2 — display handoff (Flavour B, display only)

**Status:** blocked on phase 1.

**Entry:** phase 1 clean, exited at least three times in a row.

**Steps:**

1. `stop surfaceflinger` on the host; confirm `/dev/dri/card0` is free
   (`fuser`/`/proc/*/fd` scan — `lsof` is usually absent).
2. Guest starts its `SurfaceFlinger` with the DRM node bind-mounted in.
3. Confirm something renders (a solid-colour test or boot animation).

**Exit criteria:**

- [ ] Host `SurfaceFlinger` releases DRM without a reboot.
- [ ] Guest `SurfaceFlinger` starts and does not exit within 30 s.
- [ ] A frame reaches the panel (screenshot via the guest's own
      `screencap`, or visually).
- [ ] Return restores the host `SurfaceFlinger` and the panel.

**Expected outcome: failure here is likely.** See
[risks.md](risks.md#r1--unisoc-vendor-hals-refuse-a-guest-hwservicemanager-high).
If the guest `SurfaceFlinger` dies on a vendor allocator or composer call,
that is the predicted failure, not a new problem.

---

## Phase 3 — GUI guest and the escape hatch

**Status:** blocked on phase 2.

**Entry:** phase 2 passing.

**Steps:**

1. Guest boots to a home screen.
2. `key_watcher.c` installed and reading the volume keys.
3. Trigger the 3-second hold; confirm clean return.
4. Deliberately hang the guest (`kill -STOP` its `system_server`), then
   trigger the escape hatch. **This is the test that matters** — an escape
   hatch that only works when the guest is healthy is not an escape hatch.

**Exit criteria:**

- [ ] Guest home screen reached.
- [ ] Hold escapes to the host within 5 s, with the host `SurfaceFlinger`
      restored and cgroups unfrozen.
- [ ] Hold escapes even when the guest framework is `SIGSTOP`ped.
- [ ] Three consecutive enter/return cycles with no memory growth above
      100 MB on either side.

---

## Recording results

Each run appends to `docs/sessions/<date>.md`: the phase, the criteria that
passed, the ones that failed, and the audit JSON hash. Same shape as OneOS's
session logs so the two projects' reports can be compared directly.

Do not record a phase as passing without every criterion ticked. A phase that
"mostly passed" is a phase that has not passed, and the gates above exist
because phase 2's failures are almost always a phase 1 problem that was
skipped.
