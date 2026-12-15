#ifndef EXOS_PROCESS_H
#define EXOS_PROCESS_H

#include <linux/close_range.h>
#include <openssl/evp.h>
#include <signal.h>
#include <sys/prctl.h>
#include <sys/wait.h>

#define PROGRAM_LIMIT (16 * 1024 * 1024)
#define DIGEST_SIZE 32

// Only operator-installed native binaries. Check the same open file that
// execveat will consume. The installation and dynamic libraries must be
// protected from writes by the service and workspace users.
static int verified_binary(int fd, const char *expected) {
    struct stat info;
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) ||
        (info.st_mode & (S_ISUID | S_ISGID | S_IWGRP | S_IWOTH)) ||
        info.st_size < 4 || info.st_size > PROGRAM_LIMIT)
        return 0;
    if (!faccessat(fd, "", W_OK, AT_EMPTY_PATH | AT_EACCESS) ||
        (errno != EACCES && errno != EROFS))
        return 0;

    EVP_MD_CTX *hash = EVP_MD_CTX_new();
    if (!hash || !EVP_DigestInit_ex(hash, EVP_sha256(), NULL)) {
        EVP_MD_CTX_free(hash);
        return 0;
    }
    unsigned char bytes[16384], digest[DIGEST_SIZE];
    off_t total = 0;
    ssize_t n;
    while ((n = read(fd, bytes, sizeof(bytes))) > 0) {
        if ((!total && (n < 4 || memcmp(bytes, "\177ELF", 4))) ||
            (total += n) > info.st_size || !EVP_DigestUpdate(hash, bytes, n))
            break;
    }
    int valid = !n && total == info.st_size &&
                EVP_DigestFinal_ex(hash, digest, NULL) &&
                !memcmp(digest, expected, DIGEST_SIZE);
    EVP_MD_CTX_free(hash);
    return valid;
}

#include "supervisor.h"

// SHA-256 (32 bytes), absolute installation path, then up to eight
// arguments. Each string ends with NUL. argv[0] is always the pinned path.
static int run_program(const struct object *cwd, char *payload, size_t length) {
    if (!getuid() || !geteuid() || cwd->kind != DIRECTORY ||
        length <= DIGEST_SIZE || payload[DIGEST_SIZE] != '/' || payload[length - 1])
        return DENIED;

    char *argv[10] = {0};
    int argc = 0;
    for (char *next = payload + DIGEST_SIZE; next < payload + length; next += strlen(next) + 1) {
        if (argc == 9)
            return DENIED;
        argv[argc++] = next;
    }

    const char *name = strrchr(argv[0], '/') + 1;
    if (strcmp(name, "echo") && strcmp(name, "exos-argv"))
        return DENIED;

    struct open_how how = {
        .flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY,
        .resolve = RESOLVE_NO_SYMLINKS
    };
    int fd = syscall(SYS_openat2, AT_FDCWD, argv[0], &how, sizeof(how));
    if (fd < 0)
        return failure();
    if (!verified_binary(fd, payload) || fchdir(cwd->fd))
        return DENIED;
    char *env[] = {"LANG=C", "LC_ALL=C", NULL};
    return launch(fd, argv, env);
}

#endif
