#!/system/bin/sh
# container_ctl.sh - lifecycle controller for the RMX3830 guest.
#
#   enter    pause the host, unshare, pivot_root, exec the guest init
#   return   kill the guest namespace, unmount, resume the host
#   status   what state are we in, and is the host healthy
#
# Usage (as root):
#   sh container_ctl.sh enter [--dry-run]
#   sh container_ctl.sh return [--dry-run]
#   sh container_ctl.sh status
#
# Exit: 0 ok, 1 refused/failed, 2 usage.
#
# DEPENDENCIES ON PHASE 0 (the audit)
#   Two things here are contingent and are read at runtime, not assumed:
#     * cgroup v1 vs v2      - the freezer interface differs completely.
#       v2: /sys/fs/cgroup/<path>/cgroup.freeze  (1 = frozen)
#       v1: /sys/fs/cgroup/freezer/<path>/freezer.state  (FROZEN)
#     * unshare --pid/--fork - toybox on Realme often lacks them. If the flag
#       is unavailable we say so and stop, rather than booting without a PID
#       namespace. Booting without CLONE_NEWPID means the guest is NOT pid 1
#       in its own namespace and a `kill(-1)` in the guest can signal the host.
#
# SAFETY
#   * enter records every step in state before doing it, so a crash or reboot
#     mid-way is detectable and `return` can be run by hand.
#   * return unmounts in reverse order using the recorded stack.
#   * neither command ever deletes data. Teardown is in setup_guest.sh.

set -u

HERE=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
# shellcheck source=guards.sh
# shellcheck disable=SC1091 # guards.sh is resolved at runtime next to this script
. "$HERE/guards.sh"

BASE=${BASE:-/data/local/oneos}
RUN=$BASE/runtime/run
STATE=$RUN/state
PIDFILE=$RUN/guest.pid
NSFILE=$RUN/guest.ns
STACK=$RUN/mountstack
LOCKDIR=$RUN/lock.d
ROOT_SWITCH=${ROOT_SWITCH:-$BASE/bin/root_switch}
CGROOT=${CGROOT:-/sys/fs/cgroup}
CGNAME=${CGNAME:-oneos_guest}
LOGDIR=$BASE/logs

ACTION=${1:-}
[ $# -gt 0 ] && shift
DRY=0
for a in "$@"; do
    case "$a" in
        --dry-run) DRY=1 ;;
        --help|-h) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "container_ctl.sh: unknown argument: $a" >&2; exit 2 ;;
    esac
done

say() { printf '%s\n' "$*"; }
die() { printf 'REFUSED: %s\n' "$*" >&2; exit 1; }

run() {
    if [ "$DRY" = 1 ]; then printf '  [dry] %s\n' "$*"; return 0; fi
    "$@" || die "command failed: $*"
}

set_state() {
    [ "$DRY" = 1 ] && return 0
    mkdir -p "$RUN" 2>/dev/null
    printf '%s\n' "$1" > "$STATE" 2>/dev/null
}

get_state() { cat "$STATE" 2>/dev/null || echo absent; }

# Atomic single-session lock. toybox flock cannot lock an inherited fd, and
# mkdir is atomic everywhere. A lock left by a dead process is reclaimed.
acquire_lock() {
    [ "$DRY" = 1 ] && return 0
    mkdir -p "$RUN" || die "cannot create $RUN"
    if ! mkdir "$LOCKDIR" 2>/dev/null; then
        owner=$(cat "$LOCKDIR/pid" 2>/dev/null || echo "")
        if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then
            die "another session holds $LOCKDIR (pid $owner)"
        fi
        say "  removing stale lock (pid ${owner:-unknown} is gone)"
        rm -rf "$LOCKDIR" || die "cannot remove stale $LOCKDIR"
        mkdir "$LOCKDIR" 2>/dev/null || die "cannot acquire $LOCKDIR"
    fi
    printf '%s\n' "$$" > "$LOCKDIR/pid"
    # shellcheck disable=SC2064 # expand LOCKDIR now; this is a fixed path
    trap "rm -rf '$LOCKDIR'" 0 1 2 15
}

require_root() {
    [ "$(id -u 2>/dev/null)" = "0" ] && return 0
    die "must run as root (this shell is uid $(id -u 2>/dev/null)).
  Run it with:  su -c 'sh $0 $ACTION'"
}

# --------------------------------------------------------------- cgroups ----
# Detect the interface once. Returns "v2", "v1" or "none" on stdout.
cgroup_version() {
    if [ -r "$CGROOT/cgroup.controllers" ]; then echo v2; return; fi
    if [ -d "$CGROOT/freezer" ]; then echo v1; return; fi
    echo none
}

