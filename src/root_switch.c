/*
 * root_switch.c - replace the namespace root and exec the guest init.
 *
 * This is intentionally a small static helper.  chroot leaves the host root
 * reachable from the guest namespace; pivot_root followed by a detached
 * unmount does not.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/mount.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/syscall.h>
#include <sys/stat.h>
#include <unistd.h>

static void fail(const char *what)
{
    fprintf(stderr, "root_switch: %s: %s\n", what, strerror(errno));
    exit(1);
}

int main(int argc, char **argv)
{
    const char *newroot;
    const char *init;
    char *init_argv[2];

    if (argc != 2 && argc != 3) {
        fprintf(stderr, "usage: %s NEWROOT [INIT]\n", argv[0]);
        return 2;
    }
    newroot = argv[1];
    init = argc == 3 ? argv[2] : "/system/bin/init";
    init_argv[0] = (char *)init;
    init_argv[1] = NULL;
    if (chdir(newroot) < 0)
        fail("chdir new root");

    /* Do not allow a shared host mount propagation tree into the guest. */
    if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) < 0)
        fail("make mounts private");
    if (mkdir("oldroot", 0700) < 0 && errno != EEXIST)
        fail("create old root directory");
    if (syscall(SYS_pivot_root, ".", "oldroot") < 0)
        fail("pivot_root");
    if (chdir("/") < 0)
        fail("chdir /");
    if (umount2("/oldroot", MNT_DETACH) < 0)
        fail("detach old root");
    if (rmdir("/oldroot") < 0 && errno != ENOENT)
        fail("remove old root directory");

    execv(init, init_argv);
    fprintf(stderr, "root_switch: exec %s: %s\n", init, strerror(errno));
    return 1;
}
