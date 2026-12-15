#ifndef EXOS_GIT_H
#define EXOS_GIT_H

// The only input to Git is a reviewed local bundle in a fresh private
// directory. The executable comes from the active immutable Nix output.
// Never pass a workspace name, caller URL, option, or ambient environment.
static int clone_bundle(int stage, const char *executable, char *payload, size_t length) {
    (void)payload;
    if (length || !getuid() || !geteuid() || executable[0] != '/' ||
        strcmp(strrchr(executable, '/') + 1, "git") || fchdir(stage))
        return DENIED;

    int fd = open(executable, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    struct stat info;
    if (fd < 0 || fstat(fd, &info) || !S_ISREG(info.st_mode) ||
        (info.st_mode & (S_ISUID | S_ISGID | S_IWGRP | S_IWOTH)))
        return DENIED;

    char ceiling[4096 + sizeof("GIT_CEILING_DIRECTORIES=")] = "GIT_CEILING_DIRECTORIES=";
    char *cwd = ceiling + strlen(ceiling);
    if (!getcwd(cwd, 4096) || !strrchr(cwd, '/') || strchr(cwd, ':'))
        return DENIED;
    *strrchr(cwd, '/') = 0;
    char *env[] = {"LANG=C", "LC_ALL=C", "PATH=/nonexistent", "HOME=/nonexistent",
                   "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null",
                   "GIT_ATTR_NOSYSTEM=1", "GIT_TERMINAL_PROMPT=0",
                   "GIT_ALLOW_PROTOCOL=file", ceiling, NULL};
    char *argv[] = {(char *)executable, "-c", "core.hooksPath=/dev/null",
                    "-c", "core.logAllRefUpdates=false", "-c", "core.symlinks=false",
                    "clone", "--quiet", "--template=", "--no-tags", "--no-recurse-submodules",
                    "--revision=refs/heads/main", "--", "./source.bundle", "checkout", NULL};
    return launch(fd, argv, env);
}

// Publish one complete checkout from the operator's private profile. A
// destination is a single new leaf of the same root inspected at preflight.
static int publish_clone(int root, char *name, char *payload, size_t length) {
    if (!*name || *name == '.' || strchr(name, '/') || length < 18 ||
        payload[16] != '/' || memchr(payload + 16, 0, length - 16) != payload + length - 1)
        return DENIED;

    uint64_t device, inode;
    memcpy(&device, payload, 8);
    memcpy(&inode, payload + 8, 8);
    struct stat info;
    if (fstat(root, &info) || info.st_dev != be64toh(device) || info.st_ino != be64toh(inode))
        return DENIED;

    int stage = workspace_root(payload + 16);
    if (stage < 0 || beneath(stage, "checkout", O_DIRECTORY) < 0)
        return DENIED;
    if (renameat2(stage, "checkout", root, name, RENAME_NOREPLACE))
        return failure();
    return reply("ok", 2);
}

#endif