# freeze_host <1|0> - freeze or thaw the host's background work.
# Only the guest's own cgroup and the host's foreground-freezable set are
# touched; we never freeze init, zygote, system_server or the kernel threads
# the radio needs.
freeze_host() {
    want=$1
    case "$(cgroup_version)" in
        v2)
            # Delegate a subtree for what we want to pause, then set the
            # freeze flag on it. Freezing the root cgroup is not possible and
            # freezing everything would take the modem down.
            target=$CGROOT/$CGNAME
            if [ "$DRY" = 0 ] && [ ! -d "$target" ]; then
                mkdir -p "$target" 2>/dev/null || {
                    say "  WARNING: cannot create $target; skipping host freeze"
                    return 0
                }
            fi
            if [ "$want" = 1 ]; then
                say "  cgroup v2: freezing $target"
                run sh -c "echo 1 > '$target/cgroup.freeze'" 2>/dev/null || \
                    say "  WARNING: freeze unavailable (no freezer controller)"
            else
                say "  cgroup v2: thawing $target"
                run sh -c "echo 0 > '$target/cgroup.freeze'" 2>/dev/null || true
            fi
            ;;
        v1)
            target=$CGROOT/freezer/$CGNAME
            if [ "$DRY" = 0 ] && [ ! -d "$target" ]; then
                mkdir -p "$target" 2>/dev/null || {
                    say "  WARNING: cannot create $target; skipping host freeze"
                    return 0
                }
            fi
            if [ "$want" = 1 ]; then
                say "  cgroup v1: freezing $target (FROZEN)"
                run sh -c "echo FROZEN > '$target/freezer.state'" 2>/dev/null || \
                    say "  WARNING: freeze unavailable"
            else
                say "  cgroup v1: thawing $target (THAWED)"
                run sh -c "echo THAWED > '$target/freezer.state'" 2>/dev/null || true
            fi
            ;;
        *)
            say "  no cgroup freezer available; host freeze skipped"
            say "  (this is what the audit's cgroup_freeze=false means)"
            ;;
    esac
}

# ------------------------------------------------------------- display ----
# Stop/start the host compositor so the guest can own the DRM node.
# init's own service control is used where available; SIGSTOP is the fallback.
surfaceflinger_pid() { pidof surfaceflinger 2>/dev/null || pidof SurfaceFlinger 2>/dev/null; }

host_display_stop() {
    say "  stopping host SurfaceFlinger"
    set_state "display-stopped"
    if command -v stop >/dev/null 2>&1; then
        run stop surfaceflinger 2>/dev/null || {
            p=$(surfaceflinger_pid)
            if [ -n "$p" ]; then run kill -STOP "$p"; else say "  SurfaceFlinger not running"; fi
        }
    else
        p=$(surfaceflinger_pid)
        if [ -n "$p" ]; then run kill -STOP "$p"; else say "  SurfaceFlinger not running"; fi
    fi
}

host_display_start() {
    say "  restoring host SurfaceFlinger"
    if command -v start >/dev/null 2>&1; then
        run start surfaceflinger 2>/dev/null || true
    fi
    p=$(surfaceflinger_pid)
    [ -n "$p" ] && { run kill -CONT "$p" 2>/dev/null || true; }
    return 0
}

# -------------------------------------------------------------- unshare ----
unshare_flags_check() {
    # toybox builds vary; ask the binary rather than guessing from a version.
    if ! command -v unshare >/dev/null 2>&1; then
        die "no unshare(1) on this system.
  The static helper from bin/ is required (see docs/architecture.md)."
    fi
    help=$(unshare --help 2>&1 || true)
    for f in --mount --pid --fork --uts --ipc --net; do
        case "$help" in
            *"$f"*) : ;;
            *) die "unshare on this build does not support $f.
  flags offered: $(printf '%s' "$help" | grep -oE -- '--[a-z]+' | sort -u | tr '\n' ' ')
  A PID namespace is not optional: without it the guest's kill(-1) reaches
  the host. Use the static glibc helper instead of this path." ;;
        esac
    done
    return 0
}

# ---------------------------------------------------------------- enter ----
do_enter() {
    require_root

    cur=$(get_state)
    case "$cur" in
        staged) : ;;
        absent|idle)
            die "not staged (state=$cur). Run bin/setup_guest.sh first." ;;
        running)
            die "a guest is already running (state=running). Return first." ;;
        *)
            die "unexpected state '$cur'. Inspect $STATE and $STACK before proceeding." ;;
    esac

    unshare_flags_check

    rootfs=$(cat "$RUN/rootfs.path" 2>/dev/null || echo "")
    rootfs=${rootfs#rootfs=}
    [ -n "$rootfs" ] || die "no rootfs recorded in $RUN/rootfs.path - re-run setup_guest.sh"
    [ -d "$rootfs" ] || die "rootfs $rootfs does not exist"
    [ -x "$rootfs/system/bin/init" ] || \
        die "$rootfs/system/bin/init not found - wrong image, or the overlay is empty"

    # Single-session lock. Prevents two enters racing on the same mount stack.
    acquire_lock

    mkdir -p "$LOGDIR" 2>/dev/null
    LOG=$LOGDIR/session-$(date +%Y%m%d-%H%M%S 2>/dev/null || echo now).log

    say "entering guest from $rootfs"
    say "  log: $LOG"

    # Record intent BEFORE acting, so a crash is diagnosable.
    set_state "entering"
    freeze_host 1
    host_display_stop

    say "  unsharing namespaces"
    set_state "entering-unshared"
    if [ "$DRY" = 1 ]; then
        say "  [dry] unshare --mount --pid --uts --ipc --net --fork -- $ROOT_SWITCH $rootfs /system/bin/init"
        set_state "staged"
        return 0
    fi

    [ -x "$ROOT_SWITCH" ] || die "missing static root switch helper: $ROOT_SWITCH
  Build it with bin/build.sh and place it under the guest base."
    # `unshare --fork` makes the guest init the child of this shell in a new
    # PID namespace, so its death is observable here. The helper performs
    # pivot_root and detaches the old root before execing init.
    unshare --mount --pid --uts --ipc --net --fork \
        "$ROOT_SWITCH" "$rootfs" /system/bin/init \
        >>"$LOG" 2>&1 &
    child=$!
    printf '%s\n' "$child" > "$PIDFILE"
    set_state "running"

    say "  guest init started, pid $child (host namespace)"
    say "  waiting for it to establish its namespace"
    sleep 3 2>/dev/null

    if kill -0 "$child" 2>/dev/null; then
        say "  guest alive"
        # Capture the namespace fds for nsenter-based cleanup.
        for n in mnt pid ipc uts net; do
            ln -sf "/proc/$child/ns/$n" "$NSFILE.$n" 2>/dev/null
        done
        say "  namespace handles: $NSFILE.*"
        say
        say "to return to the host:  sh $0 return"
    else
        say "  guest init exited immediately - see $LOG"
        say "  returning to the host"
        do_return
        exit 1
    fi
}

