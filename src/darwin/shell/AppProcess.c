/* Child processes, port probes and clocks for AppCore on macOS. See AppShell.h. */
#include "AppShell.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#define MAX_TREE 512
#define KILL_GRACE_MS 2000

extern char **environ;

/*
 * Windows kills the servers through a kill-on-close job. The counterpart here: every group
 * holds a small watcher that blocks on a pipe whose other end only this process has. The
 * pipe closes however this process ends, and the watcher then takes its whole group down.
 */
static const char *const WRAPPER =
    "( read -r _ <&3; trap '' TERM; kill -TERM 0; sleep 3; kill -KILL 0 ) &\n"
    "exec 3<&-\n"
    "exec /bin/sh -c \"$1\"\n";

static int g_life_read = -1;
static int g_life_write = -1;
static pthread_once_t g_life_once = PTHREAD_ONCE_INIT;

static void open_life_pipe(void) {
    int fds[2];
    if (pipe(fds) != 0) {
        return;
    }
    /* Above the numbers the child uses, and never leaked into other children. */
    g_life_read = fcntl(fds[0], F_DUPFD_CLOEXEC, 10);
    g_life_write = fcntl(fds[1], F_DUPFD_CLOEXEC, 10);
    close(fds[0]);
    close(fds[1]);
}

/* A program started from Finder gets a bare PATH: add the usual homes of bun and node. */
void ac_extend_path(void) {
    char path[8192];
    char dirs[3][PATH_MAX];
    const char *home = getenv("HOME");
    const char *old = getenv("PATH");
    snprintf(path, sizeof(path), "%s", old && *old ? old : "/usr/bin:/bin:/usr/sbin:/sbin");
    snprintf(dirs[0], sizeof(dirs[0]), "%s/.bun/bin", home ? home : "");
    snprintf(dirs[1], sizeof(dirs[1]), "/opt/homebrew/bin");
    snprintf(dirs[2], sizeof(dirs[2]), "/usr/local/bin");
    for (int i = 0; i < 3; i++) {
        char probe[8200], needle[PATH_MAX + 4];
        snprintf(probe, sizeof(probe), ":%s:", path);
        snprintf(needle, sizeof(needle), ":%s:", dirs[i]);
        if (!strstr(probe, needle)) {
            size_t used = strlen(path);
            snprintf(path + used, sizeof(path) - used, ":%s", dirs[i]);
        }
    }
    setenv("PATH", path, 1);
}

const char *ac_search_path(void) {
    const char *path = getenv("PATH");
    return path ? path : "";
}

int ac_exec_path(char *buffer, int size) {
    char raw[PATH_MAX], real[PATH_MAX];
    uint32_t rawSize = sizeof(raw);
    if (_NSGetExecutablePath(raw, &rawSize) != 0 || !realpath(raw, real)) {
        return 0;
    }
    return snprintf(buffer, (size_t)size, "%s", real) < size;
}

int ac_spawn(const char *workDir, const char *command, const char *logPath) {
    pid_t pid = -1;
    sigset_t none, defaults;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_t files;
    char *argv[] = {"sh", "-c", (char *)WRAPPER, "appcore", (char *)command, NULL};

    pthread_once(&g_life_once, open_life_pipe);
    if (g_life_read < 0) {
        return -1;
    }
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT |
                                        POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
    posix_spawnattr_setpgroup(&attr, 0);
    sigemptyset(&none);
    posix_spawnattr_setsigmask(&attr, &none);
    sigemptyset(&defaults);
    sigaddset(&defaults, SIGPIPE);
    sigaddset(&defaults, SIGTERM);
    sigaddset(&defaults, SIGINT);
    posix_spawnattr_setsigdefault(&attr, &defaults);

    posix_spawn_file_actions_init(&files);
    posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&files, 1, logPath ? logPath : "/dev/null",
                                     O_WRONLY | O_CREAT | O_TRUNC, 0644);
    posix_spawn_file_actions_adddup2(&files, 1, 2);
    posix_spawn_file_actions_adddup2(&files, g_life_read, 3);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (workDir && *workDir) {
        posix_spawn_file_actions_addchdir_np(&files, workDir);
    }
#pragma clang diagnostic pop

    int rc = posix_spawn(&pid, "/bin/sh", &files, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&files);
    posix_spawnattr_destroy(&attr);
    return rc == 0 ? (int)pid : -1;
}

static int decode_status(int status) {
    return WIFSIGNALED(status) ? 128 + WTERMSIG(status) : WEXITSTATUS(status);
}

int ac_wait(int pid) {
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            return -1;
        }
    }
    /* What is left of the group is the watcher (and strays of a finished build). */
    kill(-pid, SIGKILL);
    return decode_status(status);
}

