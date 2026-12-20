// The parent keeps stdin open for the lifetime of this launch. If Mercury exits
// (even on a crash), EOF causes us to kill and reap only our own server.
#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <signal.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static volatile sig_atomic_t stopping;
static void request_stop(int signo) {
    (void)signo;
    stopping = 1;
}

// The child blocks on a private pipe until Mercury knows its PID and start
// time. A guard killed before that point closes the pipe without a launch.
static void launch(char *path, char **argv, int gate, int input[2]) {
    char ready;
    if (read(gate, &ready, 1) != 1 || ready != '1') _exit(1);
    close(gate);
    if (dup2(input[0], STDIN_FILENO) < 0) _exit(1);
    close(input[0]);
    argv[0] = path;
    char *environment[] = { "PATH=/usr/bin:/bin", NULL };
    execve(path, argv, environment);
    _exit(1);
}

int main(int argc, char **argv) {
    pid_t parent = getppid();
    if (argc < 2 || parent <= 1) return 1;
    char path[PATH_MAX];
    uint32_t length = sizeof(path);
    if (_NSGetExecutablePath(path, &length)) return 1;
    char *name = strrchr(path, '/');
    if (!name || strlcpy(name + 1, "llama-server", sizeof(path) - (name + 1 - path)) >=
        sizeof(path) - (name + 1 - path)) return 1;

    // Keep the API key out of argv, the environment, and the filesystem.
    char key[37];
    for (size_t n = 0; n < sizeof(key);) {
        ssize_t count = read(STDIN_FILENO, key + n, sizeof(key) - n);
        if (count <= 0) return 1;
        n += count;
    }
    int input[2];
    if (key[36] != '\n' || pipe(input) || write(input[1], key, sizeof(key)) != sizeof(key)) return 1;
    close(input[1]);
    // A normal termination request must not strand the server. Caught handlers
    // reset to the default disposition when the server executable is spawned.
    struct sigaction action = { .sa_handler = request_stop };
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGTERM, &action, NULL) || sigaction(SIGINT, &action, NULL) ||
        sigaction(SIGHUP, &action, NULL)) return 1;
    int gate[2];
    if (pipe(gate)) return 1;
    pid_t child = fork();
    if (child < 0) return 1;
    if (child == 0) {
        close(gate[1]);
        launch(path, argv, gate[0], input);
    }
    close(input[0]);
    close(gate[0]);
    char ready;
    if (read(STDIN_FILENO, &ready, 1) != 1 || ready != '1' ||
        write(gate[1], &ready, 1) != 1) stopping = 1;
    close(gate[1]);

    struct pollfd control = { .fd = STDIN_FILENO, .events = POLLIN };
    while (!stopping && getppid() == parent) {
        pid_t result = waitpid(child, NULL, WNOHANG);
        if (result == child) return 2; // Only this exit code warrants a restart.
        if (result < 0 && errno != EINTR) return 1;
        int event = poll(&control, 1, 250);
        if (event > 0 || (event < 0 && errno != EINTR)) break;
    }
    kill(child, SIGKILL);
    while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
    return 0;
}
