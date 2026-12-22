#ifndef EXOS_FILES_H
#define EXOS_FILES_H

#include <dirent.h>

#define FILE_LIMIT 3072
#define LIST_LIMIT 32

// The single-threaded helper holds these descriptors until exit. Never
// repeat the caller's path lookup for an existing object.
static void descriptor_path(const struct object *obj, char *name, size_t size) {
    snprintf(name, size, "/proc/self/fd/%d", obj->fd);
}

static int reopen_object(const struct object *obj, int flags) {
    char name[64];
    descriptor_path(obj, name, sizeof(name));
    int fd = open(name, flags | O_CLOEXEC | O_NONBLOCK);
    struct stat info;
    if (fd < 0 || fstat(fd, &info) < 0)
        return -1;
    if (info.st_dev != obj->info.st_dev || info.st_ino != obj->info.st_ino ||
        (obj->kind == REGULAR && info.st_nlink != 1)) {
        errno = EACCES;
        return -1;
    }
    return fd;
}

// Length-prefixed packet containing a truncation flag and NUL-ended names.
// Names are directory data only. Do not follow or stat the children.
static int list_entries(const struct object *obj) {
    if (obj->kind != DIRECTORY)
        return DENIED;
    int fd = reopen_object(obj, O_RDONLY | O_DIRECTORY);
    if (fd < 0)
        return failure();
    DIR *dir = fdopendir(fd);
    if (!dir)
        return failure();

    unsigned char data[1 + LIST_LIMIT * 256] = {0};
    size_t used = 1;
    unsigned count = 0;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) {
            if (errno)
                return failure();
            break;
        }
        const char *name = entry->d_name;
        if (!strcmp(name, ".") || !strcmp(name, ".."))
            continue;
        size_t length = strlen(name) + 1;
        if (count == LIST_LIMIT || length > sizeof(data) - used) {
            data[0] = 1;
            break;
        }
        memcpy(data + used, name, length);
        used += length;
        count++;
    }
    closedir(dir);
    return reply(data, used);
}

static int read_bytes(const struct object *obj, char *data, size_t *used) {
    if (obj->kind != REGULAR)
        return DENIED;
    int fd = reopen_object(obj, O_RDONLY);
    if (fd < 0)
        return failure();
    *used = 0;
    while (*used < FILE_LIMIT + 1) {
        ssize_t n = read(fd, data + *used, FILE_LIMIT + 1 - *used);
        if (n < 0)
            return failure();
        if (!n)
            break;
        *used += n;
    }
    return 0;
}

static int read_file(const struct object *obj) {
    char data[FILE_LIMIT + 1];
    size_t used;
    int status = read_bytes(obj, data, &used);
    if (status)
        return status;
    return used > FILE_LIMIT ? LIMIT : reply(data, used);
}

static int write_file(int root, const char *path, const struct object *obj,
                      const char *bytes, size_t length) {
    if (length > FILE_LIMIT)
        return LIMIT;
    int fd;
    if (obj->kind == MISSING) {
        // A newly appeared leaf, even a regular file, must not be replaced.
        struct open_how how = {
            .flags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
            .mode = 0600,
            .resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV
        };
        fd = syscall(SYS_openat2, root, path, &how, sizeof(how));
    } else if (obj->kind == REGULAR) {
        fd = reopen_object(obj, O_WRONLY);
    } else {
        return DENIED;
    }
    if (fd < 0)
        return failure();

    // From here on any failure may have changed the workspace.
    if (write(fd, bytes, length) != (ssize_t)length ||
        ftruncate(fd, length) || close(fd))
        return UNCERTAIN;
    return reply("ok", 2);
}

static int change_mode(const struct object *obj, const char *bytes, size_t length) {
    if (length != 4)
        return DENIED;
    mode_t mode;
    if (obj->kind == REGULAR && !memcmp(bytes, "0400", 4))
        mode = 0400;
    else if (obj->kind == REGULAR && !memcmp(bytes, "0600", 4))
        mode = 0600;
    else if (obj->kind == DIRECTORY && !memcmp(bytes, "0500", 4))
        mode = 0500;
    else if (obj->kind == DIRECTORY && !memcmp(bytes, "0700", 4))
        mode = 0700;
    else
        return DENIED;
    // chmod follows the pinned O_PATH descriptor through procfs. An
    // owner can restore permissions even when opening for read would fail.
    char name[64];
    descriptor_path(obj, name, sizeof(name));
    struct stat info;
    if (fstat(obj->fd, &info))
        return failure();
    if (obj->kind == REGULAR && info.st_nlink != 1)
        return DENIED;
    if (chmod(name, mode))
        return failure();
    return reply("ok", 2);
}

#include "process.h"
#include "actions.h"
#include "transfer.h"
#include "git.h"

static int operate(int root, char op, char *path, char *payload, size_t length) {
    if (op == 'G')
        return clone_bundle(root, path, payload, length);
    if (op == 'N')
        return publish_clone(root, path, payload, length);

    struct object obj = {0};
    if (!*path || (!strcmp(path, ".") && op != 'L' && op != 'S' && op != 'E'))
        return DENIED;
    if (resolve(root, path, op == 'W' || op == 'D' || op == 'U', &obj))
        return failure();

    switch (op) {
    case 'E': return run_program(&obj, payload, length);
    case 'B': return download(&obj, payload, length);
    case 'U': return upload(root, path, &obj, payload, length);
    case 'P':
    case 'M':
        if (length < 2 || memchr(payload, 0, length) != payload + length - 1)
            return DENIED;
        return op == 'P' ? copy_file(root, &obj, payload)
                         : change_entry(root, path, &obj, payload);
    case 'X': return change_entry(root, path, &obj, NULL);
    case 'F': return search_file(&obj, payload, length);
    case 'L': return list_entries(&obj);
    case 'R': return read_file(&obj);
    case 'W': return write_file(root, path, &obj, payload, length);
    case 'C': return change_mode(&obj, payload, length);
    case 'D': {
        if (obj.kind != MISSING)
            return DENIED;
        const char *slash = strrchr(path, '/');
        if (mkdirat(obj.fd, slash ? slash + 1 : path, 0700))
            return failure();
        return reply("ok", 2);
    }
    case 'S': {
        unsigned char data[11] = {obj.kind};
        uint16_t mode = htobe16(obj.info.st_mode & 07777);
        uint64_t size = htobe64(obj.info.st_size);
        memcpy(data + 1, &mode, 2);
        memcpy(data + 3, &size, 8);
        return reply(data, sizeof(data));
    }
    default: return DENIED;
    }
}

#endif
