#!/system/bin/sh
# guards.sh - the safety predicates the container scripts share.
#
# Sourced, not executed. Kept separate so bin/test_guards.sh can test them
# without root and without mounting anything: these are the checks that decide
# whether a guest can reach the host's /data, so they need tests of their own.

# is_ancestor_of_data <path> - true (0) if binding <path> would expose the
# host's /data to a guest. False (1) if it is safe.
#
# Refused:
#   /                        contains /data
#   /data                    is the data dir
#   /data/                   trailing slash variant
#   /                        (and any other ancestor)
#   ""                       empty path is a bug, treat as dangerous
#
# Allowed:
#   /data/local/oneos/guest/data     inside /data, the intended bind
#   /data/adb/oneos/guest/data       ditto
#   /vendor /odm /sys /dev           unrelated trees
#   /datafoo                         NOT an ancestor of /data (prefix trap)
is_ancestor_of_data() {
    p=${1:-}
    case "$p" in
        '') return 0 ;;                     # empty: refuse
        /)  return 0 ;;                     # root contains /data
    esac
    case "$p" in
        */) p=${p%/} ;;                     # strip one trailing slash
    esac
    [ "$p" = "/data" ] && return 0
    # Ancestor check: is p the leading component path of /data?
    # Require the separator so /datafoo does not match.
    # shellcheck disable=SC2194 # constant is intentional: match p as a prefix
    case "/data/" in
        "$p"/*) return 0 ;;
    esac
    return 1
}

# is_inside_data <path> - true if the path is under /data (the safe, intended
# case for a guest bind). Used for reporting and for the mountpoint checks.
is_inside_data() {
    p=${1:-}
    case "$p" in
        /data|/data/) return 0 ;;
        /data/*)      return 0 ;;
    esac
    return 1
}

# valid_bind_target <src> <dst> - the full precondition for one bind:
# src must not expose /data, dst must not be /data or an ancestor, and the
# two must not be the same path (a self-bind is always a bug).
valid_bind_target() {
    src=${1:-} dst=${2:-}
    is_ancestor_of_data "$src" && return 1
    is_ancestor_of_data "$dst" && return 1
    [ "$src" = "$dst" ] && return 1
    return 0
}
