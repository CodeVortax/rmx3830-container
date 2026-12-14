#!/bin/sh
# build.sh - build the static native helpers.
#
# The helpers MUST be static glibc, not NDK/bionic:
#   * pivot_root/setns/unshare have no bionic wrappers
#   * a bionic binary links libc.so, which is not visible to a guest whose
#     /system is the overlay (on the host it lives under /apex)
#
# Cross toolchain (on a PC):
#   apt install gcc-aarch64-linux-gnu
#   bin/build.sh
#
# On the phone in Termux:
#   pkg install gcc        # targets bionic: links, but is NOT suitable for
#                          # running inside the guest. Use it only to type-check:
#   bin/build.sh --check

set -eu

CC_AARCH64=${CC_AARCH64:-aarch64-linux-gnu-gcc}
SYSROOT=${SYSROOT:-}
OUT=${OUT:-out}
SRC=src

# Some cross toolchains put the target's headers under /usr/<triple> without
# making that the default sysroot. SYSROOT makes the choice explicit.
cross_cc() {
    if [ -n "$SYSROOT" ]; then
        "$CC_AARCH64" --sysroot="$SYSROOT" "$@"
    else
        "$CC_AARCH64" "$@"
    fi
}

CHECK_ONLY=0
for a in "$@"; do
    case "$a" in
        --check) CHECK_ONLY=1 ;;
        --help|-h) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "build.sh: unknown argument: $a" >&2; exit 2 ;;
    esac
done

mkdir -p "$OUT"

if [ "$CHECK_ONLY" = 1 ]; then
    echo "type-check only (bionic/ndk target; not for distribution)"
    cc=${CC:-cc}
    command -v "$cc" >/dev/null 2>&1 || { echo "no compiler: $cc" >&2; exit 1; }
    for src in key_watcher root_switch; do
        "$cc" -c -O2 -Wall -Wextra -Wno-unused-parameter -o "$OUT/$src.o" \
              "$SRC/$src.c"
        echo "  compiled $OUT/$src.o"
    done
    echo "  (link step skipped: static libc for the guest needs the cross toolchain)"
    exit 0
fi

if ! command -v "$CC_AARCH64" >/dev/null 2>&1; then
    cat >&2 <<EOF
no $CC_AARCH64 on PATH.

  On a PC:    apt install gcc-aarch64-linux-gnu && bin/build.sh
  Type-check: bin/build.sh --check   (Termux gcc; links against bionic,
                                      do not run the result in the guest)

The helpers are deliberately not built with the NDK - see the note at the top
of this file and docs/architecture.md.
EOF
    exit 1
fi

echo "building static aarch64 helpers"
cross_cc -static -O2 -Wall -Wextra -Wno-unused-parameter \
    -o "$OUT/key_watcher" "$SRC/key_watcher.c"
echo "  $OUT/key_watcher"
cross_cc -static -O2 -Wall -Wextra -Wno-unused-parameter \
    -o "$OUT/root_switch" "$SRC/root_switch.c"
echo "  $OUT/root_switch"

# Verify it really is static: a dynamic binary would fail inside the guest
# with "no such file or directory" on the interpreter, which is a confusing
# error to debug at boot time.
if command -v file >/dev/null 2>&1; then
    file "$OUT/key_watcher" | sed 's/^/  /'
    case "$(file -b "$OUT/key_watcher")" in
        *"statically linked"*) : ;;
        *) echo "  ERROR: not statically linked - it will not run in the guest" >&2
           exit 1 ;;
    esac
    file "$OUT/root_switch" | sed 's/^/  /'
    case "$(file -b "$OUT/root_switch")" in
        *"statically linked"*) : ;;
        *) echo "  ERROR: root_switch is not statically linked" >&2; exit 1 ;;
    esac
fi

echo "done."
