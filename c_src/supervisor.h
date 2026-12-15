#ifndef EXOS_SUPERVISOR_H
#define EXOS_SUPERVISOR_H

#include <poll.h>
#include <sys/resource.h>
#include <time.h>

#define WALL_MS 2000
#define STREAM_LIMIT 3072

struct stream {
    int fd[2];
    unsigned char bytes[STREAM_LIMIT];
    size_t used;
    int truncated;
};

static int limit(int resource, rlim_t soft, rlim_t hard) {
    struct rlimit budget = {soft, hard};
    return setrlimit(resource, &budget);
}

static void run_child(pid_t parent, int binary, char **argv, int null,
                      int out, int err, int failure_fd) {
    char *env[] = {"LANG=C", "LC_ALL=C", NULL};
    sigset_t empty;
    sigemptyset(&empty);
    umask(0077);
    if (!prctl(PR_SET_PDEATHSIG, SIGKILL) && getppid() == parent &&
        dup2(null, STDIN_FILENO) >= 0 && dup2(out, STDOUT_FILENO) >= 0 &&
        dup2(err, STDERR_FILENO) >= 0 &&
        !syscall(SYS_close_range, 3U, ~0U, CLOSE_RANGE_CLOEXEC) &&
        signal(SIGXCPU, SIG_DFL) != SIG_ERR && signal(SIGXFSZ, SIG_DFL) != SIG_ERR &&
        !sigprocmask(SIG_SETMASK, &empty, NULL) &&
        !limit(RLIMIT_CORE, 0, 0) && !limit(RLIMIT_NOFILE, 64, 64) &&
        !limit(RLIMIT_AS, 128 << 20, 128 << 20) &&
        !limit(RLIMIT_FSIZE, 1 << 20, 1 << 20) && !limit(RLIMIT_CPU, 1, 2))
        syscall(SYS_execveat, binary, "", argv, env, AT_EMPTY_PATH);

    // The close-on-exec pipe distinguishes setup/exec failure from a
    // successful invocation of a program that itself returns 126.
    if (write(failure_fd, "!", 1) != 1)
        _exit(127);
    _exit(126);
}

static int open_stream(struct stream *s) {
    if (pipe2(s->fd, O_CLOEXEC))
        return -1;
    // Only the reader is nonblocking. Programs get ordinary blocking pipes.
    return fcntl(s->fd[0], F_SETFL, O_NONBLOCK);
}

// One read per ready stream per poll so a noisy writer cannot starve the
// other stream, the deadline or Port closure. Keep draining after the cap.
static int capture(struct stream *s) {
    unsigned char chunk[8192];
    ssize_t n = read(s->fd[0], chunk, sizeof(chunk));
    if (n < 0)
        return -1;
    if (!n) {
        close(s->fd[0]);
        s->fd[0] = -1;
        return 0;
    }
    size_t take = n;
    if (take > STREAM_LIMIT - s->used) {
        take = STREAM_LIMIT - s->used;
        s->truncated = 1;
    }
    memcpy(s->bytes + s->used, chunk, take);
    s->used += take;
    return 0;
}

// The one-shot helper is the sole reaper. Once the leader has been reaped,
// every surviving branch of its tree has a direct child here, even after
// setsid or double fork. Verify parentage and keep each PID unreaped until
// after signalling it. Repeat for any newly adopted descendants.
static int reap_tree(int children) {
    for (;;) {
        pid_t done = waitpid(-1, NULL, WNOHANG);
        if (done < 0)
            return errno == ECHILD ? 0 : -1;
        if (done)
            continue;
        // Always read fresh kernel state. A buffered rewind can replay the
        // previous child list after waitpid has already released that PID.
        char first[32];
        ssize_t size = pread(children, first, sizeof(first) - 1, 0);
        if (size <= 0)
            return -1;
        first[size] = 0;
        int pid;
        siginfo_t info = {0};
        if (sscanf(first, "%d", &pid) != 1 || pid <= 1 ||
            waitid(P_PID, pid, &info, WEXITED | WNOHANG | WNOWAIT))
            return -1;
        if (kill(pid, SIGKILL) && errno != ESRCH)
            return -1;
        if (waitpid(pid, NULL, 0) != pid)
            return -1;
    }
}

static int64_t now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts))
        return -1;
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

// Control frames use this one launcher's Port. No client PID or signal
// crosses the boundary. The helper is the only waiter, so the leader's
// PID cannot be reused until this helper reaps it.
static int sample_child(pid_t child, int64_t elapsed) {
    clockid_t clock;
    struct timespec cpu;
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/statm", child);
    FILE *statm = fopen(path, "re");
    if (!statm)
        return reply("N", 1);
    unsigned long long pages;
    int fields = fscanf(statm, "%*s %llu", &pages);
    fclose(statm);
    long page_size = sysconf(_SC_PAGESIZE);
    siginfo_t state = {0};
    if (fields != 1 || page_size <= 0 || clock_getcpuclockid(child, &clock) ||
        clock_gettime(clock, &cpu) ||
        waitid(P_PID, child, &state, WEXITED | WNOHANG | WNOWAIT) || state.si_pid)
        return reply("N", 1);
    uint64_t metrics[] = {
        htobe64(elapsed),
        htobe64((uint64_t)cpu.tv_sec * 1000000 + cpu.tv_nsec / 1000),
        htobe64(pages * page_size)
    };
    unsigned char packet[1 + sizeof(metrics)] = {'P'};
    memcpy(packet + 1, metrics, sizeof(metrics));
    return reply(packet, sizeof(packet));
}

