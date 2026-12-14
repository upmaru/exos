#ifndef EXOS_TRANSFER_H
#define EXOS_TRANSFER_H

#include <sys/random.h>

#define UPLOAD_LIMIT (8U * 1024U * 1024U)
#define CHUNK_LIMIT 4096U

static int download(const struct object *obj, const char *payload, size_t length) {
    if (obj->kind != REGULAR || length != 10)
        return DENIED;
    uint64_t offset;
    uint16_t limit;
    memcpy(&offset, payload, 8);
    memcpy(&limit, payload + 8, 2);
    offset = be64toh(offset);
    limit = be16toh(limit);
    if (!limit || limit > FILE_LIMIT || offset > 9007199254740991ULL - limit)
        return LIMIT;

    int fd = reopen_object(obj, O_RDONLY);
    if (fd < 0)
        return failure();

    // One byte of lookahead distinguishes an exact final chunk from a prefix.
    unsigned char data[1 + FILE_LIMIT + 1];
    size_t used = 0;
    while (used <= limit) {
        ssize_t n = pread(fd, data + 1 + used, limit + 1 - used, offset + used);
        if (n < 0)
            return failure();
        if (!n)
            break;
        used += n;
    }
    data[0] = used > limit;
    return reply(data, 1 + (used > limit ? limit : used));
}

// The upload is unnamed while any bytes are outstanding. An EOF, short
// frame, alarm or worker death closes the only descriptor, discarding it.
static int receive_upload(int fd, uint32_t remaining) {
    unsigned char packet[1 + FILE_LIMIT];
    unsigned chunks = 0;
    for (;;) {
        uint16_t size;
        if (reply("ready", 5) || fread(&size, sizeof(size), 1, stdin) != 1)
            return INCOMPLETE;
        size_t length = be16toh(size);
        if (!length || length > sizeof(packet) || fread(packet, length, 1, stdin) != 1)
            return INCOMPLETE;
        if (packet[0] == '!' && length == 1)
            return remaining == 0 ? 0 : INCOMPLETE;
        if (packet[0] != '+' || length < 2 || length - 1 > remaining || ++chunks > CHUNK_LIMIT)
            return INCOMPLETE;
        if (write(fd, packet + 1, length - 1) != (ssize_t)(length - 1))
            return INCOMPLETE;
        remaining -= length - 1;
    }
}

static int publish(int parent, const char *leaf, const struct object *old, int fd) {
    struct object staged = {.fd = fd};
    if (fsync(fd) || fstat(fd, &staged.info))
        return INCOMPLETE;
    char name[64];
    descriptor_path(&staged, name, sizeof(name));
    if (old->kind == MISSING) {
        if (linkat(AT_FDCWD, name, parent, leaf, AT_SYMLINK_FOLLOW))
            return failure();
    } else {
        // Only a complete, verified file gets a sibling name. Do not open
        // the old file with O_TRUNC or remove it before the atomic rename.
        unsigned char random[16];
        if (getrandom(random, sizeof(random), 0) != sizeof(random))
            return INCOMPLETE;
        char temp[64] = ".exos-";
        for (size_t i = 0; i < sizeof(random); i++)
            snprintf(temp + 6 + 2 * i, 3, "%02x", random[i]);
        if (linkat(AT_FDCWD, name, parent, temp, AT_SYMLINK_FOLLOW))
            return failure();
        if (!same_entry(parent, leaf, old) || !same_entry(parent, temp, &staged) ||
            renameat(parent, temp, parent, leaf)) {
            if (same_entry(parent, temp, &staged) && !unlinkat(parent, temp, 0))
                return INCOMPLETE;
            return UNCERTAIN;
        }
    }
    if (!same_entry(parent, leaf, &staged))
        return UNCERTAIN;
    return reply("ok", 2);
}

static int upload(int root, char *path, const struct object *old, const char *payload, size_t length) {
    uint32_t size;
    if (length != sizeof(size) || old->kind == DIRECTORY)
        return DENIED;
    memcpy(&size, payload, sizeof(size));
    size = be32toh(size);
    if (size > UPLOAD_LIMIT)
        return INCOMPLETE;

    char *slash = strrchr(path, '/');
    if (slash)
        *slash = '\0';
    const char *leaf = slash ? slash + 1 : path;
    const char *directory = slash ? path : ".";
    int parent = old->kind == MISSING ? old->fd : beneath(root, directory, O_DIRECTORY);
    if (parent < 0)
        return failure();
    if (old->kind == REGULAR &&
        (!same_entry(parent, leaf, old) || reopen_object(old, O_WRONLY) < 0))
        return DENIED;
    int fd = openat(parent, ".", O_TMPFILE | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0)
        return failure();

    int status = receive_upload(fd, size);
    if (status)
        return status;

    // Fail closed if the named parent moved while the source was streaming.
    int current = beneath(root, directory, O_DIRECTORY);
    struct stat before, after;
    if (current < 0 || fstat(parent, &before) || fstat(current, &after) ||
        before.st_dev != after.st_dev || before.st_ino != after.st_ino)
        return INCOMPLETE;
    return publish(parent, leaf, old, fd);
}

#endif
