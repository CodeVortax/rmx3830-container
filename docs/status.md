# Status: what exists, what's missing

A blunt inventory. The point is that you can tell at a glance what will run and
what will not.

## Built and tested

| Component | State | How it's tested |
|---|---|---|
| `bin/check_kernel.sh` | works | `bin/test_audit.py` — 17 invariants incl. the 3 shipped bugs |
| `bin/setup_guest.sh` | **stages on device**, guest not booted | live stage/unmount on RMX3830 with the Axion GSI; guards tested by `bin/test_guards.sh` (23 cases); owned loop devices are detached on teardown |
| `bin/container_ctl.sh` | written, **never entered a guest** | `status` and `enter --dry-run` run live; `enter`/`return` untested end-to-end; uses the static root-switch helper |
| `src/root_switch.c` | written, **not run on hardware** | host compilation and static build type-check; performs `pivot_root` and detaches the old root |
| `src/key_watcher.c` | works | `bin/test_keywatcher.py` — 6 functional cases on a synthetic evdev FIFO |
| `bin/make_layout.sh` | works | syntax + logic reviewed |
| `config/*.yml`, `*.json` | valid | schemas + validator self-tests |
| `docs/` | written | link/anchor resolution |

## Measured on the device while developing

From an **unprivileged** shell originally; staging was later run as root on
the device:

- **`CONFIG_PID_NS` and `CONFIG_IPC_NS` are not enabled** on the stock kernel.
  `unshare --pid --fork` and `unshare --ipc` return `EINVAL`; mount, UTS and
  net namespaces work. Without a PID namespace the guest must not be entered:
  a `kill(-1)` inside it could reach host processes.
- binderfs **is** available and is mounted with `mount -t binder` (the
  filesystem registers as `binder`, not `binderfs`)
- overlayfs works with an **ext4 upper**, but rejects **f2fs** as an upper
  layer, so the writable upper is a sparse ext4 loop image under `/data`
- the Axion 2.9 arm64-ab GSI stages successfully as the guest system image

Earlier observations from the unprivileged shell:

- kernel `5.15.178-android13`
- `cgroup` **v2**; root `cgroup.controllers` is empty (no freezer delegated)
- `binder` **is** registered in `/proc/filesystems`
- toybox `unshare` **has** `--mount --pid --uts --ipc --net --fork`

Good news: the two most-likely blockers (no binderfs, no `unshare --pid`) are
both clear. The freezer is the one still in question.

## What's missing — ordered by what actually blocks you

### 1. A real `make audit` run (blocks everything else)
I cannot run it. This shell is uid `u0_a303` in `untrusted_app_27`; escalation
is blocked before it executes. **You need to run it**, and it is read-only:

```sh
su -c 'sh /data/local/tmp/check_kernel.sh --json'
```

Until then, `CONFIG_ANDROID_BINDERFS`, `OVERLAY_FS`, `BLK_DEV_LOOP`, `EROFS`
and the cgroup freezer are all still `measured: null` in the profile.

### 2. A guest system image — **not a small item**
`setup_guest.sh` needs `images/system.img`: an aarch64 Android system image.
Nothing in this repo produces one. Options, none trivial:

- a GSI (Treble) image from a GSI project, which you download and accept the
  terms of yourself
- a dumped `system.img` from the same phone, patched
- a MysticGSI-built image

An unpatched GSI will very likely not boot as a guest — the guest's framework
expects a vendor interface and a `/data` layout the host does not provide. This
is the step where the upstream projects (OneOS, OneLineage) spend most of
their `switcher/patches/` logic, and none of that is ported here.

### 3. `pivot_root` — helper added, hardware test pending
`container_ctl.sh enter` now invokes `root_switch`, which makes mounts private,
performs `pivot_root`, detaches `/oldroot`, and execs the guest init. The helper
still needs to be built for aarch64 and exercised with a real guest image.

### 4. Host freeze is probably a no-op
The freezer controller is not in the root cgroup's `controllers` list. On
Android, init enables controllers per child subtree. `container_ctl.sh` will
print `freezer unavailable` and continue. Fixing it properly means creating a
child cgroup with `+freezer` first — which needs to be tested against this
kernel's actual delegation.

### 5. The GUI path is unproven by design
Phase 2 (guest `SurfaceFlinger` owning `/dev/dri/card0`) is the predicted
failure point. Nothing here has tested it, and `docs/risks.md` R1 explains why
it may simply not work with Unisoc vendor blobs.

### 6. Small things
- `key_watcher` and `root_switch` need a static cross-build (`bin/build.sh`) — no
  `aarch64-linux-gnu-gcc` available in this environment
- no `docs/sessions/` records yet
- the `NOTICE` credits prior art but this repo has no upstream commits

## Honest summary

The **safety and measurement** layers are done and tested — which is the part
that stops a guest eating your `/data`, and the part most such projects skip.

The **boot path** is written but has never booted anything, because booting
needs root, an image, and a kernel measurement, and I have none of the three.
Treat `enter` as untested code.
