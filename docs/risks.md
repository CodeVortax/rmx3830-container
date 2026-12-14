# Risks

Honest assessment, worst first. This document exists so that when something
breaks you know whether it was predicted, and what the escape route was.

Nothing here is theoretical hand-waving: each entry names the mechanism.

---

## R1 — Unisoc vendor HALs refuse a guest hwservicemanager (HIGH)

**What happens.** The guest boots, `init` runs, `zygote` starts, then
`SurfaceFlinger` or `hwservicemanager` dies, or the screen stays black. Logs
show a HAL failing to register or a client failing after `getService`.

**Why.** In Flavour B the guest's `hwservicemanager` binds vendor services —
`android.hardware.graphics.allocator`, `composer`, `sensors`, `audio` — that
are served by **the host's** Unisoc blobs. Those blobs are built for Realme UI
15 specifically: fixed interface versions, fixed `hwservicemanager` instance
names, sometimes 32-bit-only processes. A guest built from a different Android
release asks for an interface version the blob does not implement.

**Why it is expected, not surprising.** This is exactly the class of problem
OneOS documents per-Galaxy-model in `docs/compatibility.md`, and Samsung's
vendor interface is *more* standardised than a Unisoc BSP's.

**Mitigation.** Flavour A first. Prove the whole namespace/binder/overlay
stack headless, where vendor blobs are not involved. Only then attempt the
display handoff, and expect to spend most of the effort here.

**Escape route.** If Flavour B never works, Flavour A still gives you a second
Android userspace on real hardware with real networking — a genuine result,
just not a GUI one.

---

## R2 — `CONFIG_ANDROID_BINDERFS` absent or module-only (HIGH)

**What happens.** The guest framework starts and immediately dies; the guest
`servicemanager` claims the host's binder context manager or fails to become
one.

**Why.** Vendor kernels trim binderfs. If it is a module, `insmod` needs a
`.ko` built for this exact `uname -r`, which Realme does not ship.

**Mitigation.** The audit measures this first. If absent, the only options are
a custom kernel (out of scope, and it needs an unlocked bootloader and a
matching source tree) or giving up on Flavour B.

**Detection.** `grep binder /proc/filesystems` — the audit does this and also
distinguishes "compiled in but not registered" from "not compiled".

---

## R3 — Fatally corrupting host `/data` (HIGH, irreversible)

**What happens.** Photos, app data, or the whole `/data` gone.

**Why.** Three specific mechanisms, all avoidable:

1. **Unscoped `/data` bind.** `mount --bind /data rootfs/data` gives the guest
   write access to the host's real `/data`. OneOS's README records that a
   guest did exactly this during development and deleted a user's photos and
   app data. The bind **must** be a subdirectory: `/data/local/oneos/data`.
2. **`rm -rf` on a live mountpoint.** `rm -rf /data/local/oneos/rootfs` while
   the overlay is mounted deletes through to the upperdir's real location. Must
   be `umount -R` first.
3. **A `kill(-1, ...)` from a guest that is not in its own PID namespace.**
   Without `CLONE_NEWPID` the guest's init is not PID 1 and its signals reach
   the host.

**Mitigation.** All three are invariants in
[architecture.md](architecture.md#the-boot-sequence-phase-1-headless). They
get enforced in `setup_guest.sh` before it is allowed to do anything at all:
refuse to run if `/data/local/oneos` is not a mountpoint-scoped dir, refuse if
`rootfs/data` is a bind of `/data`, and never `rm` a path that `mountpoint -q`
says is mounted.

---

## R4 — Losing the screen lock and needing a factory reset (HIGH)

**What happens.** The guest takes over the lock-screen hardware slot
(`weaver`/`gatekeeper`) or the host cannot accept the user's PIN after a failed
switch, and the phone will only boot to a locked, unusable state.

**Why.** OneOS's README records this happening to a guest during development;
it needed a factory reset. The mechanism is a guest writing to the host's
`weaver` HAL state.

**Mitigation.** Remove the screen lock before any switching is attempted.
This is not optional and not a suggestion — it is the difference between a
recoverable mistake and a stolen photo library. Phase gates in
[test-plan.md](test-plan.md) require it.

---

## R5 — Out of memory at 4 GB (MEDIUM-ish, degraded not fatal)

**What happens.** The host's LMKD starts killing the guest, or the guest never
finishes booting, or the phone becomes unusably slow.

**Why.** A guest `system_server` + `zygote` + `SurfaceFlinger` is roughly
800 MB–1.2 GB. The host framework alone is ~1.2 GB on a 4 GB Realme. There is
not much left.

**Mitigation.** Freeze non-essential host cgroups (`cgroup.freeze`) and stop
the host `SurfaceFlinger` before starting the guest. This is why the freezer
being available matters; without it, only the SF stop happens and the budget
is tighter.

**Escape route.** Headless guest: much smaller, since there is no guest
`SurfaceFlinger` and no GUI stack.

---

## R6 — `unshare --pid` unavailable in toybox (MEDIUM, easy to work around)

**What happens.** The boot script cannot create a PID namespace.

**Why.** Realme's toybox is frequently built without `--pid`/`--fork`.

**Mitigation.** The audit reports `unshare --help`. If the flags are missing,
a small static glibc helper does the `unshare`/`pivot_root`/`exec` sequence
directly — which is cleaner anyway, because it can also hold the namespace fds
and do a controlled shutdown.

---

## R7 — SELinux blocks `exec` of a foreign binary (MEDIUM)

**What happens.** Everything mounts, then `execve` returns `EACCES`.

**Why.** The guest init inherits the host's SELinux domain and its file
contexts do not exist in the policy, especially for a binary under
`/data/local/oneos`.

**Mitigation.** Requires `magiskpolicy` (or `supolicy`). The audit checks for
it and reports its absence as a hard failure, because without it the only route
is a permissive host — which on a Realme with a locked bootloader you may not
be able to set persistently.

---

## R8 — Losing root on reboot (LOW, annoying)

**What happens.** After a failed switch and a reboot, root does not come back
and the phone is stuck in the guest or in a half-switched state with no way to
clean up.

**Mitigation.** The return path must be committed to disk (`run/state`) before
each step, so a reboot can be detected on next root. OneOS solves this with
`backdownload` (Samsung Download Mode). **Unisoc/Realme has no equivalent**,
which makes this project strictly riskier than OneOS on the recovery side.

---

## R9 — The build itself (LOW)

Cross-compiling static glibc binaries for Android, and the fact that this
repo's own CI cannot run a real audit (no Unisoc kernel on GitHub's runners).

**Mitigation.** The audit is a *device* step; CI only proves the script's
control flow and the configs' schemas. That limitation is stated in the
workflow comments rather than papered over.

---

## Things that are NOT risks, despite looking like it

- **`CONFIG_USER_NS` missing.** We do not use user namespaces.
- **No `CONFIG_ASHMEM`.** 5.15 guests use `memfd_create`.
- **Toybox `mount` lacking `-o loop`.** We use `losetup` + `mount` separately,
  or extract the image — decided by the audit.
