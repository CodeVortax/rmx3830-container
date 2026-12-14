#!/system/bin/sh
# =============================================================================
#  make_layout.sh -- create the on-device container tree
#
#  Usage (as root):
#    adb push bin/make_layout.sh /data/local/tmp/
#    adb shell su -c 'sh /data/local/tmp/make_layout.sh'
#    adb shell su -c 'sh /data/local/tmp/make_layout.sh /data/adb/oneos'
#
#  Default base is /data/local/oneos. /data/adb/oneos is the safer alternative
#  if you care that adb shell (uid 2000) must not read the guest tree; see
#  docs/layout.md.
#
#  Idempotent: safe to re-run. Creates directories only - it mounts nothing,
#  writes no files into them, and refuses to proceed if the base already
#  contains a live mount.
# =============================================================================

BASE=${1:-/data/local/oneos}

[ "$(id -u 2>/dev/null)" = "0" ] || { echo "must run as root" >&2; exit 1; }

# Refuse to touch a tree with a live mount inside it: mkdir/chmod through an
# overlay's merged dir is harmless, but it is a sign a session did not clean
# up and the caller should know before anything else happens.
if command -v mountpoint >/dev/null 2>&1; then
    for m in "$BASE/rootfs" "$BASE/guest/system" "$BASE/overlay/main/merged"; do
        if mountpoint -q "$m" 2>/dev/null; then
            echo "refusing: $m is still mounted - run the return sequence first" >&2
            exit 1
        fi
    done
fi

echo "creating tree under $BASE"

# --- source images (never written to; read-only originals) -------------------
mkdir -p "$BASE/images"

# --- guest filesystem layers ------------------------------------------------
#  guest/system : lowerdir. Either the mountpoint of a loop-mounted raw
#                 system.img, or an extracted tree.
#  guest/data   : the guest's /data, staged and bind-mounted at pivot time.
#                 NEVER /data itself, and never a parent of it.
#  rootfs       : the merged overlay, i.e. what pivot_root() switches to.
mkdir -p "$BASE/guest/system"
mkdir -p "$BASE/guest/data"
mkdir -p "$BASE/rootfs"

# --- overlayfs working set (must live on the same filesystem as /data) ------
# upper/work live inside an ext4 image mounted at upperfs: this kernel's
# overlayfs rejects f2fs as an upper layer.
mkdir -p "$BASE/overlay/main/upperfs"
mkdir -p "$BASE/overlay/main/upper"
mkdir -p "$BASE/overlay/main/work"
mkdir -p "$BASE/overlay/main/merged"

# --- runtime state ----------------------------------------------------------
mkdir -p "$BASE/runtime/run"

# --- logs / scratch / deployed scripts --------------------------------------
mkdir -p "$BASE/logs"
mkdir -p "$BASE/tmp"
mkdir -p "$BASE/scripts"

# --- permissions ------------------------------------------------------------
# 0700 everywhere: this tree is root-only by design.
chmod 700 "$BASE" "$BASE"/* 2>/dev/null
chmod 700 "$BASE/overlay" "$BASE/overlay/main" "$BASE/guest" "$BASE/runtime" 2>/dev/null
chmod 700 "$BASE/overlay/main/upperfs" "$BASE/overlay/main/upper" \
         "$BASE/overlay/main/work" "$BASE/overlay/main/merged" \
         "$BASE/runtime/run" 2>/dev/null

# --- SELinux labels ---------------------------------------------------------
if command -v restorecon >/dev/null 2>&1; then
    restorecon -R "$BASE" 2>/dev/null && echo "restorecon applied"
else
    echo "restorecon not found; labels left as inherited"
fi

# --- report -----------------------------------------------------------------
echo
echo "layout:"
echo
command -v find >/dev/null 2>&1 && \
    find "$BASE" -maxdepth 3 -type d 2>/dev/null | sed "s|^$BASE|.|" | sort
echo
echo "labels:"
ls -Zd "$BASE" "$BASE/images" "$BASE/overlay/main/upper" "$BASE/guest/data" 2>/dev/null
echo
echo "free space on /data:"
df -h /data 2>/dev/null | tail -n 1
echo
echo "done."
