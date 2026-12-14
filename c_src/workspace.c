#define _GNU_SOURCE
#include "workspace.h"
#include <endian.h>
#include <stdint.h>
#include <stdio.h>

// One packet per process. All descriptors die with the request, including
// on error. No paths, diagnostics or file contents go back to the caller.
static int failure(void) {
    switch (errno) {
    case ENOENT: case ENOTDIR: return 2;
    case ELOOP: case EXDEV: case EAGAIN: case EACCES: case EPERM: return 3;
    default: return 4;
    }
}

static void encode(unsigned char *p, const struct object *object) {
    uint64_t device = htobe64(object->info.st_dev);
    uint64_t inode = htobe64(object->info.st_ino);
    p[0] = object->kind;
    memcpy(p + 1, &device, 8);
    memcpy(p + 9, &inode, 8);
}

int main(void) {
    alarm(3);
    uint16_t size;
    char request[3 * 4096];
    if (fread(&size, sizeof(size), 1, stdin) != 1)
        return 4;
    size_t length = be16toh(size);
    if (length < 3 || length > sizeof(request) ||
        fread(request, length, 1, stdin) != 1 || request[length - 1] != '\0')
        return 4;

    char *end = request + length;
    char *source = request + strlen(request) + 1;
    if (source >= end)
        return 4;
    char *destination = source + strlen(source) + 1;
    if (destination >= end || destination + strlen(destination) + 1 != end)
        return 4;

    int root = workspace_root(request);
    if (root < 0)
        return failure();
    struct object from = {0}, to = {0};
    if (resolve(root, source, 0, &from) || resolve(root, destination, 1, &to))
        return failure();

    unsigned char reply[36] = {0, 34};
    encode(reply + 2, &from);
    encode(reply + 19, &to);
    return fwrite(reply, sizeof(reply), 1, stdout) == 1 ? 0 : 4;
}
