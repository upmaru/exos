// Test-only I/O on the pinned objects after replacing the whole directory.
#define _GNU_SOURCE
#include "workspace.h"
#include <stdio.h>

static int reopen(int fd, int flags) {
    char name[64];
    snprintf(name, sizeof(name), "/proc/self/fd/%d", fd);
    return open(name, flags);
}

int main(int argc, char **argv) {
    if (argc != 3)
        return 1;
    int root = workspace_root(argv[1]);
    char source[] = "dir/token", destination[] = "dir/out";
    struct object from = {0}, to = {0};
    if (root < 0 || resolve(root, source, 0, &from) ||
        resolve(root, destination, 1, &to) ||
        from.kind != REGULAR || to.kind != REGULAR)
        return 2;

    if (renameat(root, "dir", root, "saved") || symlinkat(argv[2], root, "dir"))
        return 3;

    char bytes[16];
    int input = reopen(from.fd, O_RDONLY);
    int output = reopen(to.fd, O_WRONLY);
    ssize_t n = read(input, bytes, sizeof(bytes));
    return n < 0 || write(output, bytes, n) != n;
}
