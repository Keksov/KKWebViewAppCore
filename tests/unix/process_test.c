/* Checks src/unix/shell/AppProcess.c without any window. Run by run_tests.sh. */
#include "AppShell.h"

#include <arpa/inet.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static int failures = 0;

static void check(const char *name, int ok) {
    printf("%s  %s\n", ok ? "PASS" : "FAIL", name);
    failures += !ok;
}

/* Processes whose command line holds marker. */
static int count(const char *marker) {
    char command[256];
    int n = 0;
#ifdef __linux__
    const char *options = "-A"; /* not the shell popen starts, whose command line has it too */
#else
    const char *options = "";
#endif
    snprintf(command, sizeof(command), "pgrep %s -f '%s' | wc -l", options, marker);
    FILE *out = popen(command, "r");
    if (out) {
        if (fscanf(out, "%d", &n) != 1) n = -1;
        pclose(out);
    }
    return n;
}

static int gone(const char *marker, int seconds) {
    for (int i = 0; i < seconds * 10; i++) {
        if (count(marker) == 0) return 1;
        usleep(100000);
    }
    return 0;
}

static int listen_on(int family, int *port) {
    struct sockaddr_storage any = {0};
    socklen_t size = family == AF_INET ? sizeof(struct sockaddr_in) : sizeof(struct sockaddr_in6);
    int fd = socket(family, SOCK_STREAM, 0);
    any.ss_family = (sa_family_t)family;
    if (family == AF_INET) {
        ((struct sockaddr_in *)&any)->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    } else {
        ((struct sockaddr_in6 *)&any)->sin6_addr = in6addr_loopback;
    }
    bind(fd, (struct sockaddr *)&any, size);
    listen(fd, 1);
    getsockname(fd, (struct sockaddr *)&any, &size);
    *port = ntohs(family == AF_INET ? ((struct sockaddr_in *)&any)->sin_port
                                    : ((struct sockaddr_in6 *)&any)->sin6_port);
    return fd;
}

int main(void) {
    char text[256] = "", path[1024];
    int code = -1, port = 0;

    /* The markers are sleep times nobody else uses. */
    int pid = ac_spawn("/usr", "pwd; echo err >&2; exit 7", "/tmp/appcore-process-test.log");
    check("exit code of a finished command", ac_wait(pid) == 7);
    FILE *log = fopen("/tmp/appcore-process-test.log", "r");
    if (log) {
        text[fread(text, 1, sizeof(text) - 1, log)] = 0;
        fclose(log);
    }
    unlink("/tmp/appcore-process-test.log");
    check("working directory and both outputs in the log", strcmp(text, "/usr\nerr\n") == 0);

    pid = ac_spawn("/", "sleep 98761 & sleep 98761 & wait", NULL);
    usleep(400000);
    check("children are running", count("^sleep 98761") == 2);
    check("a running server is not reported as ended", !ac_has_exited(pid, &code));
    ac_kill_trees(&pid, 1);
    check("the whole tree is stopped", gone("^sleep 98761", 1));

    pid = ac_spawn("/", "trap '' TERM; sleep 98762 & wait; sleep 98762", NULL);
    usleep(400000);
    ac_kill_trees(&pid, 1);
    check("a tree that ignores SIGTERM is stopped", gone("98762", 1));

    pid = ac_spawn("/", "exec sleep 98765", NULL);
    usleep(300000);
    kill(pid, SIGKILL);
    usleep(200000);
    check("a dead server is noticed", ac_has_exited(pid, &code) && code == 128 + SIGKILL);

    /* Our own sudden death must not leave servers behind. */
    pid_t parent = fork();
    if (parent == 0) {
        ac_exec_path(path, sizeof(path));
        execl(path, path, "--spawn-and-hang", NULL);
        _exit(1);
    }
    sleep(1);
    check("server of the parent is running", count("^sleep 98763") == 1);
    kill(parent, SIGKILL);
    waitpid(parent, NULL, 0);
    check("server dies with a killed parent", gone("98763", 6));

    int v4 = listen_on(AF_INET, &port);
    check("IPv4 listener is seen", ac_port_open(port, 150));
    close(v4);
    check("closed port is free", !ac_port_open(port, 150));
    int v6 = listen_on(AF_INET6, &port);
    check("IPv6-only listener is seen", ac_port_open(port, 150));
    close(v6);

    check("idle counter works", ac_cpu_idle_ticks() > 0);
    setenv("PATH", "/usr/bin:/bin", 1);
    ac_extend_path();
    ac_extend_path();
    char *first = strstr(ac_search_path(), "/usr/local/bin");
    check("PATH is extended once", first && !strstr(first + 1, "/usr/local/bin"));

    printf("%d failed\n", failures);
    return failures != 0;
}

__attribute__((constructor)) static void hang(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--spawn-and-hang") == 0) {
        ac_spawn("/", "sleep 98763", NULL);
        for (;;) pause();
    }
}
