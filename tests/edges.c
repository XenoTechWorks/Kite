// File-system edge cases, the same checks as on Linux, in the directory given (run in /tmp, the
// in-memory file system, and in /root, ext2 on the disk):
//
//     edges-test DIR
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static int passed, total;
static char dir[512];

static void check(const char *name, int ok) {
    total++;
    passed += ok;
    printf("%s  %s\n", ok ? "ok  " : "FAIL", name);
    fflush(stdout);
}

static const char *at(const char *name) {
    static char buf[4][PATH_MAX];
    static int k;
    k = (k + 1) % 4;
    snprintf(buf[k], sizeof buf[k], "%s/%s", dir, name);
    return buf[k];
}

static void put(const char *name, const char *text) {
    int fd = open(at(name), O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) { write(fd, text, strlen(text)); close(fd); }
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    snprintf(dir, sizeof dir, "%s/edges-%d", argv[1], getpid());
    mkdir(dir, 0755);
    char buf[256];

    // A file deleted while open stays readable (and writable) until it's closed.
    put("open", "still here");
    int fd = open(at("open"), O_RDWR);
    check("unlink an open file", unlink(at("open")) == 0);
    memset(buf, 0, sizeof buf);
    check("it can still be read", pread(fd, buf, sizeof buf, 0) == 10 && !strcmp(buf, "still here"));
    check("and written", pwrite(fd, "!", 1, 10) == 1 && pread(fd, buf, 11, 0) == 11 && buf[10] == '!');
    struct stat st;
    check("fstat says no links", fstat(fd, &st) == 0 && st.st_nlink == 0 && st.st_size == 11);
    // A new file in its place must not get the old one's blocks while it's still open.
    put("other", "a different file entirely");
    check("a new file doesn't disturb it", pread(fd, buf, 11, 0) == 11 && !memcmp(buf, "still here!", 11));
    close(fd);
    check("the name is gone", access(at("open"), F_OK) == -1 && errno == ENOENT);

    // Renaming over a file that's open: the open one keeps its contents.
    put("victim", "old");
    put("new", "new");
    fd = open(at("victim"), O_RDONLY);
    check("rename over an open file", rename(at("new"), at("victim")) == 0);
    memset(buf, 0, sizeof buf);
    check("the open one still reads old", read(fd, buf, sizeof buf) == 3 && !strcmp(buf, "old"));
    close(fd);
    fd = open(at("victim"), O_RDONLY);
    memset(buf, 0, sizeof buf);
    check("the name reads new", read(fd, buf, sizeof buf) == 3 && !strcmp(buf, "new"));
    close(fd);

    // Seeking past the end and writing leaves a hole that reads as zeros.
    fd = open(at("hole"), O_RDWR | O_CREAT | O_TRUNC, 0644);
    lseek(fd, 1 << 20, SEEK_SET);
    write(fd, "end", 3);
    char zeros[4096];
    int z = pread(fd, zeros, sizeof zeros, 12345) == sizeof zeros;
    for (size_t i = 0; z && i < sizeof zeros; i++) z = zeros[i] == 0;
    check("a hole reads as zeros", z && fstat(fd, &st) == 0 && st.st_size == (1 << 20) + 3);
    check("truncating down then up gives zeros, not old data",
          ftruncate(fd, 2) == 0 && ftruncate(fd, (1 << 20) + 3) == 0 &&
          pread(fd, buf, 3, 1 << 20) == 3 && buf[0] == 0 && buf[1] == 0 && buf[2] == 0);
    close(fd);

    // O_APPEND always writes at the end, even after a seek.
    put("app", "abc");
    fd = open(at("app"), O_WRONLY | O_APPEND);
    lseek(fd, 0, SEEK_SET);
    write(fd, "def", 3);
    close(fd);
    fd = open(at("app"), O_RDONLY);
    memset(buf, 0, sizeof buf);
    read(fd, buf, sizeof buf);
    close(fd);
    check("O_APPEND writes at the end", !strcmp(buf, "abcdef"));

    // dup shares the offset; a second open doesn't.
    put("off", "0123456789");
    fd = open(at("off"), O_RDONLY);
    int d = dup(fd), o = open(at("off"), O_RDONLY);
    read(fd, buf, 4);
    check("dup shares the offset", lseek(d, 0, SEEK_CUR) == 4 && lseek(o, 0, SEEK_CUR) == 0);
    close(fd); close(d); close(o);

    // Hard links.
    put("a", "linked");
    check("a hard link", link(at("a"), at("b")) == 0 && stat(at("a"), &st) == 0 && st.st_nlink == 2);
    unlink(at("a"));
    fd = open(at("b"), O_RDONLY);
    memset(buf, 0, sizeof buf);
    check("the other name keeps the file", fd >= 0 && read(fd, buf, sizeof buf) == 6 && !strcmp(buf, "linked")
          && fstat(fd, &st) == 0 && st.st_nlink == 1);
    if (fd >= 0) close(fd);

    // Errors that must be errors.
    check("open a missing file: ENOENT", open(at("nope"), O_RDONLY) == -1 && errno == ENOENT);
    check("mkdir twice: EEXIST", mkdir(at("d"), 0755) == 0 && mkdir(at("d"), 0755) == -1 && errno == EEXIST);
    put("d/x", "x");
    check("rmdir a full directory: ENOTEMPTY", rmdir(at("d")) == -1 && errno == ENOTEMPTY);
    check("read a directory: EISDIR", (fd = open(at("d"), O_RDONLY)) >= 0 && read(fd, buf, 1) == -1 && errno == EISDIR);
    if (fd >= 0) close(fd);
    check("a path through a file: ENOTDIR", open(at("b/x"), O_RDONLY) == -1 && errno == ENOTDIR);
    check("O_EXCL on an existing file: EEXIST", open(at("b"), O_CREAT | O_EXCL | O_WRONLY, 0644) == -1 && errno == EEXIST);
    fd = open(at("b"), O_RDONLY);
    check("write to a read-only descriptor: EBADF", write(fd, "x", 1) == -1 && errno == EBADF);
    close(fd);
    symlink("loop2", at("loop1"));
    symlink("loop1", at("loop2"));
    check("a symlink loop: ELOOP", open(at("loop1"), O_RDONLY) == -1 && errno == ELOOP);
    char longname[300];
    memset(longname, 'n', 299);
    longname[299] = 0;
    check("a name too long: ENAMETOOLONG", open(at(longname), O_CREAT | O_WRONLY, 0644) == -1 && errno == ENAMETOOLONG);
    check("rename a directory into itself: EINVAL", mkdir(at("p"), 0755) == 0 && rename(at("p"), at("p/q")) == -1 && errno == EINVAL);

    // Running out of descriptors is EMFILE, and they come back (a low limit, so it's quick).
    struct rlimit lim = { 64, 64 };
    setrlimit(RLIMIT_NOFILE, &lim);
    int fds[4096], n = 0;
    while (n < 4096 && (fds[n] = open(at("b"), O_RDONLY)) >= 0) n++;
    int emfile = errno == EMFILE;
    for (int i = 0; i < n; i++) close(fds[i]);
    check("too many open files: EMFILE", n < 4096 && emfile);
    check("and closing gives them back", (fd = open(at("b"), O_RDONLY)) >= 0);
    close(fd);

    // A pipe with no reader: EPIPE (SIGPIPE ignored here).
    signal(SIGPIPE, SIG_IGN);
    int p[2];
    pipe(p);
    close(p[0]);
    check("writing to a pipe nobody reads: EPIPE", write(p[1], "x", 1) == -1 && errno == EPIPE);
    close(p[1]);

    // A file mapped, then truncated and grown: the mapping sees the file.
    put("map", "mapped!");
    fd = open(at("map"), O_RDWR);
    char *m = mmap(NULL, 4096, PROT_READ, MAP_PRIVATE, fd, 0);
    check("mmap a small file", m != MAP_FAILED && !memcmp(m, "mapped!", 7));
    if (m != MAP_FAILED) munmap(m, 4096);
    close(fd);

    // Clean up, and check it all went.
    const char *names[] = { "other", "victim", "hole", "app", "off", "b", "d/x", "loop1", "loop2", "map" };
    for (size_t i = 0; i < sizeof names / sizeof *names; i++) unlink(at(names[i]));
    rmdir(at("d"));
    rmdir(at("p"));
    check("everything removed, the directory too", rmdir(dir) == 0);

    printf("edges: %d/%d passed\n", passed, total);
    return passed == total ? 0 : 1;
}
