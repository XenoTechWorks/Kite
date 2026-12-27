// fork without copying: parent and child share their private pages until one of them writes
// (copy-on-write). Each must still see only its own writes, whoever writes first, whether the
// program writes or the kernel does for it (read() into a buffer), and through mprotect.
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

static int passed, total;
static void check(const char *name, int ok) {
    total++;
    passed += ok;
    printf("%s  %s\n", ok ? "ok  " : "FAIL", name);
}

// Runs `child` in a forked child; true if it exited with 0.
static int in_child(int (*child)(void *), void *arg) {
    pid_t pid = fork();
    if (pid == 0) _exit(child(arg));
    int status;
    return pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static volatile int global = 1;
static int child_writes_global(void *arg) { (void)arg; global = 2; return global == 2 ? 0 : 1; }

static int child_sees_old(void *arg) {
    // The parent writes after fork: the child, sleeping first, still sees what was there.
    char *p = arg;
    usleep(200000);
    return p[0] == 'a' ? 0 : 1;
}

static int child_reads_into(void *arg) {
    // The kernel writes into a copy-on-write page for the child (read from a pipe).
    char *p = arg;
    int fds[2];
    if (pipe(fds)) return 1;
    if (write(fds[1], "kernel", 6) != 6) return 1;
    if (read(fds[0], p, 6) != 6) return 1;
    return memcmp(p, "kernel", 6) == 0 ? 0 : 1;
}

static int grandchild_chain(void *arg) {
    // Three owners of one page (parent, child, grandchild): each write stays where it was made.
    char *p = arg;
    pid_t pid = fork();
    if (pid == 0) { p[0] = 'g'; _exit(p[0] == 'g' ? 0 : 1); }
    int status;
    waitpid(pid, &status, 0);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) return 1;
    if (p[0] != 'a') return 2;
    p[0] = 'c';
    return p[0] == 'c' ? 0 : 3;
}

static int child_idle(void *arg) { (void)arg; return 0; }

int main(void) {
    check("a child's write to a global stays in the child", in_child(child_writes_global, NULL) && global == 1);

    const size_t page = 4096;
    char *p = mmap(NULL, 4 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) return 1;
    memset(p, 'a', 4 * page);

    // The parent writes while the child still holds the page.
    pid_t pid = fork();
    if (pid == 0) _exit(child_sees_old(p));
    p[0] = 'P';
    int status;
    waitpid(pid, &status, 0);
    check("the parent's write after fork doesn't reach the child", WIFEXITED(status) && WEXITSTATUS(status) == 0);
    check("and the parent keeps it", p[0] == 'P');
    p[0] = 'a';

    check("the kernel's write (read from a pipe) into a shared page stays in the child",
          in_child(child_reads_into, p + page) && p[page] == 'a');
    check("parent, child and grandchild each keep their own writes", in_child(grandchild_chain, p) && p[0] == 'a');

    // Read-only at fork, made writable after: still copied on the first write.
    mprotect(p + 2 * page, page, PROT_READ);
    pid = fork();
    if (pid == 0) {
        mprotect(p + 2 * page, page, PROT_READ | PROT_WRITE);
        p[2 * page] = 'm';
        _exit(p[2 * page] == 'm' ? 0 : 1);
    }
    waitpid(pid, &status, 0);
    check("a page made writable after fork is copied, not written through",
          WIFEXITED(status) && WEXITSTATUS(status) == 0 && p[2 * page] == 'a');
    mprotect(p + 2 * page, page, PROT_READ | PROT_WRITE);

    // A page the child left: the parent's write keeps it, uncopied, and works.
    in_child(child_idle, NULL);
    p[3 * page] = 'z';
    check("writing after the child ended", p[3 * page] == 'z');

    // Without copy-on-write, 8 children of a parent with 256 MiB in use need 2 GiB more.
    size_t big = 256UL << 20;
    char *b = mmap(NULL, big, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    int forked = 0;
    if (b != MAP_FAILED) {
        for (size_t i = 0; i < big; i += page) b[i] = (char)i;
        pid_t kids[8];
        for (; forked < 8; forked++) {
            kids[forked] = fork();
            if (kids[forked] == 0) { usleep(300000); _exit(b[page * 5] == (char)(page * 5) ? 0 : 1); }
            if (kids[forked] < 0) break;
        }
        int all_ok = 1;
        for (int i = 0; i < forked; i++) {
            waitpid(kids[i], &status, 0);
            all_ok &= WIFEXITED(status) && WEXITSTATUS(status) == 0;
        }
        check("8 forks of a process using 256 MiB, at once", forked == 8 && all_ok);
    } else {
        check("8 forks of a process using 256 MiB, at once", 0);
    }

    printf("cow: %d/%d passed\n", passed, total);
    return passed == total ? 0 : 1;
}