enum outcome { EXITED, SIGNALLED, TIMED_OUT, CPU_LIMIT, FILE_SIZE_LIMIT, LOST, TERMINATED };

static enum outcome monitor(pid_t child, int64_t deadline, struct stream *out,
                            struct stream *err, int setup, int *status) {
    unsigned char command[3];
    size_t used = 0;
    for (;;) {
        pid_t done = waitpid(child, status, WNOHANG);
        if (done == child) {
            if (WIFEXITED(*status))
                return EXITED;
            switch (WTERMSIG(*status)) {
            case SIGXCPU: return CPU_LIMIT;
            case SIGXFSZ: return FILE_SIZE_LIMIT;
            default: return SIGNALLED;
            }
        }
        int64_t now = now_ms();
        if (done < 0 || now < 0)
            return LOST;
        if (now >= deadline)
            return TIMED_OUT;
        struct pollfd fds[] = {
            {STDIN_FILENO, POLLIN, 0},
            {out->fd[0], POLLIN, 0},
            {err->fd[0], POLLIN, 0},
            {setup, POLLIN, 0}
        };
        int remaining = deadline - now;
        if (poll(fds, 4, remaining > 20 ? 20 : remaining) < 0 ||
            (fds[1].revents && capture(out)) || (fds[2].revents && capture(err)))
            return LOST;
        if (fds[3].revents) {
            // Only a clean EOF on the close-on-exec pipe publishes the handle.
            // Leave any setup error byte for launch() to classify.
            if (fds[3].revents == POLLHUP && reply("ready", 5))
                return LOST;
            setup = -1;
        }
        if (fds[0].revents) {
            ssize_t n = read(STDIN_FILENO, command + used, sizeof(command) - used);
            if (n <= 0)
                return LOST;
            used += n;
            if (used < sizeof(command))
                continue;
            used = 0;
            if (command[0] || command[1] != 1 || setup >= 0)
                return LOST;
            if (command[2] == 'T')
                return TERMINATED;
            if (command[2] != 'I' || sample_child(child, now_ms() - (deadline - WALL_MS)))
                return LOST;
        }
    }
}

static int report(enum outcome reason, int status, struct stream *out, struct stream *err) {
    // No writers remain. Collect any bytes still buffered in each pipe.
    while (out->fd[0] >= 0)
        if (capture(out))
            return UNCERTAIN;
    while (err->fd[0] >= 0)
        if (capture(err))
            return UNCERTAIN;

    // An observed deadline and the eventual wait status are independent.
    // A leader may exit normally between the deadline check and SIGKILL.
    unsigned char packet[6 + 2 * STREAM_LIMIT];
    packet[0] = reason;
    packet[1] = WIFEXITED(status) ? WEXITSTATUS(status) : 0;
    packet[2] = WIFSIGNALED(status) ? WTERMSIG(status) : 0;
    packet[3] = out->truncated | (err->truncated << 1);
    uint16_t length = htobe16(out->used);
    memcpy(packet + 4, &length, sizeof(length));
    memcpy(packet + 6, out->bytes, out->used);
    memcpy(packet + 6 + out->used, err->bytes, err->used);
    return reply(packet, 6 + out->used + err->used);
}

static int launch(int binary, char **argv) {
    struct stream out = {0}, err = {0};
    int setup[2];
    int null = open("/dev/null", O_RDONLY | O_CLOEXEC);
    int children = open("/proc/thread-self/children", O_RDONLY | O_CLOEXEC);
    if (null < 0 || children < 0 || open_stream(&out) || open_stream(&err) ||
        pipe2(setup, O_CLOEXEC) || signal(SIGCHLD, SIG_DFL) == SIG_ERR ||
        prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) || prctl(PR_SET_CHILD_SUBREAPER, 1))
        return UNAVAILABLE;

    // Replace the workspace request alarm before forking. The helper must
    // stay alive through timeout cleanup even when the BEAM closes the Port.
    alarm(0);
    int64_t start = now_ms();
    if (start < 0)
        return UNAVAILABLE;
    pid_t parent = getpid();
    pid_t child = fork();
    if (child < 0)
        return UNAVAILABLE;
    if (!child)
        run_child(parent, binary, argv, null, out.fd[1], err.fd[1], setup[1]);

    close(out.fd[1]);
    close(err.fd[1]);
    close(setup[1]);
    int status = 0;
    // A disconnected Port must not kill the subreaper while it is sending
    // readiness or metrics. Only the parent ignores SIGPIPE.
    enum outcome reason = LOST;
    if (signal(SIGPIPE, SIG_IGN) != SIG_ERR)
        reason = monitor(child, start + WALL_MS, &out, &err, setup[0], &status);
    if (reason == TIMED_OUT || reason == TERMINATED) {
        if (kill(child, SIGKILL) || waitpid(child, &status, 0) != child)
            reason = LOST;
        else if (reason == TERMINATED && (!WIFSIGNALED(status) || WTERMSIG(status) != SIGKILL))
            reason = WIFEXITED(status) ? EXITED : SIGNALLED;
    }
    if (reap_tree(children) || reason == LOST)
        return UNCERTAIN;
    char failed;
    ssize_t n = read(setup[0], &failed, 1);
    if (n != 0)
        return n > 0 ? UNAVAILABLE : UNCERTAIN;
    return report(reason, status, &out, &err);
}

#endif
