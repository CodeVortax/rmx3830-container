#!/system/bin/sh
# shellcheck disable=SC2012 # ls listings here are for humans, never parsed
# check_kernel.sh - read-only capability audit for the RMX3830 container project.
#
# Run on the device:   adb push check_kernel.sh /data/local/tmp/
#                      adb shell su -c 'sh /data/local/tmp/check_kernel.sh'
# Or in Termux:        su -c sh check_kernel.sh
#
# This script SOURCES nothing, mounts nothing, writes nothing outside its own
# out/ directory. Every check is a read. Safe to run on a locked/unprepared phone.
#
# Exit status: 0 = all hard requirements met, 1 = at least one hard
# requirement missing, 2 = could not run (no root).
#
# Machine-readable mode:  check_kernel.sh --json
#   Appends a single JSON object to the human output between the markers
#   >>>JSON-BEGIN and >>>JSON-END, so the human report stays readable and
#   tooling (and .github/workflows/audit.yml's validator) can parse it.
#   Set AUDIT_SCOPE to tag where the run came from, e.g. AUDIT_SCOPE=ci.

JSON_MODE=0
for a in "$@"; do
    case "$a" in
        --json)   JSON_MODE=1 ;;
        --help|-h)
            sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *)
            echo "check_kernel.sh: unknown argument: $a" >&2
            echo "usage: check_kernel.sh [--json] [--help]" >&2
            exit 2 ;;
    esac
done

AUDIT_SCOPE=${AUDIT_SCOPE:-device}
OUT=${OUT:-/data/local/tmp/oneos-audit}
mkdir -p "$OUT" 2>/dev/null

# ---------------------------------------------------------------- helpers ---
HAVE_ROOT=0
[ "$(id -u 2>/dev/null)" = "0" ] && HAVE_ROOT=1

FAILED=0     # hard requirement missing

# detect <name> <config-symbol>
# Prints OK / no / ? and records a hard failure when a required symbol is absent.
FAILED_LIST=""
WARN_LIST=""

sec() { printf '\n=== %s ===\n' "$1"; }

# verdict <status> <symbol> <what-it-is-for>
verdict() {
    case "$1" in
        OK)   printf '  [ OK ] %-34s %s\n' "$2" "$3" ;;
        no)   printf '  [MISS] %-34s %s\n' "$2" "$3"; FAILED=1
              FAILED_LIST="$FAILED_LIST $2" ;;
        '?')  printf '  [ ?? ] %-34s %s\n' "$2" "$3"; FAILED=1
              FAILED_LIST="$FAILED_LIST $2?" ;;
    esac
}

soft() {
    case "$1" in
        OK)   printf '  [ OK ] %-34s %s\n' "$2" "$3" ;;
        *)    printf '  [warn] %-34s %s\n' "$2" "$3"
              WARN_LIST="$WARN_LIST $2" ;;
    esac
}

# Read the kernel config once, however this device exposes it. Unisoc phones
# frequently ship with /proc/config.gz removed but leave the IKCONFIG data
# inside the boot image; if all three sources are empty we fall back to
# probing the live kernel instead of guessing from a config file.
CONFIG=""
CONFIG_SRC="none"

load_config() {
    if [ -r /proc/config.gz ]; then
        if command -v zcat >/dev/null 2>&1; then
            CONFIG=$(zcat /proc/config.gz 2>/dev/null)
            CONFIG_SRC="/proc/config.gz (zcat)"
        elif command -v gzip >/dev/null 2>&1; then
            CONFIG=$(gzip -dc /proc/config.gz 2>/dev/null)
            CONFIG_SRC="/proc/config.gz (gzip)"
        else
            # Toybox on some Realme builds has no zcat; busybox may.
            for b in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox \
                     /data/adb/ap/bin/busybox /system/xbin/busybox; do
                [ -x "$b" ] && { CONFIG=$("$b" zcat /proc/config.gz 2>/dev/null); \
                                 CONFIG_SRC="/proc/config.gz ($b zcat)"; break; }
            done
        fi
    fi

    if [ -z "$CONFIG" ]; then
        for f in /boot/config-$(uname -r) /lib/modules/$(uname -r)/build/.config; do
            if [ -r "$f" ]; then CONFIG=$(cat "$f"); CONFIG_SRC="$f"; break; fi
        done
    fi

    # If still empty, the config is unavailable. We will mark every symbol '?'
    # and let the live probes in section 2b carry the verdict.
    echo "$CONFIG" > "$OUT/kernel.config.txt" 2>/dev/null
}

