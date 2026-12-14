# Architecture

What the container is meant to do, and which kernel feature each piece leans
on. Everything here is *design*, not build instructions — see
[docs/test-plan.md](test-plan.md) for the order things get proven in.

## The idea

The host keeps running: its kernel, its vendor services, its radio. What gets
replaced is the *userspace framework* — `zygote`, `system_server`,
`SurfaceFlinger`, and everything downstream. The guest's framework is a
different Android system mounted from an image, isolated in its own mount, PID,
IPC, UTS and network namespaces, with its own `binderfs` instance so its binder
traffic never touches the host's.

This is the same trick LXC plays on desktops and OneOS plays on Galaxy
hardware. It is **not** DSU: nothing is written to `super`, no dynamic
partition is created, and the host system is not replaced — it is paused.

## Two flavours, and why we start with the easy one

| | Flavour A — framework swap | Flavour B — guest SF |
|---|---|---|
| Host SurfaceFlinger | stopped | stopped, DRM released |
| Guest SurfaceFlinger | **not started** | started, owns `/dev/dri/card0` |
| Guest visible how | console over the guest's own `adb`, or nothing | full GUI |
| Unisoc vendor blobs involved | no | **yes** — that's the risk |
| Realistic phase | 1 | 2–3 |

Flavour A proves every hard kernel requirement (binderfs, namespaces,
overlayfs, the mount dance, clean return) **without** touching the display
stack, which is where Unisoc makes this hard. It is the single highest-value
milestone and it needs nothing your audit does not already measure.

Flavour B is the version people actually want, and it is where this project
will probably get stuck — see [risks.md](risks.md), "vendor HALs".

## Namespace plan

```
unshare(CLONE_NEWNS | CLONE_NEWPID | CLONE_NEWIPC | CLONE_NEWUTS | CLONE_NEWNET)
```

| Namespace | Why |
|---|---|
| mount | guest's `/system`, `/vendor`, `/data`, `/dev` are its own view; host paths must not leak |
| pid | guest `init` becomes PID 1 and the whole tree can be killed as a unit; a guest `kill(-1, SIGKILL)` must not reach the host |
| ipc | the guest `servicemanager` and its clients keep private SysV/ashmem state |
| uts | guest hostname, so `adb`/logs are unambiguous |
| net | guest gets its own loopback; **not** sharing the host's `netd` |

`CLONE_NEWUSER` is **not** used. The guest runs as real root; mapping would
add complexity and most OEM kernels disable user namespaces anyway.

`CLONE_NEWCGROUP` is not used either — the guest is *in* a cgroup we create,
rather than re-rooted to a new cgroup tree.

## The boot sequence (phase 1, headless)

```
1. lock                     one session at a time (flock /data/local/oneos/run/lock)
2. prepare
   a. verify system.img against its sha256
   b. create a sparse ext4 upper.img on /data and mount it at upperfs/
      (this kernel's overlayfs rejects f2fs as an upper layer)
   c. mount system.img -> lower/     (loop, or extract — decided by the audit)
   d. mount -t overlay overlay -o lowerdir=lower,upperdir=upperfs/upper,workdir=upperfs/work rootfs/
   e. mount host /vendor,/odm + ro sysfs/proc into rootfs/
      mount a private tmpfs on rootfs/dev and copy in needed device nodes
   f. mount -t binder binder rootfs/dev/binderfs
      ln -s binderfs/binder      rootfs/dev/binder
      ln -s binderfs/hwbinder    rootfs/dev/hwbinder
      ln -s binderfs/vndbinder   rootfs/dev/vndbinder
   g. bind /data/local/oneos/data -> rootfs/data      (SUB-DIRECTORY ONLY)
3. enter
   unshare (above flags) -> static root_switch -> pivot_root(rootfs) -> detach
   old root -> exec guest /system/bin/init
4. return
   SIGKILL the guest PID namespace, umount -R in reverse, delete nothing
```

Invariants that break the host if violated:

- **Step 2g must bind a subdirectory.** Binding `/data` itself gives the guest
  write access to the host's `/data`, and OneOS's README records exactly that
  destroying a user's photos.
- **`umount -R rootfs/` before any `rm -rf`.** Otherwise the overlay's upperdir
  is the host's `/data` and you delete it.
- **Namespace fds in `run/guest.ns` are only valid while guest PID 1 lives.**
  Read them before killing, or you cannot `nsenter` in for cleanup.
- **`upper/` and `work/` must be the same filesystem.** overlayfs refuses a
  cross-device `workdir`, and the error message is unhelpful. On the RMX3830
  they live inside the ext4 `upperfs` image because f2fs is refused as upper.

## binders

The host typically has either `/dev/binder` as a char device or a single
`/dev/binderfs` already mounted by `init`. Either way, the guest must get its
**own** `binderfs` instance: binderfs allocates a fresh binder device per
mount, so guest `servicemanager` gets context manager status on a device the
host does not even have open. Sharing the host's is the failure mode where the
guest framework starts and then dies with no visible error.

`hwbinder` and `vndbinder` matter for Flavour B: the guest's
`hwservicemanager` will try to talk to vendor services (camera, display,
sensors) through `hwbinder`. On Unisoc those are the host's vendor blobs.

## Escaping back to the host

The guest owns the display in Flavour B, so there is no on-screen way to leave
it. Two mechanisms:

1. **Hardware keys.** A small static-glibc daemon reads `/dev/input/event*`
   for a 3-second hold of `KEY_VOLUMEUP` + `KEY_VOLUMEDOWN`, then runs the
   return sequence. This is the OneOS approach and the only one that works if
   the guest's framework hangs.
2. **A timer.** A watchdog that returns to the host if the guest has not
   checked in for N minutes. Cheap insurance against a hung guest that also
   ignores input.

The key watcher is written and tested. `key_watcher.c` depends on whether the host's
`InputFlinger` holds `/dev/input/event*` open exclusively, which the audit's
section 9 reports.

## What is deliberately out of scope

- **Radio/modem.** The guest gets no modem. Attempting it means sharing the
  host's RIL and the host's `qcril`/`sprd` HALs, which is its own research
  project.
- **Encryption.** No per-guest encryption; the guest `/data` is plaintext on
  the host's `/data`.
- **Multi-user.** One guest, one session.
- **Hardware video decode.** The host's codecs are vendor blobs.

## Relationship to the audit

The audit is not a formality. Two of these design choices are *contingent* on
it and will change:

- Steps 2c (loop vs extract) depends on `CONFIG_BLK_DEV_LOOP` and `erofs`.
- Step 3 (how to `unshare`) depends on whether toybox on this Realme build has
  `--pid`/`--fork`. If not, a static glibc helper replaces it.
- The freezer step depends on cgroup v1 vs v2, which have completely different
  interfaces.
