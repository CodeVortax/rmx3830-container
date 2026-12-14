# rmx3830-container

Run a second Android userspace inside Linux namespaces on a **Realme C51
(RMX3830, Unisoc T612)**, sharing the host's 5.15 kernel — no reboot, no
flashing. Modelled on [OneOS](https://github.com/fahadalijaved/OneOS) and
[OneLineage](https://github.com/WeWaffles/OneLineage), both of which do this
for Samsung devices. This repository is a port attempt to Unisoc, and it
starts where those projects start: by measuring the kernel.

**Status: phase 0 — audit.** Nothing boots yet, on purpose. The three scripts
that would do the real work (`setup_guest.sh`, `key_watcher.c`,
`container_ctl.sh`) are blocked on a real audit run from the target device;
several of the design's assumptions are Unisoc-specific and guessing at them
would waste your time and your battery.

## Quick start

```sh
# on the phone, or over adb
adb push bin/check_kernel.sh /data/local/tmp/
adb shell su -c 'sh /data/local/tmp/check_kernel.sh --json' | tee audit.txt
```

## Android controller app

The repository now includes a first controller app under [`android/`](android/).
It is based on the lightweight Java/AAPT approach used by OneLineage, while
using this project's RMX3830-specific scripts and safety checks. It provides a
launcher UI for root detection, audit, layout preparation, staging, status,
enter, return, and unmount. Build it on a machine with a JDK and Android SDK:

```sh
ANDROID_SDK_ROOT=/path/to/android-sdk android/build_apk.sh
adb install -r out/RMX3830-Container.apk
```

The app is a controller, not an image builder. A rooted phone and compatible
guest `system.img` are still required; entering the guest remains experimental.

Read-only: it mounts nothing, freezes nothing, kills nothing. It writes only
`/data/local/tmp/oneos-audit/`.

Exit status `0` means every hard requirement is present. `1` means at least
one is missing — the summary section names them.

## What the audit answers

| Question | Why it decides the design |
|---|---|
| `CONFIG_ANDROID_BINDERFS` | Without it the guest's `servicemanager` shares `/dev/binder` with the host and the guest framework cannot start. This is the most likely blocker on a vendor-trimmed Unisoc kernel. |
| `CONFIG_NAMESPACES` + live `unshare` | Config symbols say the code was compiled; the live probe says the kernel will actually let you use it. A `y` with a refused `unshare` means seccomp/SELinux, a completely different fix. |
| `CONFIG_OVERLAY_FS` | The guest rootfs is a read-only `system.img` with a writable `upperdir` on `/data`. |
| cgroup v1 vs v2 | The freezer interface is different between them, and freezing the host is load-bearing on 4 GB. |
| SELinux mode | An enforcing host needs a policy patch before the guest can `exec`. |
| `/dev/dri`, `sprd`, `dma_heap` | The guest's `SurfaceFlinger` needs a display node, and Unisoc's vendor blobs are the realistic blocker for a GUI guest. |

## Repository layout

```
bin/
  check_kernel.sh       read-only capability audit; the entry point
  make_layout.sh        creates the on-device tree (dirs only, mounts nothing)
  setup_guest.sh        stages the rootfs: loop image, overlay, binds, binderfs
  container_ctl.sh      enter / return / status; the lifecycle controller
  guards.sh             the /data bind guards, shared and tested on their own
  build.sh              builds the static glibc helpers
  validate.py           draft-07 validator (no PyPI: rpds-py won't build in Termux)
  test_validate.py      proves the validator rejects bad config
  test_audit.py         proves the audit cannot emit malformed/misleading JSON
  test_audit_report.py  proves committed device reports are checked for lies
  test_guards.sh        proves the /data guards refuse what they must
  test_keywatcher.py    proves the volume-key hold fires exactly once
  check_audit_report.py validates an audit JSON committed from a phone
  yamlcheck.py          parses every .yml, including .github/ (os.walk, not glob)
  checklinks.py         resolves relative doc links and their anchors
src/
  key_watcher.c         the hardware escape hatch (static glibc)
config/
  devices/rmx3830.yml   expected-vs-measured device profile
  profile.schema.json   schema for the above
  audit.schema.json     schema for check_kernel.sh --json
docs/
  layout.md        on-device directory tree and its invariants
  architecture.md  how the switching is meant to work
  risks.md         what will probably break, and how to recover
  test-plan.md     phase gates, with exit criteria
```

`make check` runs everything CI runs. `make audit` runs the audit over adb and
writes `audit.json`. `bin/make_layout.sh` creates the on-device tree described
in [docs/layout.md](docs/layout.md) — it makes directories only.

## Why no `aarch64-linux-android`

The native helpers use `pivot_root(2)`, `setns(2)`, `unshare(2)` and
`mount(2)` — raw Linux syscalls with no bionic wrappers. More decisively, a
bionic binary links `libc.so`, which does not exist inside a guest whose
`/system` is the overlay; on the host it lives under `/apex/`. So the helpers
are built **static against glibc**:

```sh
aarch64-linux-gnu-gcc -static -O2 -nostdlib -o key_watcher key_watcher.c
```

## Safety

This class of project has destroyed data before. OneOS's own README records a
guest reaching the host's `/data` and deleting a user's photos, and a guest
taking over the lock-screen hardware slot so the host could not unlock. Assume
the same risks here, plus Unisoc-specific ones. Before phase 1:

- Back up everything off the device. Not to the device.
- **Remove the screen lock** (PIN/pattern/password/fingerprint/face). A
  boot-looping phone with a lock set may only be recoverable by a factory
  reset.
- Only on a phone you can afford to lose.

The `/data` bind guard is in `bin/guards.sh` and has its own tests
(`bin/test_guards.sh`), because a guard you only exercise during a real switch
is a guard you find out about after it has already failed.

## Honest status

[docs/status.md](docs/status.md) lists what is built and tested, what was
measured on the device, and what is still missing — including the two items
that block a first boot: a real `make audit` run, and a guest system image.

## License

Apache-2.0. See [NOTICE](NOTICE) for the projects this derives from.
