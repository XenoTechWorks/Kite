/* Sandboxes, checked the way bubblewrap (Flatpak's sandbox) makes one: as an ordinary user, a child
 * takes a user namespace and a mount namespace of its own, builds a new root out of a tmpfs and bind
 * mounts, pivots into it, and sets a seccomp filter. It must see only what it was given, its
 * mounts must not show up outside, and the filter must decide its system calls. Prints one line per
 * check and "sandbox: N/N passed"; it passes on Linux too (with unprivileged user namespaces, and
 * the test at /bin/sandbox-test, which the exec check runs).
 *
 * It's built static, so it also runs as a Flatpak app with an empty runtime: `--probe` says what it
 * sees from inside (tests/flatpak.py). `--as-nobody PROGRAM...` runs a program as nobody. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sched.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <grp.h>
#include <unistd.h>

static int passed, total;

static void check(const char *what, int ok) {
    total++;
    passed += ok;
    printf("  %s %s\n", ok ? "ok  " : "FAIL", what);
    fflush(stdout);
}

static int exists(const char *path) {
    struct stat st;
    return stat(path, &st) == 0;
}

static void write_file(const char *path, const char *text) {
    int fd = open(path, O_WRONLY);
    if (fd >= 0) {
        if (write(fd, text, strlen(text)) < 0) {}
        close(fd);
    }
}

/* In the child: builds the sandbox, checking as it goes. Stops at the first step the rest needs. */
static void inside(void) {
    char map[64];
    uid_t uid = getuid();
    gid_t gid = getgid();
    int ok = unshare(CLONE_NEWUSER | CLONE_NEWNS) == 0;
    check("an ordinary user can make a user and mount namespace", ok);
    if (!ok) return;
    snprintf(map, sizeof map, "%u %u 1\n", uid, uid);
    write_file("/proc/self/uid_map", map);
    write_file("/proc/self/setgroups", "deny\n");
    snprintf(map, sizeof map, "%u %u 1\n", gid, gid);
    write_file("/proc/self/gid_map", map);

    /* As bubblewrap: a tmpfs, a new root in it, pivot, bind what's wanted, pivot again. */
    check("mounts can be made private to it", mount(NULL, "/", NULL, MS_SLAVE | MS_REC, NULL) == 0);
    ok = mount("tmpfs", "/tmp", "tmpfs", MS_NODEV | MS_NOSUID, NULL) == 0;
    check("it can mount a tmpfs", ok);
    if (!ok) return;
    ok = chdir("/tmp") == 0 && mkdir("newroot", 0755) == 0 && mkdir("oldroot", 0755) == 0 &&
         mount("newroot", "newroot", NULL, MS_BIND | MS_REC, NULL) == 0;
    check("and bind a folder onto itself", ok);
    if (!ok) return;
    ok = syscall(SYS_pivot_root, "/tmp", "oldroot") == 0 && chdir("/") == 0;
    check("pivot_root makes the tmpfs its root", ok);
    if (!ok) return;
    ok = 1;
    for (const char **d = (const char *[]){"bin", "lib", "lib64", "usr", NULL}; *d; d++) {
        char from[64], to[64];
        snprintf(from, sizeof from, "/oldroot/%s", *d);
        snprintf(to, sizeof to, "/newroot/%s", *d);
        mkdir(to, 0755);
        ok &= mount(from, to, NULL, MS_BIND | MS_REC, NULL) == 0;
    }
    check("the old root's folders can be bound into the new one", ok);
    check("the old root can be detached", umount2("/oldroot", MNT_DETACH) == 0);
    int oldroot = open("/", O_DIRECTORY | O_RDONLY);
    ok = chdir("/newroot") == 0 && syscall(SYS_pivot_root, ".", ".") == 0 && fchdir(oldroot) == 0 &&
         umount2(".", MNT_DETACH) == 0 && chdir("/") == 0;
    close(oldroot);
    check("pivot_root(\".\", \".\") and an unmount leave only the new root", ok);
    if (!ok) return;

    /* What it sees now. */
    check("it sees what it was given", exists("/bin/ls") && exists("/usr"));
    check("and nothing else", !exists("/etc/passwd") && !exists("/root") && !exists("/newroot") && !exists("/oldroot"));

    /* A seccomp filter: getppid() fails with EPERM, everything else goes. */
    struct sock_filter filter[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0xc000003e, 1, 0),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_getppid, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    struct sock_fprog prog = { .len = sizeof filter / sizeof filter[0], .filter = filter };
    ok = prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0 && prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog) == 0;
    check("it can set a seccomp filter", ok);
    if (!ok) return;
    errno = 0;
    long r = syscall(SYS_getppid);
    check("the filter fails the call it names, with its error", r == -1 && errno == EPERM);
    check("and lets the others through", getpid() > 0);
    pid_t child = fork();
    if (child == 0) {
        execl("/bin/sandbox-test", "sandbox-test", "--getppid", (char *)NULL);
        _exit(2);
    }
    int status = 0;
    waitpid(child, &status, 0);
    check("its children keep it, past exec", WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

int main(int argc, char **argv) {
    /* sandbox-test --as-nobody program args...: runs a program as nobody (for trying bwrap). */
    if (argc > 2 && strcmp(argv[1], "--as-nobody") == 0) {
        if (setgroups(0, NULL) != 0 || setgid(65534) != 0 || setuid(65534) != 0) return 126;
        execvp(argv[2], argv + 2);
        return 127;
    }
    /* sandbox-test --probe: what a sandboxed program can see (tests/flatpak.py runs it as an app). */
    if (argc > 1 && strcmp(argv[1], "--probe") == 0) {
        printf("probe: args");
        for (int i = 2; i < argc; i++) printf(" %s", argv[i]);
        /* (Flatpak makes an /etc/passwd of its own, and folders in the home folder, for the app's data
         * in ~/.var/app: what's the system's is its programs, and the user's files are those in
         * root's home folder on Kite, its README and the packages it installed.) */
        printf("\nprobe: the system's programs %s\n", exists("/bin/pkg") ? "visible" : "hidden");
        printf("probe: the user's files %s\n", exists("/root/README.txt") || exists("/root/.local/software") ? "visible" : "hidden");
        printf("probe: its own files %s\n", exists("/app/bin/probe") ? "at /app" : "missing");
        printf("probe: /proc %s\n", exists("/proc/self/status") ? "mounted" : "missing");
        printf("probe: no new privileges %s\n", prctl(PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 1 ? "on" : "off");
        printf("probe: seccomp %s\n", prctl(PR_GET_SECCOMP, 0, 0, 0, 0) == 2 ? "filtering" : "off");
        if (argc > 2 && strcmp(argv[2], "--mounts") == 0) { /* what's mounted, as it sees it */
            char buf[16384];
            int fd = open("/proc/self/mountinfo", O_RDONLY);
            ssize_t n = fd >= 0 ? read(fd, buf, sizeof buf - 1) : -1;
            printf("%.*s", (int)(n > 0 ? n : 0), buf);
        }
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "--getppid") == 0) {
        errno = 0;
        return syscall(SYS_getppid) == -1 && errno == EPERM ? 0 : 1;
    }
    if (getuid() == 0) {
        /* As root, the checks would pass for the wrong reason: run them as nobody. */
        if (setgid(65534) != 0 || setuid(65534) != 0) {
            printf("  can't become nobody\n");
            return 1;
        }
    }
    int counts[2];
    if (pipe(counts) != 0) return 1;
    pid_t child = fork();
    if (child == 0) {
        inside();
        int both[2] = {passed, total};
        if (write(counts[1], both, sizeof both) < 0) {}
        _exit(0);
    }
    close(counts[1]);
    int both[2] = {0, 0};
    int got = read(counts[0], both, sizeof both) == sizeof both;
    int status = 0;
    waitpid(child, &status, 0);
    if (!got) printf("  the sandboxed child died (%s %d)\n", WIFSIGNALED(status) ? "signal" : "status",
                     WIFSIGNALED(status) ? WTERMSIG(status) : WEXITSTATUS(status));
    passed += both[0];
    total += both[1];
    check("the sandboxed child finished", got);

    /* The parent never saw any of it. */
    check("its mounts don't show outside", !exists("/tmp/newroot") && !exists("/tmp/oldroot"));
    printf("sandbox: %d/%d passed\n", passed, total);
    return passed == total ? 0 : 1;
}
