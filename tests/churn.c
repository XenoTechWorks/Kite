// churn: makes, replaces, moves and deletes files in /root without end, for tests/powercut.py to
// cut the power in the middle of. (Built and put on the disk by the test.)
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static char piece[300000];

static void put(const char *path, int pieces) {
    int fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
    for (int i = 0; i < pieces; i++)
        if (write(fd, piece, sizeof piece) < 0) perror(path);
    close(fd);
}

// What people's programs do to save: write beside, then rename over.
static void save(int n) {
    int fd = open("/root/saved.new", O_CREAT | O_TRUNC | O_WRONLY, 0644);
    dprintf(fd, "version %d, whole\n", n);
    close(fd);
    rename("/root/saved.new", "/root/saved");
}

int main(void) {
    memset(piece, 7, sizeof piece);
    char a[64], b[64];
    for (int k = 0;; k++) {
        save(k);
        sprintf(a, "/root/a%d", k % 40);
        sprintf(b, "/root/b%d", k % 23);
        put(a, 1 + k % 5);
        rename(a, b);
        mkdir("/root/folder", 0755);
        put("/root/folder/x", 1 + k % 3);
        symlink("x", "/root/folder/y");
        unlink("/root/folder/x");
        unlink("/root/folder/y");
        rmdir("/root/folder");
        put(a, 1);
        if (k % 5 == 0) printf("round %d\n", k), fflush(stdout);
    }
}
