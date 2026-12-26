#define _GNU_SOURCE
#include "workspace.h"
#include <endian.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/statvfs.h>

enum status { NOT_FOUND = 2, DENIED, UNAVAILABLE, LIMIT, UNCERTAIN, INCOMPLETE };

static int failure(void) {
    switch (errno) {
    case ENOENT: case ENOTDIR: return NOT_FOUND;
    case ELOOP: case EXDEV: case EAGAIN: case EACCES: case EPERM: case EEXIST: return DENIED;
    default: return UNAVAILABLE;
    }
}

// Include a success tag so an empty regular file still produces a packet.
static int reply(const void *bytes, size_t length) {
    uint16_t size = htobe16(length + 1);
    if (fwrite(&size, sizeof(size), 1, stdout) != 1 || putchar(0) == EOF ||
        fwrite(bytes, 1, length, stdout) != length || fflush(stdout))
        return UNCERTAIN;
    return 0;
}

#include "files.h"

static void encode(unsigned char *p, const struct object *object) {
    uint64_t device = htobe64(object->info.st_dev);
    uint64_t inode = htobe64(object->info.st_ino);
    p[0] = object->kind;
    memcpy(p + 1, &device, 8);
    memcpy(p + 9, &inode, 8);
}

// Free bytes for this account. The host configures the path, so links are fine.
static int space(const char *path) {
    struct statvfs info;
    if (statvfs(path, &info))
        return failure();
    uint64_t bytes = htobe64((uint64_t)info.f_bavail * info.f_frsize);
    return reply(&bytes, sizeof(bytes));
}

// One bounded request header per process. Upload bodies follow in frames. NULs delimit the root and relative paths.
// Everything after the final delimiter is binary data, never a path.
int main(void) {
    alarm(3);
    uint16_t size;
    char request[1 + 3 * 4096];
    if (fread(&size, sizeof(size), 1, stdin) != 1)
        return UNAVAILABLE;
    size_t length = be16toh(size);
    if (length < 4 || length > sizeof(request) ||
        fread(request, length, 1, stdin) != 1)
        return UNAVAILABLE;

    char *end = request + length;
    char *base = request + 1;
    char *source = memchr(base, 0, end - base);
    if (!source)
        return DENIED;
    source++;
    char *rest = memchr(source, 0, end - source);
    if (!rest)
        return DENIED;
    rest++;

    if (request[0] == 'V')
        return space(base);

    int root = workspace_root(base);
    if (root < 0)
        return failure();
    if (request[0] != 'I')
        return operate(root, request[0], source, rest, end - rest);

    if (rest == end || memchr(rest, 0, end - rest) != end - 1)
        return DENIED;
    struct object from = {0}, to = {0};
    if (resolve(root, source, 0, &from) || resolve(root, rest, 1, &to))
        return failure();

    unsigned char data[34];
    encode(data, &from);
    encode(data + 17, &to);
    return reply(data, sizeof(data));
}
