// Pushing the system to its limits, where bugs hide: what a program sees there must be an error
// it can handle (ENOSPC, ENOMEM, a NULL from malloc, EAGAIN), never a kernel panic or a hang.
// Checked the same way on Linux. tests/stress.py runs it.
//
//     stress-test disk DIR     fill the disk with a file, then delete it and carry on
//     stress-test files DIR N  N files in one directory, renamed, read back, removed
//     stress-test memory       allocate until it's refused, then free it all
//     stress-test procs N      N processes at once, all collected
//     stress-test pipe MB      MB megabytes through a pipe between two processes
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static int passed, total;

static void check(const char *name, int ok) {
    total++;
    passed += ok;
    printf("%s  %s\n", ok ? "ok  " : "FAIL", name);
    fflush(stdout);
}

static int disk(const char *dir) {
    char path[512];
    snprintf(path, sizeof path, "%s/fill", dir);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return perror("open"), 1;
    static char chunk[1 << 20];
    memset(chunk, 0xAB, sizeof chunk);
    long long written = 0;
    int err = 0;
    for (;;) {
        ssize_t n = write(fd, chunk, sizeof chunk);
        if (n < 0) { err = errno; break; }
        written += n;
        if (n < (ssize_t)sizeof chunk) {
            // A short write is how a full disk shows first; the next one says why.
            n = write(fd, chunk, sizeof chunk);
            err = n < 0 ? errno : 0;
            break;
        }
    }
    close(fd);
    printf("wrote %lld MiB before: %s\n", written >> 20, strerror(err));
    check("a full disk says ENOSPC", err == ENOSPC);
    struct stat st;
    check("the file is as long as what was written", stat(path, &st) == 0 && st.st_size == written);

    // What's there reads back right: the last block written, at the end.
    fd = open(path, O_RDONLY);
    char back[4096];
    int same = fd >= 0 && pread(fd, back, sizeof back, written - (off_t)sizeof back) == (ssize_t)sizeof back;
    for (size_t i = 0; same && i < sizeof back; i++) same = back[i] == (char)0xAB;
    if (fd >= 0) close(fd);
    check("what was written before it filled up reads back", same);

    check("the full file can be deleted", unlink(path) == 0);
    snprintf(path, sizeof path, "%s/after", dir);
    fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    int ok = fd >= 0 && write(fd, chunk, sizeof chunk) == (ssize_t)sizeof chunk;
    if (fd >= 0) close(fd);
    check("after deleting, there's room again", ok);
    unlink(path);
    return 0;
}

static int files(const char *dir, int n) {
    char a[512], b[512];
    int made = 0;
    for (int i = 0; i < n; i++) {
        // Long names, so the directory needs many blocks.
        snprintf(a, sizeof a, "%s/file-with-a-rather-long-name-to-fill-directory-blocks-quickly-%05d", dir, i);
        int fd = open(a, O_WRONLY | O_CREAT | O_EXCL, 0644);
        if (fd < 0) break;
        dprintf(fd, "%d\n", i);
        close(fd);
        made++;
    }
    check("many files in one directory", made == n);
    int renamed = 0;
    for (int i = 0; i < n; i += 2) {
        snprintf(a, sizeof a, "%s/file-with-a-rather-long-name-to-fill-directory-blocks-quickly-%05d", dir, i);
        snprintf(b, sizeof b, "%s/renamed-%05d", dir, i);
        renamed += rename(a, b) == 0;
    }
    check("half of them renamed", renamed == (n + 1) / 2);
    int right = 0;
    for (int i = 0; i < n; i++) {
        if (i % 2 == 0) snprintf(a, sizeof a, "%s/renamed-%05d", dir, i);
        else snprintf(a, sizeof a, "%s/file-with-a-rather-long-name-to-fill-directory-blocks-quickly-%05d", dir, i);
        FILE *f = fopen(a, "r");
        int v = -1;
        if (f) { if (fscanf(f, "%d", &v) != 1) v = -1; fclose(f); }
        right += v == i;
    }
    check("each holds what was written to it", right == n);
    int removed = 0;
    for (int i = 0; i < n; i++) {
        if (i % 2 == 0) snprintf(a, sizeof a, "%s/renamed-%05d", dir, i);
        else snprintf(a, sizeof a, "%s/file-with-a-rather-long-name-to-fill-directory-blocks-quickly-%05d", dir, i);
        removed += unlink(a) == 0;
    }
    check("all of them removed", removed == n);
    check("the directory is empty again and can go", rmdir(dir) == 0);
    return 0;
}