# --------------------------------------------------------------- return ----
do_return() {
    require_root

    say "returning to the host"

    pid=$(cat "$PIDFILE" 2>/dev/null || echo "")
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        say "  killing guest init pid $pid"
        # Kill the process group, not just the pid: the guest's children are
        # in its PID namespace but still visible from here.
        run kill -TERM "-$pid" 2>/dev/null || run kill -TERM "$pid" 2>/dev/null || true
        sleep 2 2>/dev/null
        if kill -0 "$pid" 2>/dev/null; then
            say "  still alive, sending SIGKILL"
            run kill -KILL "-$pid" 2>/dev/null || run kill -KILL "$pid" 2>/dev/null || true
        fi
    elif [ -n "$pid" ]; then
        say "  guest init $pid already gone"
    else
        say "  no guest pid recorded"
    fi

    rm -f "$PIDFILE" "$NSFILE".* 2>/dev/null

    # Unmount in reverse order, via setup_guest.sh so there is one teardown
    # implementation rather than two that can disagree.
    if [ "$DRY" = 1 ]; then
        say "  [dry] sh $HERE/setup_guest.sh --unmount"
    else
        sh "$HERE/setup_guest.sh" --unmount || \
            say "  WARNING: teardown reported a problem - check /proc/mounts"
    fi

    host_display_start
    freeze_host 0

    set_state "idle"
    say "returned. host state:"
    say "  zygote:         $(getprop init.svc.zygote 2>/dev/null || echo unknown)"
    say "  surfaceflinger: $(getprop init.svc.surfaceflinger 2>/dev/null || echo unknown)"
}

# --------------------------------------------------------------- status ----
do_status() {
    say "state:  $(get_state)"
    say "base:   $BASE"
    say "cgroup: $(cgroup_version)"
    pid=$(cat "$PIDFILE" 2>/dev/null || echo "")
    if [ -n "$pid" ]; then
        if kill -0 "$pid" 2>/dev/null; then
            say "guest:  pid $pid (alive)"
        else
            say "guest:  pid $pid (dead, stale pidfile)"
        fi
    else
        say "guest:  not running"
    fi
    say "host zygote:         $(getprop init.svc.zygote 2>/dev/null || echo unknown)"
    say "host surfaceflinger: $(getprop init.svc.surfaceflinger 2>/dev/null || echo unknown)"

    # A stale mount stack after a crash is the most common bad state.
    if [ -f "$STACK" ]; then
        n=$(wc -l < "$STACK" 2>/dev/null || echo 0)
        say "mount stack: $n entr(y/ies) recorded"
        live=0
        while IFS= read -r m; do
            [ -n "$m" ] || continue
            awk -v p="$m" '$2==p{found=1} END{exit !found}' /proc/self/mounts 2>/dev/null && live=$((live + 1))
        done < "$STACK"
        say "             $live still mounted"
        [ "$live" -gt 0 ] && say "  -> run 'sh $0 return' to clean up"
    else
        say "mount stack: none"
    fi

    # Leaked mounts under the base that are not in the stack are worth naming.
    leaked=$(awk -v b="$BASE" 'index($2, b"/")==1 {print $2}' /proc/self/mounts 2>/dev/null)
    if [ -n "$leaked" ]; then
        say "mounts under \$BASE:"
        printf '%s\n' "$leaked" | sed 's/^/  /'
    fi
}

case "$ACTION" in
    enter)  do_enter ;;
    return) do_return ;;
    status) do_status ;;
    '')     echo "usage: $0 {enter|return|status} [--dry-run]" >&2; exit 2 ;;
    *)      echo "$0: unknown action: $ACTION" >&2; exit 2 ;;
esac
