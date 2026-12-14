# On-device layout

Target: Realme C51 (RMX3830), Unisoc T612 (`ums9230`), 4 GB RAM, Android 15 host.
Method: namespaces + binderfs + overlayfs, guest runs on the *host's* 5.15 kernel.

This document covers the tree the container builds **on the phone** and the
invariants that keep it from damaging the host. For the repository's own
layout see the [README](../README.md); for how the pieces fit together see
[architecture.md](architecture.md).

**Status: phase 0.** `bin/check_kernel.sh` exists. `setup_guest.sh` and
`key_watcher.c` are deliberately unwritten until the audit output is in —
several of the design's assumptions are Unisoc-specific and guessing at them
would waste time and battery.

---

## Toolchain note (read before anything else)

Do **not** build native helpers for this with `aarch64-linux-android` (the NDK).
`pivot_root(2)`, `setns(2)`, `unshare(2)`, `mount(2)` are Linux syscalls with no
bionic wrapper, and a bionic binary links `libc.so`, which does not exist
inside a guest whose `/system` is the overlay (it lives under
`/apex/com.android.runtime`, which only the *host* namespace has). The helpers
must be **static glibc**:

```
aarch64-linux-gnu-gcc -static -O2 -nostdlib -o key_watcher key_watcher.c ...
```

i.e. an `aarch64-linux-gnu` cross toolchain, or Termux's `pkg install
gcc-aarch64-linux-gnu` (Termux gcc targets bionic — check this first, it may
not be usable and the build then has to happen on the PC).

---

## Step 1 — audit (do this now)

```
adb push bin/check_kernel.sh /data/local/tmp/
adb shell su -c 'sh /data/local/tmp/check_kernel.sh --json' | tee audit.txt
```

or, entirely on the phone, copy `bin/check_kernel.sh` into whatever `su` shell
you use and run `sh check_kernel.sh --json | tee audit.txt`.

It is read-only: it mounts nothing, freezes nothing, writes only
`/data/local/tmp/oneos-audit/`.

### What the verdicts mean

| Section | Verdict is | Consequence for the design |
|---|---|---|
| Namespaces | hard | any missing one kills the whole approach; a live `unshare` failure with `CONFIG=y` means seccomp/SELinux, not the kernel |
| `CONFIG_ANDROID_BINDERFS` | hard | without it the guest `servicemanager` collides with the host's `/dev/binder` and the guest framework cannot start |
| `CONFIG_OVERLAY_FS` | hard | without it the guest `system.img` cannot be mounted rw over a ro lower layer |
| cgroups / freezer | soft | without the freezer you still can `stop surfaceflinger`, you just cannot freeze the host's app processes |
| SELinux | hard | a `setenforce 0` host is easy; an enforcing host needs a policy patch (needs `magiskpolicy`) |
| `/dev/dri` | hard | the guest cannot bring up `SurfaceFlinger` without a DRM node, and Unisoc `sprd` display HALs are the realistic blocker |

### Expected trouble spots on this specific SoC

None of these are guesses I am willing to build on, which is the point of the
audit — but these are the ones to look at first in the output:

1. **`CONFIG_ANDROID_BINDERFS`.** Unisoc's BSP kernels are AOSP-derived but
   vendors routinely trim this. If it is a module, it must be `insmod`-ed and
   the `.ko` has to match the running kernel exactly.
2. **toybox `unshare`.** Realme's toybox is usually built without `--pid` and
   `--fork`. If so a small static helper replaces it.
3. **Unisoc display HALs.** `libgralloc`, `libhwcomposer` and the `sprd`
   `gralloc`/`vulkan` blobs are 32-bit-process-adjacent and tightly versioned
   to Realme UI. Even with DRM/`/dev/dri` handed over, the guest's own
   `hwservicemanager` will bind to the *host's* vendor services for those and
   may simply refuse. This is the single most likely reason a full GUI boot
   fails while a headless guest works.
4. **4 GB RAM.** Host + guest frameworks simultaneously is optimistic. The
   freezer helps, but a guest `system_server` + `zygote` + `SurfaceFlinger` is
   ~800 MB–1.2 GB on its own.

---

## Step 2 — directory layout

Fixed now, created by `setup_guest.sh` in step 2, not by this doc. Everything
lives on `/data` (not `/data/local/tmp`, which Android's `system_cleanup` wipes
on `init` restarting).

```
/data/local/oneos/            (or /data/adb/oneos — root-only, adb cannot read it)
├── images/
│   ├── system.img              # guest ARM64 system image (ext4 or erofs)
│   ├── system.img.sha256       # sidecar; setup refuses a mismatch
│   └── vendor/                 # optional guest vendor.img, if the host's is unusable
├── guest/
│   ├── system/                 # loop mountpoint of system.img (the lowerdir)
│   └── data/                   # the guest's /data; bind-mounted, never /data itself
├── overlay/main/
│   ├── upper.img               # sparse ext4 image: overlay rejects f2fs upper
│   ├── upperfs/                # mountpoint for upper.img
│   │   ├── upper/              # writable overlay upperdir
│   │   └── work/               # overlay workdir (same fs as upper)
│   └── merged/                 # the overlay before pivot
├── rootfs/                     # what pivot_root() switches to
├── runtime/
│   └── run/                    # guest.pid, guest.ns, state, lock
├── logs/
│   └── session-<ts>.log        # same shape as OneOS's session logs
├── tmp/
└── scripts/                    # deployed copies of the session scripts
```

`make_layout.sh` creates this tree and nothing else: no mounts, no files
written into it, and it refuses to run if a mount is still live inside it.

The `runtime/run/` contents, once sessions exist:

| File | What it holds |
|---|---|
| `guest.pid` | guest `init`'s pid |
| `guest.ns` | `setns`-able namespace fds for cleanup |
| `state` | `idle` \| `prepared` \| `running` \| `returning` |
| `lock` | `flock` target, one session at a time |

Invariants:

- `upper/` and `work/` must share one filesystem. They live inside the ext4
  `upperfs` mount because this kernel's overlayfs rejects f2fs as upper.
- `rootfs/` and `overlay/main/merged/` are mountpoints. `umount -R` before
  anything is deleted, or you delete the host's `/data` from under the overlay.
- The guest never sees `/data` itself. `guest/data/` is what gets bind-mounted
  there: OneOS's own README records a guest reaching the host's `/data` and
  deleting a user's photos. A `MS_BIND|MS_REC` into a *subdirectory only*, plus
  SELinux context checks, before boot.
- `runtime/run/guest.ns` holds `setns`-able fds. They stay valid only while the
  guest's PID 1 lives, so cleanup must read them before killing.
- Prefer `/data/adb/oneos` over `/data/local/oneos` if you care that `adb
  shell` (uid 2000, in the `shell` domain) can read the tree. `/data/adb` is
  root-only by policy.

---

## Not started (blocked on the audit output)

- `setup_guest.sh` — the loop-device vs. `mount -o loop` vs. extracting-erofs
  question depends on whether `CONFIG_BLK_DEV_LOOP` and `erofs` are present.
- `key_watcher.c` — depends on how `/dev/input/event*` is exposed and whether
  the host's InputFlinger holds the device open exclusively.
- `container_ctl.sh` — depends on cgroup v1 vs v2 (the freezer interface is
  completely different between them).

Paste the audit output and these three get written. Their phase gates are in
[test-plan.md](test-plan.md); what can go wrong is in [risks.md](risks.md).