# cfg <symbol> -> prints y / m / n / (empty = not present in config)
cfg() {
    [ -z "$CONFIG" ] && { echo '?'; return; }
    v=$(printf '%s\n' "$CONFIG" | grep -E "^CONFIG_$1=(y|m)$" | head -n1 | cut -d= -f2)
    if [ -n "$v" ]; then echo "$v"; return; fi
    # "# CONFIG_X is not set" is an explicit no.
    if printf '%s\n' "$CONFIG" | grep -qE "^# CONFIG_$1 is not set"; then
        echo 'n'; return
    fi
    echo 'n'   # absent from config == built out for our purposes
}

# probe_ns <nstype> : live test, does this kernel let us unshare this namespace
# at all? This is the check that matters, since a config symbol tells you the
# code was compiled in, not that the runtime permits it.
probe_ns() {
    if command -v unshare >/dev/null 2>&1; then
        unshare --"$1" true 2>/dev/null && echo OK || echo no
    else
        echo '?'
    fi
}

# Truth for a ns: prefer config=y, but a live success overrides a missing symbol
# (vendor kernels sometimes hide it) and a live failure overrides a y.
ns_verdict() {
    sym=$(cfg "$1")
    live=$(probe_ns "$2")
    if [ "$live" = "OK" ]; then
        verdict OK "CONFIG_$1" "(live unshare --$2 works) $3"
    elif [ "$sym" = "y" ]; then
        # compiled in but unshare refused: usually seccomp/SELinux or missing
        # CAP_SYS_ADMIN in the caller's context, not the kernel.
        verdict no "CONFIG_$1" "$3 (unshare --$2 REFUSED at runtime - check seccomp/SELinux)"
    else
        verdict no "CONFIG_$1" "$3 (unshare --$2: $live)"
    fi
}

# ---------------------------------------------------------------- banner ----
echo "==============================================================="
echo " RMX3830 container capability audit"
echo " date      : $(date 2>/dev/null)"
echo " device    : $(getprop ro.product.device 2>/dev/null) / $(getprop ro.product.model 2>/dev/null)"
echo " build     : $(getprop ro.build.display.id 2>/dev/null)"
echo " android   : $(getprop ro.build.version.release 2>/dev/null) (SDK $(getprop ro.build.version.sdk 2>/dev/null))"
echo " kernel    : $(uname -r)"
echo " arch      : $(uname -m)"
echo " soc       : $(getprop ro.soc.model 2>/dev/null) $(getprop ro.board.platform 2>/dev/null)"
echo " root      : $([ $HAVE_ROOT = 1 ] && echo yes || echo NO)"
echo "==============================================================="

if [ $HAVE_ROOT = 0 ]; then
    echo
    echo "!! Not running as root. Most of this audit will be incomplete."
    echo "!! Re-run with:  su -c 'sh $0'"
    echo
fi

# ------------------------------------------------------- 1. kernel config ---
sec "1. Kernel config source"
load_config
echo "  source: $CONFIG_SRC"
if [ -z "$CONFIG" ]; then
    echo "  No kernel config available (IKCONFIG stripped)."
    echo "  Falling back to live probing only - results still valid, but you"
    echo "  will not get the exact symbol list. If you need it, extract the"
    echo "  boot image and run:  scripts/extract-ikconfig boot.img"
else
    echo "  symbol count: $(printf '%s\n' "$CONFIG" | grep -c '^CONFIG_')"
fi

sec "2. Namespaces (HARD REQUIREMENT)"
ns_verdict NAMESPACES namespaces "container isolation in general"
ns_verdict PID_NS     pid        "guest init becomes PID 1, killable as a tree"
ns_verdict IPC_NS     ipc        "guest servicemanager's SysV/ashmem IPC is private"
ns_verdict UTS_NS     uts        "guest gets its own hostname"
ns_verdict NET_NS     net        "guest has its own loopback/network stack"
ns_verdict MOUNT_NS   mount      "guest gets its own /system, /vendor view"
# USER_NS is soft on Android: guests run as real root, not mapped root, and
# user namespaces are disabled by default on most OEM kernels.
ns_verdict USER_NS    user       "unprivileged mapping (soft: guest runs as root)"

# The six namespaces the container actually requires, live-probed once. The
# human sections above and the JSON writer must agree, so both read NS_OK.
# `unshare --namespaces` is not a real flag - test each one individually.
NS_OK=1
for _ns in mount pid ipc uts net; do
    [ "$(probe_ns "$_ns")" = "OK" ] || NS_OK=0
