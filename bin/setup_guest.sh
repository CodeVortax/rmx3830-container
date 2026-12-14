#!/system/bin/sh
# setup_guest.sh - stage the guest rootfs for the RMX3830 container.
#
# Mounts: the guest system image (loop), an overlay over it, host /vendor,
# /odm, /sys, /proc, /dev subsets, a dedicated binderfs, and the guest's /data.
# Does NOT boot anything - that is container_ctl.sh's job.
#
# Usage (as root):
#   sh setup_guest.sh                 # stage with defaults
#   sh setup_guest.sh --dry-run       # print every command, mount nothing
#   sh setup_guest.sh --unmount       # tear everything down, in reverse
#
# Exit: 0 staged, 1 refused (see message), 2 usage.
#
# SAFETY
#   The single worst mistake this class of project can make is exposing the
#   host's /data to a guest: OneOS's own README records a guest deleting a
#   user's photos and app data. This script therefore:
#     - refuses to bind anything that is /data or an ancestor of it
#     - refuses to operate on a path that is already a mountpoint
#     - never deletes anything; --unmount only unmounts
#     - runs every unmount in reverse order with a recorded mount stack

set -u

HERE=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
# shellcheck source=guards.sh
# shellcheck disable=SC1091 # guards.sh is resolved at runtime next to this script
. "$HERE/guards.sh"

BASE=${BASE:-/data/local/oneos}
IMAGE=${IMAGE:-$BASE/images/system.img}
GUEST_DATA=$BASE/guest/data
LOWER=$BASE/guest/system
# Overlay upper on /data directly is not portable: this RMX3830 kernel's
# overlayfs rejects f2fs as upper ("filesystem ... not supported"). Use a
# persistent ext4 image on /data instead; it is sparse, so only written data
# costs space.
UPPERFS=$BASE/overlay/main/upperfs
UPPER=$UPPERFS/upper
WORK=$UPPERFS/work
UPPER_IMG=$BASE/overlay/main/upper.img
UPPER_MB=${UPPER_MB:-4096}
MERGED=$BASE/overlay/main/merged
ROOTFS=$BASE/rootfs
BINDERFS=$MERGED/dev/binderfs
RUN=$BASE/runtime/run
STACK=$RUN/mountstack          # reverse-order unmount list
STATE=$RUN/state
LOOPFILE=$RUN/loopdev
UPPERLOOPFILE=$RUN/upperloop

DRY=0
ACTION=stage
for a in "$@"; do
    case "$a" in
        --dry-run) DRY=1 ;;
        --unmount) ACTION=unmount ;;
        --help|-h) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "setup_guest.sh: unknown argument: $a" >&2
           echo "usage: setup_guest.sh [--dry-run|--unmount]" >&2; exit 2 ;;
    esac
done

# ------------------------------------------------------------------ helpers --
say()  { printf '%s\n' "$*"; }
die()  { printf 'REFUSED: %s\n' "$*" >&2; exit 1; }

# Run a command, or just print it under --dry-run. Every mutating command goes
# through this, so --dry-run is a faithful transcript, not an approximation.
run() {
    if [ "$DRY" = 1 ]; then
        printf '  [dry] %s\n' "$*"
        return 0
    fi
    "$@" || die "command failed: $*"
}

# push_mount <path> - record for reverse-order teardown.
push_mount() {
    [ "$DRY" = 1 ] && return 0
    printf '%s\n' "$1" >> "$STACK"
}

# is_ancestor_of_data and is_inside_data live in guards.sh, sourced above, so
# that bin/test_guards.sh can test them without root or mounting anything.

require_root() {
    [ "$(id -u 2>/dev/null)" = "0" ] && return 0
    die "must run as root (this shell is uid $(id -u 2>/dev/null)).
  Run it yourself with:  su -c 'sh $0'"
}

require_tools() {
    missing=""
    for t in mount umount mkdir losetup mke2fs truncate mknod stat chmod; do
        command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
    done
    [ -z "$missing" ] || die "missing tools:$missing (toybox should provide these)"
}

require_layout() {
    [ -d "$BASE" ] || die "$BASE does not exist - run bin/make_layout.sh first"
    [ -d "$LOWER" ] || die "$LOWER missing - run bin/make_layout.sh"
    [ -d "$UPPERFS" ] || die "$UPPERFS missing - run bin/make_layout.sh"
}