static int memory(void) {
    // A child does the allocating, so whatever happens to it (refused, or killed) the parent can
    // tell, and see that memory came back.
    pid_t child = fork();
    if (child == 0) {
        size_t got = 0, step = 16 << 20;
        char *blocks[4096];
        int n = 0;
        while (n < 4096) {
            char *p = mmap(NULL, step, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
            if (p == MAP_FAILED) break;
            memset(p, 1, step); // really use it
            blocks[n++] = p;
            got += step;
        }
        printf("allocated %zu MiB before it was refused\n", got >> 20);
        for (int i = 0; i < n; i++) munmap(blocks[i], step);
        _exit(n > 0 ? 0 : 1);
    }
    int status = 0;
    waitpid(child, &status, 0);
    check("allocating until refused ends the program cleanly (refused, or killed)",
          WIFEXITED(status) || WIFSIGNALED(status));
    // Memory is back: a fresh 64 MiB is fine.
    char *p = mmap(NULL, 64 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    int ok = p != MAP_FAILED;
    if (ok) { memset(p, 2, 64 << 20); munmap(p, 64 << 20); }
    check("and the memory comes back", ok);
    return 0;
}

static int procs(int n) {
    int started = 0;
    for (int i = 0; i < n; i++) {
        pid_t pid = fork();
        if (pid == 0) { usleep(200000); _exit(i % 256); }
        if (pid < 0) break;
        started++;
    }
    int collected = 0, right = 0;
    for (;;) {
        int status;
        pid_t pid = wait(&status);
        if (pid < 0) break;
        collected++;
        right += WIFEXITED(status);
    }
    printf("started %d\n", started);
    check("many processes at once start (or fork says EAGAIN)", started > 0);
    check("every one is collected, with its exit status", collected == started && right == started);
    return 0;
}

static int pipe_(long mb) {
    int fds[2];
    if (pipe(fds) != 0) return perror("pipe"), 1;
    pid_t writer = fork();
    if (writer == 0) {
        close(fds[0]);
        static char buf[65536];
        for (long i = 0; i < mb * 16; i++) {
            memset(buf, (char)i, sizeof buf);
            if (write(fds[1], buf, sizeof buf) != (ssize_t)sizeof buf) _exit(1);
        }
        _exit(0);
    }
    close(fds[1]);
    static char buf[65536];
    long long total_ = 0;
    int right = 1;
    ssize_t n;
    while ((n = read(fds[0], buf, sizeof buf)) > 0) {
        for (ssize_t i = 0; i < n; i++) {
            if (buf[i] != (char)((total_ + i) / 65536)) { right = 0; break; }
        }
        total_ += n;
    }
    int status;
    waitpid(writer, &status, 0);
    check("all of it comes through the pipe", total_ == mb << 20);
    check("in order, unchanged", right);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: stress-test disk DIR | files DIR N | memory | procs N | pipe MB\n");
        return 2;
    }
    const char *what = argv[1];
    if (!strcmp(what, "disk") && argc > 2) disk(argv[2]);
    else if (!strcmp(what, "files") && argc > 3) { mkdir(argv[2], 0755); files(argv[2], atoi(argv[3])); }
    else if (!strcmp(what, "memory")) memory();
    else if (!strcmp(what, "procs") && argc > 2) procs(atoi(argv[2]));
    else if (!strcmp(what, "pipe") && argc > 2) pipe_(atol(argv[2]));
    else return 2;
    printf("stress %s: %d/%d passed\n", what, passed, total);
    return passed == total ? 0 : 1;
}