done
unset _ns

sec "2b. /proc/self/ns contents (live)"
for n in mnt pid ipc uts net user cgroup; do
    if [ -L /proc/self/ns/$n ]; then
        printf '  %-8s %s\n' "$n" "$(readlink /proc/self/ns/$n 2>/dev/null)"
    else
        printf '  %-8s (absent)\n' "$n"
    fi
done

sec "3. BinderFS (HARD REQUIREMENT)"
sym=$(cfg ANDROID_BINDERFS)
printf '  CONFIG_ANDROID_BINDERFS = %s\n' "$sym"
# NB: do NOT test with a command substitution here - a substitution that
# prints nothing still exits 0 on an empty pipeline, which would report a
# false OK. grep -q with the result captured separately is the safe form.
if grep -q '[[:space:]]binder$' /proc/filesystems 2>/dev/null; then
    echo "  /proc/filesystems    : $(grep '[[:space:]]binder$' /proc/filesystems | head -n1)"
    verdict OK "binder filesystem" "registered, bindable per-container"
elif [ "$sym" = "y" ] || [ "$sym" = "m" ]; then
    verdict '?' "CONFIG_ANDROID_BINDERFS=$sym" "compiled but NOT in /proc/filesystems"
else
    verdict no "CONFIG_ANDROID_BINDERFS" "isolated /dev/binderfs per guest"
fi
# BinderFS needs CONFIG_ANDROID_BINDER_IPC to actually carry traffic.
soft "$(case $(cfg ANDROID_BINDER_IPC) in y|m) echo OK;; *) echo no;; esac)" \
     "CONFIG_ANDROID_BINDER_IPC" "binder driver itself"

sec "3b. Existing binder mounts on the HOST"
if [ -r /proc/mounts ]; then
    grep -E 'binder' /proc/mounts | while read -r line; do
        echo "  $line"
    done
    if ! grep -q binder /proc/mounts; then
        echo "  (none - host may use /dev/binder directly, or mount is hidden)"
    fi
fi
echo
echo "  --- /dev binder nodes ---"
ls -lZ /dev/binder* /dev/hwbinder /dev/vndbinder /dev/binderfs 2>&1 | sed 's/^/  /'

sec "4. OverlayFS (HARD REQUIREMENT)"
sym=$(cfg OVERLAY_FS)
printf '  CONFIG_OVERLAY_FS = %s\n' "$sym"
if grep -qw overlay /proc/filesystems 2>/dev/null; then
    verdict OK "overlay filesystem" "ro system.img + rw upperdir on /data"
    soft "$(case $(cfg OVERLAY_FS_REDIRECT_DIR) in y) echo OK;; *) echo no;; esac)" \
         "CONFIG_OVERLAY_FS_REDIRECT_DIR" "rename of lower dirs (recommended)"
    soft "$(case $(cfg OVERLAY_FS_METACOPY) in y) echo OK;; *) echo no;; esac)" \
         "CONFIG_OVERLAY_FS_METACOPY" "metadata-only copy-up"
    soft "$(case $(cfg OVERLAY_FS_INDEX) in y) echo OK;; *) echo no;; esac)" \
         "CONFIG_OVERLAY_FS_INDEX" "hardlink consistency"
else
    verdict no "CONFIG_OVERLAY_FS" "overlay rootfs"
fi
soft "$(case $(cfg SQUASHFS) in y|m) echo OK;; *) echo no;; esac)" \
     "CONFIG_SQUASHFS" "optional: compressed ro system.img"

sec "5. Cgroups + freezer (RAM control on 4 GB)"
for s in CGROUPS CGROUP_FREEZER CGROUP_V1 CGROUP_V2 CGROUP_PIDS CGROUP_CPUACCT CGROUP_SCHED; do
    printf '  %-34s = %s\n' "CONFIG_$s" "$(cfg $s)"
done
if [ -r /proc/cgroups ]; then
    echo
    echo "  --- /proc/cgroups (hierarchy:enabled) ---"
    sed 's/^/  /' /proc/cgroups
fi
echo
echo "  --- mounted cgroup hierarchies ---"
mount 2>/dev/null | grep -E 'cgroup' | sed 's/^/  /' \
    || echo "  (none mounted - Android 15 usually has them under /sys/fs/cgroup)"
