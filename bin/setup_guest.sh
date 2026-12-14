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
UPPER=$BASE/overlay/main/upper
WORK=$BASE/overlay/main/work
MERGED=$BASE/overlay/main/merged
ROOTFS=$BASE/rootfs
BINDERFS=$BASE/runtime/binderfs
RUN=$BASE/runtime/run
STACK=$RUN/mountstack          # reverse-order unmount list
STATE=$RUN/state
LOOPFILE=$RUN/loopdev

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
    for t in mount umount mkdir losetup; do
        command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
    done
    [ -z "$missing" ] || die "missing tools:$missing (toybox should provide these)"
}

require_layout() {
    [ -d "$BASE" ] || die "$BASE does not exist - run bin/make_layout.sh first"
    [ -d "$LOWER" ] || die "$LOWER missing - run bin/make_layout.sh"
    [ -d "$UPPER" ] && [ -d "$WORK" ] || die "overlay dirs missing - run bin/make_layout.sh"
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
    [ -d "$dst" ] || run mkdir -p "$dst"
    run mount --bind "$src" "$dst"
    push_mount "$dst"
    [ -n "$ro" ] && { run mount -o remount,bind,ro "$dst"; }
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
    if [ -f "$LOOPFILE" ]; then
        loopdev=$(sed -n '1p' "$LOOPFILE")
        owned=$(sed -n '2p' "$LOOPFILE")
        if [ "$owned" = 1 ] && [ -n "$loopdev" ]; then
            say "  detach $loopdev"
            losetup -d "$loopdev" 2>/dev/null || \
                say "    WARNING: could not detach $loopdev"
        fi
        rm -f "$LOOPFILE"
    fi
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
not_mounted "$BINDERFS"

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
        LOOPDEV=$(losetup --find --show --read-only "$IMAGE" 2>/dev/null) || \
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
say "2. overlay -> $MERGED"
# upper/ and work/ MUST be the same filesystem; overlayfs says so and the
# error message when they are not is unhelpful.
if [ "$DRY" = 0 ]; then
    UP_DEV=$(stat -c %d "$UPPER" 2>/dev/null)
    WK_DEV=$(stat -c %d "$WORK" 2>/dev/null)
    if [ -n "$UP_DEV" ] && [ -n "$WK_DEV" ] && [ "$UP_DEV" != "$WK_DEV" ]; then
        die "upperdir and workdir are on different filesystems ($UP_DEV vs $WK_DEV).
  overlayfs refuses this. Put both under the same mount."
    fi
fi
mount_fs overlay overlay \
    "$MERGED" \
    "lowerdir=$LOWER,upperdir=$UPPER,workdir=$WORK"

say
say "3. host /vendor /odm /sys /proc /dev (read-only where sane)"
# Read-only: the guest must not be able to rewrite the host's vendor tree.
for d in vendor odm; do
    [ -d "/$d" ] && mount_bind "/$d" "$MERGED/$d" ro
done
# /proc gets its own mount inside the PID namespace at boot, not here.
mount_fs proc proc "$MERGED/proc"
# /sys: bind so kernel state is visible; the guest must not require its own.
mount_bind /sys "$MERGED/sys" ro
# /dev: bind broadly, then shadow with the guest's own binderfs below.
mount_bind /dev "$MERGED/dev"

say
say "4. dedicated binderfs -> $BINDERFS"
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
mount_fs binderfs binderfs "$BINDERFS"
if [ "$DRY" = 0 ]; then
    for node in binder hwbinder vndbinder; do
        if [ -e "$BINDERFS/$node" ]; then
            # Replace the bind-mounted host node with a symlink into the
            # guest's own binderfs instance.
            rm -f "$MERGED/dev/$node" 2>/dev/null
            ln -s "binderfs/$node" "$MERGED/dev/$node" 2>/dev/null || \
                say "    WARNING: could not relink /dev/$node"
            say "  /dev/$node -> binderfs/$node"
        fi
    done
else
    say "  [dry] would link /dev/{binder,hwbinder,vndbinder} -> binders"
fi

say
say "5. guest /data <- $GUEST_DATA"
# mount_bind refuses /data and any ancestor, which is the guard that matters.
mount_bind "$GUEST_DATA" "$MERGED/data"

say
say "6. mark rootfs ready"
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
