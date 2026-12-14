# Status: what exists, what's missing

A blunt inventory. The point is that you can tell at a glance what will run and
what will not.

## Built and tested

| Component | State | How it's tested |
|---|---|---|
| `bin/check_kernel.sh` | works | `bin/test_audit.py` — 17 invariants incl. the 3 shipped bugs |
| `bin/setup_guest.sh` | written, **never run as root** | dry-run; guards tested by `bin/test_guards.sh` (23 cases) |
| `bin/container_ctl.sh` | written, **never entered a guest** | `status` runs live; `enter`/`return` untested end-to-end |
| `src/key_watcher.c` | works | `bin/test_keywatcher.py` — 6 functional cases on a synthetic evdev FIFO |
| `bin/make_layout.sh` | works | syntax + logic reviewed |
| `config/*.yml`, `*.json` | valid | schemas + validator self-tests |
| `docs/` | written | link/anchor resolution |

## Measured on the device while developing

From an **unprivileged** shell, which is all I have:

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

### 3. `pivot_root` — currently `chroot`
`container_ctl.sh enter` uses `chroot`, not `pivot_root`. That is weaker: the
old root stays mounted inside the guest's namespace and is reachable through
open fds. A proper `pivot_root` needs the static helper (same place
`key_watcher` lives). Not done because it needs item 1 and 2 to test.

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
- `key_watcher` needs a static cross-build (`bin/build.sh`) — no
  `aarch64-linux-gnu-gcc` available in this environment
- no `docs/sessions/` records yet
- the `NOTICE` credits prior art but this repo has no upstream commits

## Honest summary

The **safety and measurement** layers are done and tested — which is the part
that stops a guest eating your `/data`, and the part most such projects skip.

The **boot path** is written but has never booted anything, because booting
needs root, an image, and a kernel measurement, and I have none of the three.
Treat `enter` as untested code.