if [ -d /sys/fs/cgroup ]; then
    echo
    echo "  --- /sys/fs/cgroup top level ---"
    ls /sys/fs/cgroup 2>/dev/null | head -n 30 | sed 's/^/  /'
    if [ -r /sys/fs/cgroup/cgroup.controllers ]; then
        echo "  cgroup.controllers: $(cat /sys/fs/cgroup/cgroup.controllers)"
        echo "  cgroup.type (v2 detected)"
    fi
    if [ -f /sys/fs/cgroup/freezer/cgroup.freeze ]; then
        echo "  freezer v1 interface present: /sys/fs/cgroup/freezer/"
    fi
fi
if [ -w /sys/fs/cgroup ]; then
    echo "  writable by current uid: yes"
else
    echo "  writable by current uid: no (re-mount or use root)"
fi

sec "6. SELinux"
# Normalise to the word Enforcing/Permissive/Disabled wherever it comes from:
# the JSON writer must never emit the raw 0/1 from /sys/fs/selinux/enforce.
if [ -r /sys/fs/selinux/enforce ]; then
    case "$(cat /sys/fs/selinux/enforce 2>/dev/null)" in
        0) ENF=Permissive ;;
        1) ENF=Enforcing ;;
        *) ENF=unknown ;;
    esac
elif [ -x /system/bin/getenforce ]; then
    ENF=$(getenforce 2>/dev/null)
else
    ENF=Disabled
fi
echo "  mode           : $ENF"
if [ "$ENF" = "Enforcing" ]; then
    verdict no "SELinux enforcing" "needs a policy patch before the guest can exec"
fi
echo "  policy version : $(cat /sys/fs/selinux/policyvers 2>/dev/null)"
echo "   violates       : $(cat /sys/fs/selinux/checkreqprot 2>/dev/null)"
echo "  androidboot.selinux: $(getprop ro.boot.selinux 2>/dev/null) / $(getprop ro.boot.verifiedbootstate 2>/dev/null)"
echo
echo "  --- context of likely container paths ---"
ls -dZ /data/local/tmp 2>/dev/null | sed 's/^/  /'
if command -v supolicy >/dev/null 2>&1; then
    echo "  supolicy : present"
elif [ -x /data/adb/magisk/magiskpolicy ]; then
    echo "  magiskpolicy : present (/data/adb/magisk/magiskpolicy)"
else
    echo "  supolicy/magiskpolicy : ABSENT - you will need one to build a"
    echo "    permissive-enough policy, or the container will fail at exec."
fi
if command -v setenforce >/dev/null 2>&1; then
    echo "  setenforce : present"
fi

sec "7. Storage available to /data"
df -h /data 2>/dev/null | sed 's/^/  /'
echo "  (a guest system.img + upperdir needs roughly 4-8 GB free)"

sec "8. Display / DRM (needed for section 3 of the design)"
echo "  --- /dev/dri ---"
ls -lZ /dev/dri 2>/dev/null | sed 's/^/  /' || echo "  /dev/dri absent"
if grep -q dri /proc/mounts 2>/dev/null; then grep dri /proc/mounts | sed 's/^/  mount: /'; fi
echo
echo "  --- Unisoc display nodes ---"
for d in /dev/sprd_drm /dev/mali0 /dev/ion /dev/dma_heap /dev/kgsl-3d0; do
    [ -e "$d" ] && ls -lZ "$d" 2>/dev/null | sed 's/^/  /'
done
if [ -d /dev/dma_heap ]; then
    echo "  dma_heap is the modern allocator (kernel 5.15):"
    ls /dev/dma_heap 2>/dev/null | sed 's/^/    /'
fi
echo
echo "  --- SurfaceFlinger / hwcomposer ---"
getprop init.svc.surfaceflinger 2>/dev/null | sed 's/^/  init.svc.surfaceflinger = /'
getprop | grep -iE 'hwc|composer|gralloc' 2>/dev/null | head -n 10 | sed 's/^/  /'

sec "9. Input devices (for the key_watcher escape hatch)"
if [ -r /proc/bus/input/devices ]; then
    grep -E '^(N:|H:)' /proc/bus/input/devices | sed 's/^/  /'
else
    echo "  /proc/bus/input/devices unreadable"
fi
echo
ls -l /dev/input/ 2>/dev/null | sed 's/^/  /'
if command -v getevent >/dev/null 2>&1; then
    echo "  getevent: present (use 'getevent -l' to map the volume keys by hand)"
