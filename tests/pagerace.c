// pagerace: threads that each keep their own memory full of their own pattern while the others map,
// grow, move, shrink and unmap theirs (anonymous memory, mremap, memory files shared like a
// window's pixel buffer), give it back with madvise and fork. A page found holding anything but its owner's pattern means a
// page was in two places at once: freed while another CPU could still reach it. Prints "clean"
// after the given seconds (default 30), or what it found and exits 1.
//     pagerace [seconds] [threads]
#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile int stop;
static volatile int bad;

static uint64_t rng(uint64_t *s) {
    *s ^= *s << 13;
    *s ^= *s >> 7;
    *s ^= *s << 17;
    return *s;
}

static void fill(uint64_t *p, size_t bytes, uint64_t tag) {
    for (size_t i = 0; i < bytes / 8; i += 512) p[i] = tag ^ i;
}

static int check(const char *what, uint64_t *p, size_t bytes, uint64_t tag) {
    for (size_t i = 0; i < bytes / 8; i += 512)
        if (p[i] != (tag ^ i)) {
            fprintf(stderr, "pagerace: %s: page %zu holds %#lx, not %#lx\n", what, i / 512, (unsigned long)p[i], (unsigned long)(tag ^ i));
            bad = 1;
            return 0;
        }
    return 1;
}

static void *worker(void *arg) {
    uint64_t id = (uintptr_t)arg, seed = id * 0x9E3779B97F4A7C15ull + 1;
    int fd = memfd_create("pixels", 0);
    while (!stop && !bad) {
        uint64_t tag = (id << 48) ^ rng(&seed);
        switch (rng(&seed) % 4) {
        case 0: { // anonymous memory, grown by mremap (moving), then shrunk
            size_t n = (1 + rng(&seed) % 64) << 12;
            uint64_t *p = mmap(0, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
            fill(p, n, tag);
            sched_yield();
            if (!check("anonymous", p, n, tag)) break;
            // Given back (as Go and malloc do): it reads as zeros, then holds new data again.
            madvise(p, n, MADV_DONTNEED);
            for (size_t i = 0; i < n / 8; i += 512)
                if (p[i] != 0) {
                    fprintf(stderr, "pagerace: MADV_DONTNEED kept %#lx\n", (unsigned long)p[i]);
                    bad = 1;
                    break;
                }
            fill(p, n, tag);
            uint64_t *q = mremap(p, n, n * 2, MREMAP_MAYMOVE);
            if (!check("moved", q, n, tag)) break;
            fill(q, n * 2, tag);
            q = mremap(q, n * 2, n, 0);
            if (!check("shrunk", q, n, tag)) break;
            munmap(q, n);
            break;
        }
        case 1: { // a pixel buffer: a memory file resized, mapped twice (client and compositor)
            size_t n = (1 + rng(&seed) % 128) << 12;
            ftruncate(fd, n);
            uint64_t *draw = mmap(0, n, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
            uint64_t *show = mmap(0, n, PROT_READ, MAP_SHARED, fd, 0);
            fill(draw, n, tag);
            sched_yield();
            if (!check("shared (drawn)", draw, n, tag) || !check("shared (shown)", show, n, tag)) break;
            munmap(show, n);
            ftruncate(fd, n / 2);
            munmap(draw, n);
            break;
        }
        case 2: { // reserve, then commit part of it (how Go and glibc's arenas grow)
            size_t n = 256 << 12;
            char *r = mmap(0, n, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
            size_t used = (1 + rng(&seed) % 255) << 12;
            uint64_t *p = mmap(r, used, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
            fill(p, used, tag);
            mprotect(p, used, PROT_READ);
            if (!check("committed", p, used, tag)) break;
            munmap(r, n);
            break;
        }
        case 3: // fork: the child checks a page and leaves; the parent's pages turn copy-on-write
            if (rng(&seed) % 16 == 0) {
                size_t n = 16 << 12;
                uint64_t *p = mmap(0, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
                fill(p, n, tag);
                pid_t pid = fork();
                if (pid == 0) _exit(check("forked child", p, n, tag) ? 0 : 1);
                fill(p, n, tag ^ 1);
                int status = 0;
                waitpid(pid, &status, 0);
                if (status != 0) bad = 1;
                check("forked parent", p, n, tag ^ 1);
                munmap(p, n);
            }
            break;
        }
    }
    return 0;
}

int main(int argc, char **argv) {
    int seconds = argc > 1 ? atoi(argv[1]) : 30, n = argc > 2 ? atoi(argv[2]) : 8;
    pthread_t t[64];
    for (int i = 0; i < n && i < 64; i++) pthread_create(&t[i], 0, worker, (void *)(uintptr_t)(i + 1));
    for (int s = 0; s < seconds * 10 && !bad; s++) usleep(100000);
    stop = 1;
    for (int i = 0; i < n && i < 64; i++) pthread_join(t[i], 0);
    puts(bad ? "pagerace: FOUND MEMORY THAT ISN'T WHAT IT SHOULD BE" : "pagerace: clean");
    return bad;
}
