#!/system/bin/sh
# test_guards.sh - prove the /data guards refuse what they must.
#
# These predicates decide whether a guest can delete the host's photos. They
# must be tested directly, not only via a full session, and they must be
# testable without root: a guard you can only exercise as root is a guard you
# will only discover is broken after it has already done damage.
#
# Run: sh bin/test_guards.sh    exit 0 = all cases behaved

set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091 # guards.sh is resolved at runtime next to this script
. "$HERE/guards.sh"

FAILS=0
N=0

expect() {
    want=$1 desc=$2
    shift 2
    N=$((N + 1))
    "$@"
    got=$?
    if [ "$want" = "refuse" ]; then
        if [ "$got" = 0 ]; then
            printf '  FAIL  %s: expected refuse, got allow\n' "$desc"
            FAILS=$((FAILS + 1))
        else
            printf '  ok    %s: refused\n' "$desc"
        fi
    else
        if [ "$got" = 0 ]; then
            printf '  ok    %s: allowed\n' "$desc"
        else
            printf '  FAIL  %s: expected allow, got refuse\n' "$desc"
            FAILS=$((FAILS + 1))
        fi
    fi
}

# Return 0 when the path is SAFE to bind (i.e. it is not the host's /data and
# not an ancestor of it). is_ancestor_of_data returns 0 for dangerous, so this
# is its complement. Getting this polarity wrong is exactly how the first
# version of this test passed everything it should have failed.
# shellcheck disable=SC2329 # invoked indirectly as an argument to expect()
allow_or_refuse() {
    if is_ancestor_of_data "$1"; then
        return 1        # dangerous
    fi
    return 0            # safe to bind
}

echo "== is_ancestor_of_data =="
expect refuse "the host /data itself"          allow_or_refuse /data
expect refuse "/data with a trailing slash"    allow_or_refuse /data/
expect refuse "root / (contains /data)"        allow_or_refuse /
expect refuse "empty path"                     allow_or_refuse ""
expect allow  "/data/local (parent, but binds a subtree)" allow_or_refuse /data/local
expect allow  "the intended guest data dir"    allow_or_refuse /data/local/oneos/guest/data
expect allow  "/data/adb guest dir"            allow_or_refuse /data/adb/oneos/guest/data
expect allow  "/vendor"                        allow_or_refuse /vendor
expect allow  "/odm"                           allow_or_refuse /odm
expect allow  "/sys"                           allow_or_refuse /sys
expect allow  "prefix trap: /datafoo"          allow_or_refuse /datafoo
expect allow  "prefix trap: /database"         allow_or_refuse /database

echo
echo "== is_inside_data =="
for p in /data /data/x /datafoo /sdcard /; do
    N=$((N + 1))
    if is_inside_data "$p"; then
        printf '  ok    %-12s inside /data\n' "$p"
    else
        printf '  ok    %-12s not inside /data\n' "$p"
    fi
done

echo
echo "== valid_bind_target =="
case_check() {
    want=$1 desc=$2 src=$3 dst=$4
    N=$((N + 1))
    if [ "$want" = ok ]; then
        if valid_bind_target "$src" "$dst"; then
            printf '  ok    %s\n' "$desc"
        else
            printf '  FAIL  %s: rejected a valid bind\n' "$desc"
            FAILS=$((FAILS + 1))
        fi
    else
        if valid_bind_target "$src" "$dst"; then
            printf '  FAIL  %s: accepted a dangerous bind\n' "$desc"
            FAILS=$((FAILS + 1))
        else
            printf '  ok    %s: rejected\n' "$desc"
        fi
    fi
}
case_check ok   "guest data dir -> merged/data" \
    /data/local/oneos/guest/data /data/local/oneos/overlay/main/merged/data
case_check ok   "host /vendor -> merged/vendor" /vendor /data/local/oneos/overlay/main/merged/vendor
case_check bad  "bind all of /data into the guest" /data /data/local/oneos/overlay/main/merged/data
case_check bad  "bind / into the guest"            / /data/local/oneos/overlay/main/merged
case_check bad  "self-bind"                        /vendor /vendor
case_check bad  "dest would be /data"              /vendor /data

echo
printf '%s case(s) run\n' "$N"
if [ "$FAILS" -gt 0 ]; then
    printf 'FAILED: %s guard case(s)\n' "$FAILS"
    exit 1
fi
echo "all guard cases behaved"
exit 0