int ac_has_exited(int pid, int *exitCode) {
    int status = 0;
    if (waitpid(pid, &status, WNOHANG) != pid) {
        return 0;
    }
    *exitCode = decode_status(status);
    return 1;
}

/* Appends pid and all its descendants, parents first. */
static void collect_tree(pid_t pid, pid_t *list, int *count) {
    pid_t children[256] = {0};
    if (*count >= MAX_TREE || pid <= 1) {
        return;
    }
    for (int i = 0; i < *count; i++) {
        if (list[i] == pid) {
            return;
        }
    }
    list[(*count)++] = pid;
    if (proc_listchildpids(pid, children, sizeof(children)) <= 0) {
        return;
    }
    for (int i = 0; i < 256 && children[i] > 0; i++) {
        collect_tree(children[i], list, count);
    }
}

static int is_running(pid_t pid) {
    struct proc_bsdinfo info;
    waitpid(pid, NULL, WNOHANG); /* reap it if it is our own child */
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info)) {
        return 0;
    }
    return info.pbi_status != SZOMB;
}

void ac_kill_trees(const int *pids, int count) {
    pid_t list[MAX_TREE];
    int total = 0;
    /* The tree is read first: once a parent is gone its children cannot be found. */
    for (int i = 0; i < count; i++) {
        collect_tree(pids[i], list, &total);
    }
    for (int i = total - 1; i >= 0; i--) {
        kill(list[i], SIGTERM);
    }
    for (int waited = 0; waited < KILL_GRACE_MS; waited += 50) {
        int alive = 0;
        for (int i = 0; i < total; i++) {
            alive += is_running(list[i]);
        }
        if (!alive) {
            break;
        }
        usleep(50 * 1000);
    }
    for (int i = total - 1; i >= 0; i--) {
        if (is_running(list[i])) {
            kill(list[i], SIGKILL);
        }
    }
    /* Whatever else is left in the groups we created. */
    for (int i = 0; i < count; i++) {
        if (pids[i] > 1 && getpgid(pids[i]) != getpgrp()) {
            kill(-pids[i], SIGKILL);
        }
    }
}

int ac_run(const char *path, const char *arg1, const char *arg2, const char *arg3) {
    pid_t pid;
    int status = 0;
    char *argv[] = {(char *)path, (char *)arg1, (char *)arg2, (char *)arg3, NULL};
    if (posix_spawn(&pid, path, NULL, NULL, argv, environ) != 0) {
        return -1;
    }
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            return -1;
        }
    }
    return decode_status(status);
}

static int try_connect(int family, int port, int timeoutMs) {
    struct sockaddr_in v4 = {0};
    struct sockaddr_in6 v6 = {0};
    struct sockaddr *addr;
    socklen_t size;
    int open = 0, error = 0;
    int fd = socket(family, SOCK_STREAM, 0);
    if (fd < 0) {
        return 0;
    }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, O_NONBLOCK);
    if (family == AF_INET) {
        v4.sin_len = sizeof(v4);
        v4.sin_family = AF_INET;
        v4.sin_port = htons((uint16_t)port);
        v4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr = (struct sockaddr *)&v4;
        size = sizeof(v4);
    } else {
        v6.sin6_len = sizeof(v6);
        v6.sin6_family = AF_INET6;
        v6.sin6_port = htons((uint16_t)port);
        v6.sin6_addr = in6addr_loopback;
        addr = (struct sockaddr *)&v6;
        size = sizeof(v6);
    }
    if (connect(fd, addr, size) == 0) {
        open = 1;
    } else if (errno == EINPROGRESS) {
        struct pollfd wait = {fd, POLLOUT, 0};
        socklen_t length = sizeof(error);
        if (poll(&wait, 1, timeoutMs) > 0 &&
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0) {
            open = error == 0;
        }
    }
    close(fd);
    return open;
}

/* Both families: node-based dev servers often listen on ::1 only. */
int ac_port_open(int port, int timeoutMs) {
    return try_connect(AF_INET, port, timeoutMs) || try_connect(AF_INET6, port, timeoutMs);
}

uint64_t ac_cpu_idle_ticks(void) {
    host_cpu_load_info_data_t load;
    mach_msg_type_number_t size = HOST_CPU_LOAD_INFO_COUNT;
    mach_port_t host = mach_host_self();
    kern_return_t rc = host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&load, &size);
    mach_port_deallocate(mach_task_self(), host);
    return rc == KERN_SUCCESS ? load.cpu_ticks[CPU_STATE_IDLE] : 0;
}
