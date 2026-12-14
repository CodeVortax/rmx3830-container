/*
 * key_watcher.c - escape hatch for the RMX3830 container.
 *
 * Watches /dev/input/event* for a sustained hold of KEY_VOLUMEUP +
 * KEY_VOLUMEDOWN, and on a successful hold runs the return sequence so the
 * phone goes back to the host even if the guest's framework has hung.
 *
 * BUILD (static glibc, NOT the NDK - see the note below):
 *   aarch64-linux-gnu-gcc -static -O2 -o key_watcher key_watcher.c
 *
 * Why not aarch64-linux-android: input_event handling is fine in bionic, but
 * the return path this binary triggers lives in a guest whose /system is an
 * overlay, and a bionic binary links libc.so which does not exist there. A
 * static binary avoids the whole question. See docs/architecture.md.
 *
 * USAGE:
 *   key_watcher [-h] [-d device] [-t hold_ms] [-c cmd] [-v]
 *
 *   -h          help
 *   -d <path>   watch only this device (default: every /dev/input/event*)
 *   -t <ms>     hold duration required (default 3000)
 *   -c <cmd>    command to run on trigger (default: bin/container_ctl.sh return)
 *   -v          verbose: log every key event (for mapping keys on a new phone)
 *
 * EXIT: 0 on a normal signal-exit, 1 on setup failure, 2 usage.
 *
 * NOTE ON EXCLUSIVE READS
 *   InputFlinger on the host normally has these devices open. Multiple open
 *   fds on an evdev node each get their own event queue, so this daemon
 *   coexisting with the host is fine - it does NOT need an exclusive grab, and
 *   it must never try to take one (that would break the host's input).
 *   If the guest also holds the display, this still works: /dev/input is
 *   shared, not owned by the compositor.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_DEVS 32
#define DEFAULTHOLD_MS 3000
#define DEFAULTCMD "bin/container_ctl.sh return"
#define GLOB_PREFIX "/dev/input/event"

static volatile sig_atomic_t g_stop = 0;
static int g_verbose = 0;

static void on_signal(int sig)
{
    (void)sig;
    g_stop = 1;
}

static void logmsg(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    if (g_verbose) {
        fprintf(stderr, "key_watcher: ");
        vfprintf(stderr, fmt, ap);
        fprintf(stderr, "\n");
    }
    va_end(ap);
}

static long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

/*
 * Both volume keys are tracked per-device. A "device" here is one evdev node;
 * on a phone both volume keys are normally on the same node, but some vendor
 * builds split them across nodes, so we also keep a global view.
 */
struct devstate {
    int fd;
    char path[64];
    int up_down;    /* KEY_VOLUMEUP currently held */
    int dn_down;    /* KEY_VOLUMEDOWN currently held */
    long both_since;/* ms when both became held, 0 = not both */
};

static int g_up_down = 0;
static int g_dn_down = 0;
static long g_both_since = 0;
/* Set once a trigger has fired; cleared only after both keys come back up.
 * Without this the daemon re-ran the return command on every poll tick while
 * the keys stayed held - which the functional test caught. */
static int g_fired = 0;

static int scan_devices(struct devstate *devs, int max)
{
    int n = 0;
    char path[64];
    for (int i = 0; i < 64 && n < max; i++) {
        snprintf(path, sizeof(path), "%s%d", GLOB_PREFIX, i);
        int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0)
            continue;
        /* Confirm it is an evdev node, not just any file. Skipped under
         * -DKEY_WATCHER_TESTING, where the "device" is a FIFO: ioctl cannot
         * work on one, and the hold logic is what the test exercises. */
#ifndef KEY_WATCHER_TESTING
        unsigned long ver = 0;
        if (ioctl(fd, EVIOCGVERSION, &ver) < 0) {
            close(fd);
            continue;
        }
#else
        unsigned long ver = 0;
#endif
        devs[n].fd = fd;
        snprintf(devs[n].path, sizeof(devs[n].path), "%s", path);
        devs[n].up_down = 0;
        devs[n].dn_down = 0;
        devs[n].both_since = 0;
        if (g_verbose)
            fprintf(stderr, "key_watcher: watching %s (evdev %lx)\n", path, ver);
        n++;
    }
    return n;
}

static void run_return(const char *cmd)
{
    fprintf(stderr, "key_watcher: hold detected, running: %s\n", cmd);
    pid_t pid = fork();
    if (pid < 0) {
        fprintf(stderr, "key_watcher: fork failed: %s\n", strerror(errno));
        return;
    }
    if (pid == 0) {
        /* Detach from the guest's session so the return survives our exit. */
        setsid();
        execl("/system/bin/sh", "sh", "-c", cmd, (char *)NULL);
        /* Not Android, or sh moved: fall back to /bin/sh then PATH. */
        execl("/bin/sh", "sh", "-c", cmd, (char *)NULL);
        execlp("sh", "sh", "-c", cmd, (char *)NULL);
        _exit(127);
    }
    /* Do not wait: the return sequence is long-running and we may be killed
     * by it. Log the pid so a stuck return can be found. */
    fprintf(stderr, "key_watcher: return started as pid %d\n", (int)pid);
}