fi

sec "10. Other kernel features the design leans on"
soft "$(case $(cfg DEVTMPFS) in y) echo OK;; *) echo no;; esac)" \
     "CONFIG_DEVTMPFS" "guest /dev population"
soft "$(case $(cfg TMPFS) in y) echo OK;; *) echo no;; esac)" \
     "CONFIG_TMPFS" "guest /dev, /tmp"
soft "$(case $(cfg PROC_FS) in y) echo OK;; *) echo no;; esac)" \
     "CONFIG_PROC_FS" "/proc inside the PID namespace"
soft "$(case $(cfg SYSFS) in y) echo OK;; *) echo no;; esac)" \
     "CONFIG_SYSFS" "/sys inside the mount namespace"
soft "$(case $(cfg ASHMEM) in y) echo OK;; *) echo no;; esac)" \
     "CONFIG_ASHMEM" "guest ashmem; absent is fine if using memfd (5.15 default)"
soft "$(case $(cfg MEMFD_CREATE) in y) echo OK;; *) echo no;; esac)" \
     "CONFIG_MEMFD_CREATE" "modern shared memory"
soft "$(case $(cfg ANDROID_BINDER_DEVICES) in y|m) echo OK;; *) echo no;; esac)" \
     "CONFIG_ANDROID_BINDER_DEVICES" "(value only meaningful for non-binderfs)"

sec "11. Tooling present on the host"
for t in unshare nsenter chroot pivot_root mount umount busybox toybox bb \
         setns getenforce setenforce magisk ksud su zcat gzip losetup losetup. \
         debugfs e2fsck; do
    # 'losetup.' above is a placeholder to keep the loop list tidy; skip it.
    [ "$t" = "losetup." ] && continue
    if command -v "$t" >/dev/null 2>&1; then
        printf '  %-12s %s\n' "$t" "$(command -v $t)"
    else
        printf '  %-12s %s\n' "$t" "-"
    fi
done
echo
echo "  NOTE: toybox unshare on Realme builds often lacks --pid/--fork."
echo "  Report the line above; if it is the toybox build, we ship a static"
echo "  glibc helper instead, built with aarch64-linux-gnu-gcc -nostdlib."
if command -v unshare >/dev/null 2>&1; then
    echo
    echo "  unshare --help:"
    unshare --help 2>&1 | head -n 20 | sed 's/^/    /'
fi

sec "12. Root provider"
for p in /data/adb/ksu /data/adb/magisk /data/adb/ap; do
    [ -d "$p" ] && echo "  found: $p"
done
echo "  magisk ver : $(getprop magisk.version 2>/dev/null)"
echo "  kernelsu   : $(getprop ksu.version 2>/dev/null)"

# ---------------------------------------------------------------- summary ---
sec "SUMMARY"
if [ -n "$FAILED_LIST" ]; then
    echo "  MISSING / UNVERIFIED (hard):$FAILED_LIST"
else
    echo "  All hard requirements met."
fi
if [ -n "$WARN_LIST" ]; then
    echo "  Warnings (soft):$WARN_LIST"
fi
echo
echo "  Full kernel config written to: $OUT/kernel.config.txt"
echo "  Paste the whole of this output back, plus:"
echo "    zcat /proc/config.gz | grep -E 'BINDER|NAMESPACE|OVERLAY|CGROUP|FREEZER'"
echo "  if section 1 said IKCONFIG was available."

# ------------------------------------------------------------ json output ---
# Minimal writer: no jq, no python on a bare device. Every value is escaped.
jstr() {
    # escape backslash, double quote, and control chars; drop the rest
    printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037' \
        | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

jbool() { [ "$1" = "1" ] && printf 'true' || printf 'false'; }

# ns_bool / cg_bool / has_fs must print 0 or 1 *only* - printf '"x":%s' with a
# value that already contains quotes (as an earlier version did) produced
# invalid JSON that only some keys happened to survive.
has_fs() { grep -q "$1" /proc/filesystems 2>/dev/null && echo 1 || echo 0; }

# cfg_ok <symbol> -> 1 when the kernel config says y or m. An unreadable config
# yields 0 (unknown is treated as absent for the machine view, so an audit on
# a stripped kernel never silently reports binder as present).
cfg_ok() {
    case "$(cfg "$1")" in y|m) echo 1 ;; *) echo 0 ;; esac
}