require_image() {
    [ -f "$IMAGE" ] || die "no guest image at $IMAGE
  Put an aarch64 system.img there, or set IMAGE=<path>."
    # A sidecar checksum is optional but strongly preferred.
    if [ -f "$IMAGE.sha256" ]; then
        say "  verifying $IMAGE against $IMAGE.sha256"
        ( cd "$(dirname "$IMAGE")" && sha256sum -c "$(basename "$IMAGE").sha256" ) \
            || die "image checksum mismatch - refusing to mount a corrupt image"
    else
        say "  WARNING: no $IMAGE.sha256 sidecar; not verifying the image"
    fi
}

# not_mounted <path> - refuse to stack a second mount on a live mountpoint.
not_mounted() {
    [ "$DRY" = 1 ] && return 0
    if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$1" 2>/dev/null; then
        die "$1 is already a mountpoint - run --unmount first"
    fi
    # mountpoint(1) is unreliable across toybox builds; /proc/self/mounts is not.
    if awk -v p="$1" '$2==p{found=1} END{exit !found}' /proc/self/mounts 2>/dev/null; then
        die "$1 is already mounted (per /proc/self/mounts) - run --unmount first"
    fi
}

# mount_bind <src> <dst> [ro] - the only way this script creates a bind mount,
# so the /data guard cannot be bypassed by a later edit.
mount_bind() {
    src=$1 dst=$2 ro=${3:-}
    if ! valid_bind_target "$src" "$dst"; then
        die "refusing to bind $src -> $dst.
  Either the source is /data or contains it (a guest with access to the host's
  /data can delete it - OneOS's README records exactly that happening), or the
  target is /data itself, or they are the same path.
  Bind a subdirectory of /data such as $GUEST_DATA."
    fi
    if [ -d "$src" ]; then
        [ -d "$dst" ] || run mkdir -p "$dst"
    else
        # Device nodes are files. mkdir would create a directory and the bind
        # would fail; create an empty placeholder in the guest's private tree.
        [ -d "$(dirname "$dst")" ] || run mkdir -p "$(dirname "$dst")"
        [ -e "$dst" ] || run touch "$dst"
    fi
    run mount --bind "$src" "$dst"
    push_mount "$dst"
    [ -n "$ro" ] && { run mount -o remount,bind,ro "$dst"; }
    return 0
}

# copy_dev_node <src> <dst> - recreate a character device in the guest tmpfs.
# toybox mount treats a file bind as a loop mount, so bind is not usable here.
copy_dev_node() {
    src=$1 dst=$2
    [ -e "$src" ] || return 0
    maj=$(stat -c %t "$src" 2>/dev/null)
    min=$(stat -c %T "$src" 2>/dev/null)
    mode=$(stat -c %a "$src" 2>/dev/null)
    [ -n "$maj" ] && [ -n "$min" ] || die "cannot stat device $src"
    run mknod "$dst" c "$((0x$maj))" "$((0x$min))"
    [ -n "$mode" ] && run chmod "$mode" "$dst"
    return 0
}

# mount_fs <type> <src> <dst> [options] - non-bind mounts.
mount_fs() {
    fstype=$1 src=$2 dst=$3 opts=${4:-}
    [ -d "$dst" ] || run mkdir -p "$dst"
    if [ -n "$opts" ]; then
        run mount -t "$fstype" -o "$opts" "$src" "$dst"
    else
        run mount -t "$fstype" "$src" "$dst"
    fi
    push_mount "$dst"
}

# detach_recorded_loop <file> - release a loop device this script created.
# Reused pre-existing loop devices are recorded as not owned and left alone.
detach_recorded_loop() {
    f=$1
    [ -f "$f" ] || return 0
    loopdev=$(sed -n '1p' "$f")
    owned=$(sed -n '2p' "$f")
    if [ "$owned" = 1 ] && [ -n "$loopdev" ] && \
       losetup -a 2>/dev/null | grep -q "^$loopdev:"; then
        say "  detach $loopdev"
        losetup -d "$loopdev" 2>/dev/null || \
            say "    WARNING: could not detach $loopdev"
    fi
    rm -f "$f"
}

# ---------------------------------------------------------------- unmount ----
do_unmount() {
    require_root
    [ -f "$STACK" ] || { say "nothing recorded to unmount ($STACK absent)"; return 0; }
    say "unmounting in reverse order (newest first):"
    # Reverse: last line first. Read the whole file, iterate backwards.
    tac "$STACK" 2>/dev/null > "$STACK.rev" || sed '1!G;h;$!d' "$STACK" > "$STACK.rev"
    while IFS= read -r m; do
        [ -n "$m" ] || continue
        if mountpoint -q "$m" 2>/dev/null || \
           awk -v p="$m" '$2==p{found=1} END{exit !found}' /proc/self/mounts 2>/dev/null; then
            say "  umount $m"
            umount -l "$m" 2>/dev/null || umount "$m" 2>/dev/null || \
                say "    WARNING: could not unmount $m (busy?)"
        else
            say "  already unmounted: $m"
        fi
    done < "$STACK.rev"
    rm -f "$STACK.rev"
    # The stack is only cleared when it is empty-capable; keep a copy for logs.
    mv "$STACK" "$STACK.done-$(date +%s 2>/dev/null || echo old)" 2>/dev/null
    detach_recorded_loop "$LOOPFILE"
    detach_recorded_loop "$UPPERLOOPFILE"
    [ "$DRY" = 1 ] || printf 'idle\n' > "$STATE"
    say "done."
}

[ "$ACTION" = unmount ] && { do_unmount; exit 0; }

# ------------------------------------------------------------------ stage ----
require_root
require_tools
require_layout
say "staging guest under $BASE"
say "  mode: $([ "$DRY" = 1 ] && echo 'DRY RUN - nothing will be mounted' || echo 'LIVE')"

require_image

not_mounted "$LOWER"
not_mounted "$MERGED"
not_mounted "$ROOTFS"

if [ "$DRY" = 0 ]; then
    [ -d "$RUN" ] || mkdir -p "$RUN" || die "cannot create $RUN"
    : > "$STACK"
    printf 'prepared\n' > "$STATE"
fi

say
say "1. guest system image -> $LOWER"
# Loop-mounting is the preferred path. Whether it works depends on
# CONFIG_BLK_DEV_LOOP, which phase 0 measures; if losetup fails, the caller
# gets the error from die() rather than a silent wrong rootfs.
LOOPDEV=""
LOOP_OWNED=0
if [ "$DRY" = 1 ]; then
    say "  [dry] losetup --find --show --read-only $IMAGE"
else
    # set -u safe: losetup -j returns nothing when no loop is attached.
    EXISTING=$(losetup -j "$IMAGE" 2>/dev/null | head -n1 | cut -d: -f1)
    if [ -n "$EXISTING" ]; then
        LOOPDEV=$EXISTING
        say "  reusing existing loop device $LOOPDEV"
    else
        # GNU losetup uses the long options; Android's toybox build has only
        # the short form (-f find, -s show, -r read-only).
        LOOPDEV=$(losetup --find --show --read-only "$IMAGE" 2>/dev/null) || \
            LOOPDEV=$(losetup -f -s -r "$IMAGE" 2>/dev/null) || \
            die "losetup failed on $IMAGE.
  Either CONFIG_BLK_DEV_LOOP is missing (the audit reports it), or the image
  is not a raw filesystem. An 'erofs' image needs CONFIG_EROFS_FS; a sparse
  Android super image needs extraction first."
        LOOP_OWNED=1
    fi
fi
run mount -o ro "$LOOPDEV" "$LOWER"
push_mount "$LOWER"
if [ "$DRY" = 0 ]; then
    printf '%s\n%s\n' "$LOOPDEV" "$LOOP_OWNED" > "$LOOPFILE"
fi
say "  mounted read-only"

say
say "2. writable overlay upper -> $UPPERFS"
UPPER_LOOP=""
UPPER_OWNED=0
if [ "$DRY" = 1 ]; then
    say "  [dry] truncate -s ${UPPER_MB}M $UPPER_IMG   (only if absent)"
    say "  [dry] mke2fs -t ext4 $UPPER_IMG              (only if new)"
    say "  [dry] losetup --find --show $UPPER_IMG"
    say "  [dry] mount $UPPER_IMG $UPPERFS"
else
    if [ ! -f "$UPPER_IMG" ]; then
        run truncate -s "${UPPER_MB}M" "$UPPER_IMG"
        run mke2fs -q -F -t ext4 "$UPPER_IMG"
        say "  created $UPPER_IMG (${UPPER_MB} MiB sparse)"
    fi
    EXISTING=$(losetup -j "$UPPER_IMG" 2>/dev/null | head -n1 | cut -d: -f1)
    if [ -n "$EXISTING" ]; then
        UPPER_LOOP=$EXISTING
        say "  reusing existing loop device $UPPER_LOOP"
    else
        UPPER_LOOP=$(losetup --find --show "$UPPER_IMG" 2>/dev/null) || \
            UPPER_LOOP=$(losetup -f -s "$UPPER_IMG" 2>/dev/null) || \
            die "losetup failed on $UPPER_IMG"
        UPPER_OWNED=1
    fi
    run mount "$UPPER_LOOP" "$UPPERFS"
    push_mount "$UPPERFS"
    run mkdir -p "$UPPER" "$WORK"
    printf '%s\n%s\n' "$UPPER_LOOP" "$UPPER_OWNED" > "$UPPERLOOPFILE"
fi

say
say "3. overlay -> $MERGED"
mount_fs overlay overlay \
    "$MERGED" \
    "lowerdir=$LOWER,upperdir=$UPPER,workdir=$WORK"

say
say "4. host /vendor /odm /sys /proc + a private /dev"
# Read-only: the guest must not be able to rewrite the host's vendor tree.
for d in vendor odm; do
    [ -d "/$d" ] && mount_bind "/$d" "$MERGED/$d" ro
done
# /proc gets its own mount inside the PID namespace at boot, not here.
mount_fs proc proc "$MERGED/proc"
# /sys: a read-only sysfs view. A bind + ro remount fails with EBUSY because
# sysfs has nested submounts, so mount a fresh read-only instance instead.
mount_fs sysfs sysfs "$MERGED/sys" ro
# /dev MUST NOT be the host's /dev: the binder setup below writes into it.
# Give the guest a private tmpfs and bind in only the nodes it needs.
mount_fs tmpfs tmpfs "$MERGED/dev" "mode=755"
for n in null zero full random urandom tty console ptmx ashmem memfd; do
    copy_dev_node "/dev/$n" "$MERGED/dev/$n"
done
for d in input dri dma_heap graphics; do
    [ -d "/dev/$d" ] && mount_bind "/dev/$d" "$MERGED/dev/$d"
done

say
say "5. dedicated binderfs -> $BINDERFS"
# This is the whole point of the isolation: the guest gets binder devices the
# host does not have open, so guest servicemanager becomes context manager of
# its own instance rather than fighting the host's.
if ! grep -q '[[:space:]]binder$' /proc/filesystems 2>/dev/null; then
    die "no binder filesystem registered on this kernel.
  CONFIG_ANDROID_BINDERFS is missing or not loaded. The guest framework
  cannot start without its own binder instance, and sharing the host's
  /dev/binder is exactly the collision this design avoids.
  See docs/risks.md R2 and the audit's section 3."
fi
# binderfs registers itself as the "binder" filesystem type (the host mounts
# it as: binder /dev/binderfs binder). Each mount creates a new instance.
mount_fs binder binder "$BINDERFS"
if [ "$DRY" = 0 ]; then
    for node in binder hwbinder vndbinder; do
        if [ -e "$BINDERFS/$node" ]; then
            ln -s "binderfs/$node" "$MERGED/dev/$node" 2>/dev/null || \
                say "    WARNING: could not link /dev/$node"
            say "  /dev/$node -> binderfs/$node"
        fi
    done
else
    say "  [dry] would link /dev/{binder,hwbinder,vndbinder} -> binderfs/"
fi

say
say "6. guest /data <- $GUEST_DATA"
# mount_bind refuses /data and any ancestor, which is the guard that matters.
mount_bind "$GUEST_DATA" "$MERGED/data"

say
say "7. mark rootfs ready"
# The overlay 'merged' dir is the pivot target; record it for container_ctl.
if [ "$DRY" = 0 ]; then
    printf 'rootfs=%s\n' "$MERGED" > "$RUN/rootfs.path"
    printf 'staged\n' > "$STATE"
fi

say
say "staged. next:"
say "  sh $(dirname "$0")/container_ctl.sh enter"
say "to undo everything:"
say "  sh $(dirname "$0")/setup_guest.sh --unmount"
exit 0
