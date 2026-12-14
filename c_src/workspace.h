#ifndef EXOS_WORKSPACE_H
#define EXOS_WORKSPACE_H

#include <errno.h>
#include <fcntl.h>
#include <linux/openat2.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

// A missing destination pins its parent, never a "safe" pathname. Any later
// creation must use a fresh exclusive open of the full name under the root.
enum kind { ABSENT, REGULAR, DIRECTORY, MISSING };
struct object {
    int fd;
    enum kind kind;
    struct stat info;
};

static int workspace_root(const char *root) {
    struct open_how how = {
        .flags = O_PATH | O_DIRECTORY | O_CLOEXEC,
        .resolve = RESOLVE_NO_SYMLINKS
    };
    return syscall(SYS_openat2, AT_FDCWD, root, &how, sizeof(how));
}

static int beneath(int root, const char *path, int flags) {
    struct open_how how = {
        .flags = O_PATH | O_CLOEXEC | flags,
        .resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV
    };
    return syscall(SYS_openat2, root, path, &how, sizeof(how));
}

// Keep both descriptors open through the operation. Never follow a second
// lookup of the caller's name after inspecting the object.
static int resolve(int root, char *path, int destination, struct object *out) {
    if (!*path)
        return 0;

    int fd = beneath(root, path, 0);
    if (fd < 0 && errno == ENOENT && destination) {
        char *slash = strrchr(path, '/');
        if (slash)
            *slash = '\0';
        fd = beneath(root, slash ? path : ".", O_DIRECTORY);
        if (slash)
            *slash = '/';
        if (fd < 0)
            return -1;

        // The parent may have changed between the two lookups. Only report
        // absence if the leaf is also absent from this exact directory.
        int leaf = beneath(fd, slash ? slash + 1 : path, 0);
        if (leaf >= 0) {
            errno = EAGAIN;
            return -1;
        }
        if (errno != ENOENT)
            return -1;
        out->kind = MISSING;
    }
    if (fd < 0 || fstat(fd, &out->info) < 0)
        return -1;

    out->fd = fd;
    if (out->kind == MISSING)
        return 0;
    if (S_ISDIR(out->info.st_mode))
        out->kind = DIRECTORY;
    else if (S_ISREG(out->info.st_mode) && out->info.st_nlink == 1)
        out->kind = REGULAR;
    else {
        errno = EACCES;
        return -1;
    }
    return 0;
}

#endif
