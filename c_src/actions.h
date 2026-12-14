#ifndef EXOS_ACTIONS_H
#define EXOS_ACTIONS_H

#define MATCH_LIMIT 32

// Scan a bounded prefix, with one byte of lookahead to distinguish EOF.
// The response is a truncation flag followed by big-endian byte offsets.
static int search_file(const struct object *obj, const char *query, size_t length) {
    if (!length || length > 255)
        return DENIED;

    char data[FILE_LIMIT + 1];
    size_t used;
    int status = read_bytes(obj, data, &used);
    if (status)
        return status;

    unsigned char result[1 + 2 * MATCH_LIMIT] = {used > FILE_LIMIT};
    if (used > FILE_LIMIT)
        used = FILE_LIMIT;

    size_t cursor = 0, count = 0;
    while (cursor < used) {
        char *match = memmem(data + cursor, used - cursor, query, length);
        if (!match)
            break;
        if (count == MATCH_LIMIT) {
            result[0] = 1;
            break;
        }
        size_t offset = match - data;
        uint16_t encoded = htobe16(offset);
        memcpy(result + 1 + 2 * count, &encoded, sizeof(encoded));
        count++;
        cursor = offset + length;
    }
    return reply(result, 1 + 2 * count);
}

static int copy_file(int root, const struct object *from, char *destination) {
    struct object to = {0};
    if (resolve(root, destination, 1, &to))
        return failure();
    if (to.kind != MISSING)
        return DENIED;

    // Finish the bounded read before creating anything. write_file uses
    // O_EXCL for a missing leaf, even if another writer won the race.
    char data[FILE_LIMIT + 1];
    size_t used;
    int status = read_bytes(from, data, &used);
    if (status)
        return status;
    if (used > FILE_LIMIT)
        return DENIED;
    return write_file(root, destination, &to, data, used);
}

static int same_entry(int parent, const char *name, const struct object *obj) {
    struct stat info;
    return fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
           info.st_dev == obj->info.st_dev && info.st_ino == obj->info.st_ino &&
           info.st_nlink == 1;
}

// Linux rename and unlink address directory entries. Use a pinned parent
// and a single leaf, never a multi-component name or a followed final link.
// A concurrent change that prevents confirmation is indeterminate.
static int change_entry(int root, char *path, const struct object *from, char *destination) {
    if (from->kind != REGULAR)
        return DENIED;
    char *slash = strrchr(path, '/');
    if (slash)
        *slash = '\0';
    int parent = beneath(root, slash ? path : ".", O_DIRECTORY);
    if (parent < 0)
        return failure();
    const char *leaf = slash ? slash + 1 : path;

    if (!destination) {
        if (!same_entry(parent, leaf, from))
            return DENIED;
        if (unlinkat(parent, leaf, 0))
            return failure();
        struct stat after;
        if (fstat(from->fd, &after) || after.st_nlink != 0)
            return UNCERTAIN;
    } else {
        struct object to = {0};
        if (resolve(root, destination, 1, &to))
            return failure();
        if (to.kind != MISSING || !same_entry(parent, leaf, from))
            return DENIED;
        const char *last = strrchr(destination, '/');
        const char *target = last ? last + 1 : destination;
        if (renameat2(parent, leaf, to.fd, target, RENAME_NOREPLACE))
            return failure();
        if (!same_entry(to.fd, target, from))
            return UNCERTAIN;
    }
    return reply("ok", 2);
}

#endif
