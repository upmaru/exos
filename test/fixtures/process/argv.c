#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

extern char **environ;

static int output(int both) {
    unsigned char bytes[4096];
    memset(bytes, 0xff, sizeof(bytes));
    for (int i = 0; i < 64; i++)
        if (fwrite(bytes, 1, sizeof(bytes), stderr) != sizeof(bytes))
            return 1;
    memset(bytes, 0, sizeof(bytes));
    size_t amount = both ? sizeof(bytes) : 3072;
    return fwrite(bytes, 1, amount, stdout) == amount ? 0 : 1;
}

// Synchronize with a detached grandchild before the leader exits or hits
// a limit. Both descendants deliberately keep the output pipes open.
static int tree(const char *mode) {
    int ready[2];
    if (pipe(ready))
        return 1;
    pid_t child = fork();
    if (child < 0)
        return 1;
    if (!child) {
        close(ready[0]);
        if (setsid() < 0)
            _exit(1);
        pid_t grandchild = fork();
        if (grandchild < 0)
            _exit(1);
        if (!grandchild) {
            pid_t pid = getpid();
            if (write(ready[1], &pid, sizeof(pid)) != sizeof(pid))
                _exit(1);
        }
        close(ready[1]);
        sleep(10);
        _exit(2);
    }
    close(ready[1]);
    pid_t descendant;
    if (read(ready[0], &descendant, sizeof(descendant)) != sizeof(descendant))
        return 1;
    printf("%d %d %d\n", getpid(), child, descendant);
    fflush(stdout);
    if (!strcmp(mode, "cpu")) {
        // Consume actual CPU time until the kernel enforces RLIMIT_CPU.
        for (;;) {}
    } else if (!strcmp(mode, "cancel")) {
        int fd = open("pids", O_CREAT | O_EXCL | O_WRONLY, 0600);
        if (fd < 0 || dprintf(fd, "%d %d %d", getpid(), child, descendant) < 0)
            return 1;
        close(fd);
        sleep(10);
    } else if (!strcmp(mode, "timeout")) {
        close(STDOUT_FILENO);
        close(STDERR_FILENO);
        sleep(10);
    } else if (!strcmp(mode, "file")) {
        int fd = open("limit", O_CREAT | O_EXCL | O_WRONLY, 0600);
        if (fd < 0 || lseek(fd, 1 << 20, SEEK_SET) < 0)
            return 1;
        return write(fd, "x", 1) == 1 ? 3 : 4;
    }
    return 0;
}

int main(int argc, char **argv) {
    char directory[4096];
    if (!getcwd(directory, sizeof(directory)) || !getuid() || !geteuid())
        return 1;
    if (argc == 5) {
        if (!strcmp(argv[3], "fail")) {
            fputs("partial", stdout);
            fputs("diagnostic", stderr);
            return 126;
        }
        if (!strcmp(argv[3], "signal"))
            return raise(SIGTERM);
        if (!strcmp(argv[3], "flood"))
            return output(!strcmp(argv[4], "both"));
        if (!strcmp(argv[3], "tree"))
            return tree(argv[4]);
        if (!strcmp(argv[3], "limits")) {
            struct rlimit r;
            int resources[] = {RLIMIT_CPU, RLIMIT_AS, RLIMIT_NOFILE, RLIMIT_FSIZE, RLIMIT_CORE};
            for (int i = 0; i < 5; i++) {
                if (getrlimit(resources[i], &r))
                    return 1;
                printf("%lu/%lu\n", (unsigned long)r.rlim_cur, (unsigned long)r.rlim_max);
            }
            return 0;
        }
    }
    printf("%s%c", directory, 0);
    for (int i = 1; i < argc; i++)
        printf("%s%c", argv[i], 0);
    for (char **env = environ; *env; ++env)
        printf("%s%c", *env, 0);
    return 0;
}