static void handle_event(const struct input_event *ev)
{
    if (ev->type != EV_KEY)
        return;
    if (ev->code != KEY_VOLUMEUP && ev->code != KEY_VOLUMEDOWN)
        return;

    int pressed = (ev->value == 1);
    int released = (ev->value == 0);
    int repeat = (ev->value == 2);

    if (ev->code == KEY_VOLUMEUP) {
        if (pressed) g_up_down = 1;
        else if (released) g_up_down = 0;
    } else {
        if (pressed) g_dn_down = 1;
        else if (released) g_dn_down = 0;
    }
    if (repeat)
        return;

    logmsg("key %s %s", ev->code == KEY_VOLUMEUP ? "VOLUMEUP" : "VOLUMEDOWN",
           g_up_down && g_dn_down ? "(both held)" : "");

    if (g_up_down && g_dn_down) {
        if (g_both_since == 0)
            g_both_since = now_ms();
    } else {
        if (g_both_since != 0)
            logmsg("hold released early");
        g_both_since = 0;
        /* Both keys are up: re-arm the latch so a second hold fires again. */
        g_fired = 0;
    }
}

static void usage(FILE *out)
{
    fprintf(out,
        "usage: key_watcher [-v] [-d device] [-t hold_ms] [-c command]\n"
        "\n"
        "  -d <path>  watch a single device (default: scan /dev/input/event*)\n"
        "  -t <ms>    required hold duration (default %d)\n"
        "  -c <cmd>   command to run on trigger\n"
        "             (default: %s)\n"
        "  -v         verbose\n"
        "  -h         this help\n"
        "\n"
        "Hold Volume Up + Volume Down for the configured time to return to the\n"
        "host system even if the guest framework has hung.\n",
        DEFAULTHOLD_MS, DEFAULTCMD);
}

int main(int argc, char **argv)
{
    long hold_ms = DEFAULTHOLD_MS;
    const char *cmd = DEFAULTCMD;
    const char *only = NULL;
    int opt;

    while ((opt = getopt(argc, argv, "hvd:t:c:")) != -1) {
        switch (opt) {
        case 'h': usage(stdout); return 0;
        case 'v': g_verbose = 1; break;
        case 'd': only = optarg; break;
        case 't':
            hold_ms = strtol(optarg, NULL, 10);
            if (hold_ms <= 0 || hold_ms > 60000) {
                fprintf(stderr, "key_watcher: hold_ms must be 1..60000\n");
                return 2;
            }
            break;
        case 'c': cmd = optarg; break;
        default: usage(stderr); return 2;
        }
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    struct devstate devs[MAX_DEVS];
    int ndevs = 0;

    if (only) {
        int fd = open(only, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) {
            fprintf(stderr, "key_watcher: cannot open %s: %s\n", only,
                    strerror(errno));
            return 1;
        }
        unsigned long ver = 0;
#ifndef KEY_WATCHER_TESTING
        if (ioctl(fd, EVIOCGVERSION, &ver) < 0) {
            fprintf(stderr, "key_watcher: %s is not an evdev device\n", only);
            close(fd);
            return 1;
        }
#endif
        devs[0].fd = fd;
        snprintf(devs[0].path, sizeof(devs[0].path), "%s", only);
        devs[0].up_down = devs[0].dn_down = 0;
        devs[0].both_since = 0;
        ndevs = 1;
    } else {
        ndevs = scan_devices(devs, MAX_DEVS);
    }

    if (ndevs == 0) {
        fprintf(stderr,
                "key_watcher: no input devices found under %s*\n"
                "  The escape hatch cannot work without /dev/input. Check the\n"
                "  audit's section 9 and whether InputFlinger owns the nodes.\n",
                GLOB_PREFIX);
        return 1;
    }

    fprintf(stderr, "key_watcher: %d device(s), hold both volume keys for %ld ms\n",
            ndevs, hold_ms);

    struct pollfd pfds[MAX_DEVS];
    for (;;) {
        if (g_stop)
            break;

        for (int i = 0; i < ndevs; i++) {
            pfds[i].fd = devs[i].fd;
            pfds[i].events = POLLIN;
            pfds[i].revents = 0;
        }

        int timeout = 200;
        if (g_both_since > 0 && !g_fired) {
            long elapsed = now_ms() - g_both_since;
            if (elapsed >= hold_ms) {
                run_return(cmd);
                /* Latch: do not trigger again until the keys are released. */
                g_fired = 1;
            } else {
                long left = hold_ms - elapsed;
                timeout = (int)(left < 200 ? left : 200);
            }
        }

        int n = poll(pfds, (nfds_t)ndevs, timeout);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            fprintf(stderr, "key_watcher: poll: %s\n", strerror(errno));
            break;
        }
        if (n == 0)
            continue;

        for (int i = 0; i < ndevs; i++) {
            if (!(pfds[i].revents & POLLIN))
                continue;
            struct input_event ev;
            ssize_t got;
            while ((got = read(devs[i].fd, &ev, sizeof(ev))) == (ssize_t)sizeof(ev))
                handle_event(&ev);
            if (got < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
                fprintf(stderr, "key_watcher: read %s: %s\n", devs[i].path,
                        strerror(errno));
            }
        }

        /* Latch is cleared in handle_event() once both keys are released. */
    }

    for (int i = 0; i < ndevs; i++)
        close(devs[i].fd);
    fprintf(stderr, "key_watcher: stopped\n");
    return 0;
}