json_list() {
    # $1 = space-separated tokens -> JSON array of strings
    first=1
    printf '['
    for t in $1; do
        [ $first = 1 ] || printf ','
        first=0
        printf '"%s"' "$(jstr "$t")"
    done
    printf ']'
}

# Re-derive namespace results as booleans for the machine view. These are the
# same live probes the human section used, so the two must agree.
ns_bool() {
    if command -v unshare >/dev/null 2>&1; then
        unshare --"$1" true 2>/dev/null && echo 1 || echo 0
    else
        echo 0
    fi
}

if [ "$JSON_MODE" = 1 ]; then
    echo
    echo ">>>JSON-BEGIN"
    {
        printf '{'
        printf '"schema":"rmx3830-audit/1",'
        printf '"scope":"%s",' "$(jstr "$AUDIT_SCOPE")"
        printf '"device":"%s",'   "$(jstr "$(getprop ro.product.device 2>/dev/null)")"
        printf '"model":"%s",'    "$(jstr "$(getprop ro.product.model 2>/dev/null)")"
        printf '"soc":"%s",'      "$(jstr "$(getprop ro.board.platform 2>/dev/null)")"
        printf '"android":"%s",'  "$(jstr "$(getprop ro.build.version.release 2>/dev/null)")"
        printf '"sdk":"%s",'      "$(jstr "$(getprop ro.build.version.sdk 2>/dev/null)")"
        printf '"kernel":"%s",'   "$(jstr "$(uname -r)")"
        printf '"arch":"%s",'     "$(jstr "$(uname -m)")"
        printf '"config_source":"%s",' "$(jstr "$CONFIG_SRC")"
        printf '"root":%s,'       "$(jbool "$HAVE_ROOT")"
        printf '"selinux":"%s",'  "$(jstr "${ENF:-unknown}")"
        printf '"requirements":{'
        printf '"namespaces":%s,' "$(jbool "$NS_OK")"
        printf '"pid_ns":%s,'     "$(jbool "$(ns_bool pid)")"
        printf '"ipc_ns":%s,'     "$(jbool "$(ns_bool ipc)")"
        printf '"uts_ns":%s,'     "$(jbool "$(ns_bool uts)")"
        printf '"net_ns":%s,'     "$(jbool "$(ns_bool net)")"
        printf '"mount_ns":%s,'   "$(jbool "$(ns_bool mount)")"
        printf '"binderfs":%s,'   "$(jbool "$(has_fs '[[:space:]]binder$')")"
        printf '"binder_ipc":%s,'  "$(jbool "$(cfg_ok ANDROID_BINDER_IPC)")"
        printf '"overlayfs":%s,'  "$(jbool "$(has_fs 'overlay')")"
        printf '"procfs":%s,'     "$(jbool "$(has_fs 'proc')")"
        # cgroup v1 vs v2 are mutually exclusive *for the freezer*: v2 exposes
        # /sys/fs/cgroup/cgroup.controllers, v1 exposes freezer/cgroup.freeze.
        # Don't claim freeze support when we can't actually freeze anything.
        if [ -r /sys/fs/cgroup/cgroup.controllers ]; then
            printf '"cgroup_freeze":%s,' \
                "$(jbool "$(grep -qw freezer /sys/fs/cgroup/cgroup.controllers 2>/dev/null && echo 1 || echo 0)")"
        else
            printf '"cgroup_freeze":%s,' \
                "$(jbool "$([ -f /sys/fs/cgroup/freezer/cgroup.freeze ] && echo 1 || echo 0)")"
        fi
        printf '"cgroup_v2":%s'   "$(jbool "$([ -r /sys/fs/cgroup/cgroup.controllers ] && echo 1 || echo 0)")"
        printf '},'
        printf '"drm_nodes":"%s",'  "$(jstr "$(ls /dev/dri 2>/dev/null | tr '\n' ' ')")"
        printf '"binder_mounts":"%s",' "$(jstr "$(grep -E 'binder' /proc/mounts 2>/dev/null | tr '\n' '|')")"
        printf '"failed":%s,'     "$(json_list "$FAILED_LIST")"
        printf '"warnings":%s,'   "$(json_list "$WARN_LIST")"
        printf '"result":"%s"'    "$([ $FAILED = 1 ] && echo fail || echo pass)"
        printf '}'
    } > "$OUT/audit.json" 2>/dev/null
    cat "$OUT/audit.json" 2>/dev/null
    echo
    echo ">>>JSON-END"
fi

if [ "$FAILED" = 1 ]; then exit 1; fi
exit 0
