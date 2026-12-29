#define _GNU_SOURCE
#include "CProcess.h"
#include <spawn.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/wait.h>
#include <sys/socket.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <time.h>
#include <termios.h>
#include <poll.h>
#include <string.h>
#ifdef __APPLE__
#include <dlfcn.h>
#endif

#ifndef HERD_VERSION
#define HERD_VERSION development
#endif
#define MV_TEXT(value) #value
#define MV_EXPAND(value) MV_TEXT(value)
const char *mv_version(void) { return MV_EXPAND(HERD_VERSION); }

static volatile sig_atomic_t cancelled = 0;
static void stop(int signal_number) { cancelled = signal_number; }
int mv_cancelled(void) { return cancelled; }
void mv_install_signal_handlers(void) {
    struct sigaction action = {0};
    action.sa_handler = stop;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, 0);
    sigaction(SIGTERM, &action, 0);
}

// The signal handler only flags work for the bot loop.
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "SIGHUP requires lock-free atomic stores");
static _Atomic int reload_requested;
void mv_request_reload(int signal_number) { reload_requested = 1; }
int mv_take_reload(void) { return atomic_exchange(&reload_requested, 0); }

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

// macOS checks privacy permissions against the app responsible for a process, which
// children inherit. This undocumented call, also used by LLDB and Firefox, makes the
// child responsible for itself. Without it the spawn must fail, not share permissions.
static int disclaim_child(posix_spawnattr_t *attributes) {
#ifdef __APPLE__
    int (*set)(posix_spawnattr_t *, int) = (int (*)(posix_spawnattr_t *, int))dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim");
    return set && set(attributes, 1) == 0 ? 0 : ENOTSUP;
#else
    (void)attributes;
    return 0;
#endif
}

static int spawn_child(const char *executable, char *const argv[], char *const envp[],
                       const char *directory, int input_fd, int output_fd, int error_fd,
                       int interactive, int disclaim, pid_t *pid) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    // Interactive prompts need the terminal after setup consumes piped input.
    int terminal_fd = interactive && input_fd < 0 && !isatty(STDIN_FILENO)
        ? open("/dev/tty", O_RDONLY | O_CLOEXEC) : -1;
    if (terminal_fd >= 0) input_fd = terminal_fd;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attributes);
    int error = posix_spawn_file_actions_addchdir_np(&actions, directory);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, output_fd, STDOUT_FILENO);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, error_fd, STDERR_FILENO);
    if (input_fd >= 0 && !error)
        error = posix_spawn_file_actions_adddup2(&actions, input_fd, STDIN_FILENO);
    else if (!interactive && !error)
        error = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    // Children start with default signal handling and nothing blocked. An
    // ignored or blocked signal in this process (or the Swift thread that
    // spawns) would otherwise be inherited; tokio-based tools such as codex
    // then never see their own helpers exit and hang.
    sigset_t none, all;
    sigemptyset(&none);
    sigfillset(&all);
    short flags = POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF;
    // Interactive sudo must remain in the foreground terminal's process group.
    if (!interactive) flags |= POSIX_SPAWN_SETPGROUP;
    if (!error) error = posix_spawnattr_setsigmask(&attributes, &none);
    if (!error) error = posix_spawnattr_setsigdefault(&attributes, &all);
    if (!error) error = posix_spawnattr_setflags(&attributes, flags);
    if (!interactive && !error) error = posix_spawnattr_setpgroup(&attributes, 0);
    if (disclaim && !error) error = disclaim_child(&attributes);
    if (!error) error = posix_spawn(pid, executable, &actions, &attributes, argv, envp);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    if (terminal_fd >= 0) close(terminal_fd);
    return error;
}

static void terminate_child(pid_t pid, int interactive, int reaped) {
    kill(interactive ? pid : -pid, SIGTERM);
    struct timespec grace = {0, 200000000};
    nanosleep(&grace, 0);
    kill(interactive ? pid : -pid, SIGKILL);
    if (!reaped) {
        int status;
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    }
}

// A dedicated process group lets timeouts stop the package manager's children,
// not just topgrade. Output goes to a file, avoiding full-pipe deadlocks.
int mv_run(const char *executable, char *const argv[], char *const envp[],
           const char *directory, int output_fd, double timeout, int interactive,
           int disclaim, int *timed_out) {
    pid_t pid = 0;
    int error = spawn_child(executable, argv, envp, directory, -1, output_fd, output_fd, interactive, disclaim, &pid);
    if (error) return -error;
    double deadline = now() + timeout;
    int status = 0;
    *timed_out = 0;
    for (;;) {
        pid_t result = waitpid(pid, &status, WNOHANG);
        if (result == pid) break;
        if (result < 0 && errno != EINTR) return -errno;
        if (cancelled || (timeout > 0 && now() >= deadline)) {
            *timed_out = !cancelled;
            terminate_child(pid, interactive, 0);
            return cancelled ? 128 + cancelled : 124;
        }
        struct timespec pause = {0, 20000000};
        nanosleep(&pause, 0);
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

int mv_capture(const char *executable, char *const argv[], char *const envp[],
               const char *directory, unsigned char *output, size_t capacity,
               size_t *output_size, double timeout) {
    *output_size = 0;
    if (timeout <= 0 || capacity == 0) return -EINVAL;
    int pipes[2];
    if (pipe(pipes) < 0) return -errno;
    int error = 0;
    if (fcntl(pipes[0], F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(pipes[1], F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(pipes[0], F_SETFL, O_NONBLOCK) < 0) error = errno;
    int discard = open("/dev/null", O_WRONLY | O_CLOEXEC);
    if (discard < 0) error = errno;
    pid_t pid = 0;
    if (!error) error = spawn_child(executable, argv, envp, directory, -1, pipes[1], discard, 0, 0, &pid);
    close(pipes[1]);
    if (discard >= 0) close(discard);
    if (error) { close(pipes[0]); return -error; }

    double deadline = now() + timeout;
    int status = 0, reaped = 0, eof = 0, result = 0;
    for (;;) {
        // Drain while waiting, so even a full pipe cannot deadlock the child.
        while (!eof) {
            unsigned char excess;
            size_t remaining = capacity - *output_size;
            ssize_t count = read(pipes[0], remaining ? output + *output_size : &excess,
                                 remaining ? remaining : 1);
            if (count > 0) {
                if (!remaining) { result = -EOVERFLOW; goto done; }
                *output_size += (size_t)count;
            } else if (count == 0) { eof = 1; }
            else if (errno == EINTR) { continue; }
            else if (errno == EAGAIN || errno == EWOULDBLOCK) { break; }
            else { result = -errno; goto done; }
        }
        if (!reaped) {
            pid_t waited = waitpid(pid, &status, WNOHANG);
            if (waited == pid) reaped = 1;
            else if (waited < 0 && errno != EINTR) { result = -errno; goto done; }
        }
        if (reaped && eof) {
            result = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
            break;
        }
        if (cancelled || now() >= deadline) {
            result = cancelled ? 128 + cancelled : 124;
            goto done;
        }
        struct timespec pause = {0, 20000000};
        nanosleep(&pause, 0);
    }
done:
    if (!reaped || !eof) terminate_child(pid, 0, reaped);
    close(pipes[0]);
    return result;
}

int mv_send(const char *executable, char *const argv[], char *const envp[],
            const char *directory, const unsigned char *input, size_t input_size,
            double timeout) {
    if (timeout <= 0) return -EINVAL;
    int sockets[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) < 0) return -errno;
    int error = 0;
    if (fcntl(sockets[0], F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(sockets[1], F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(sockets[0], F_SETFL, O_NONBLOCK) < 0) error = errno;
    // Suppress SIGPIPE per socket/write without changing the caller's signal policy.
#ifdef __APPLE__
    int no_sigpipe = 1;
    if (setsockopt(sockets[0], SOL_SOCKET, SO_NOSIGPIPE, &no_sigpipe, sizeof(no_sigpipe)) < 0) error = errno;
#endif
    int discard = open("/dev/null", O_WRONLY | O_CLOEXEC);
    if (discard < 0) error = errno;
    pid_t pid = 0;
    if (!error) error = spawn_child(executable, argv, envp, directory, sockets[1], discard, discard, 0, 0, &pid);
    close(sockets[1]);
    if (discard >= 0) close(discard);
    if (error) { close(sockets[0]); return -error; }

    double deadline = now() + timeout;
    size_t sent = 0;
    int status = 0, result = 0, reaped = 0;
    for (;;) {
        if (cancelled || now() >= deadline) {
            result = cancelled ? 128 + cancelled : 124;
            break;
        }
        if (sent < input_size) {
            int flags = 0;
#ifdef MSG_NOSIGNAL
            flags = MSG_NOSIGNAL;
#endif
            ssize_t count = send(sockets[0], input + sent, input_size - sent, flags);
            if (count > 0) sent += (size_t)count;
            else if (count < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
                result = -errno; break;
            }
        }
        if (sent == input_size && sockets[0] >= 0) { close(sockets[0]); sockets[0] = -1; }
        pid_t waited = waitpid(pid, &status, WNOHANG);
        if (waited == pid) {
            reaped = 1;
            result = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
            if (result == 0 && sent != input_size) result = -EPIPE;
            break;
        }
        if (waited < 0 && errno != EINTR) { result = -errno; break; }
        struct timespec pause = {0, 20000000};
        nanosleep(&pause, 0);
    }
    if (result != 0) terminate_child(pid, 0, reaped);
    if (sockets[0] >= 0) close(sockets[0]);
    return result;
}

static volatile sig_atomic_t password_signal = 0;
static void interrupt_password(int number) { password_signal = number; }
int mv_read_password(int terminal_fd, const char *prompt, unsigned char *output,
                     size_t capacity, size_t *output_size) {
    *output_size = 0;
    memset(output, 0, capacity);
    struct termios original, hidden;
    if (tcgetattr(terminal_fd, &original) < 0) return errno;
    int flags = fcntl(terminal_fd, F_GETFL);
    if (flags < 0 || fcntl(terminal_fd, F_SETFL, flags | O_NONBLOCK) < 0) return errno;
    hidden = original;
    hidden.c_lflag &= ~(ECHO | ECHONL);
    const int signals[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGTSTP, SIGTTIN, SIGTTOU, SIGALRM, SIGPIPE};
    struct sigaction saved[sizeof(signals) / sizeof(signals[0])], action = {0};
    action.sa_handler = interrupt_password;
    sigemptyset(&action.sa_mask);
    size_t installed = 0, count = 0;
    int error = 0, changed = 0;
    password_signal = 0;
    for (; installed < sizeof(signals) / sizeof(signals[0]); installed++) {
        if (sigaction(signals[installed], &action, &saved[installed]) < 0) { error = errno; goto cleanup; }
    }
    if (tcsetattr(terminal_fd, TCSAFLUSH, &hidden) < 0) { error = errno; goto cleanup; }
    changed = 1;
    if (write(terminal_fd, prompt, strlen(prompt)) != (ssize_t)strlen(prompt)) { error = EIO; goto cleanup; }
    for (;;) {
        if (password_signal || cancelled) { error = EINTR; break; }
        struct pollfd input = {terminal_fd, POLLIN, 0};
        int ready = poll(&input, 1, 100);
        if (ready < 0) { if (errno == EINTR) continue; error = errno; break; }
        if (!ready) continue;
        unsigned char byte;
        ssize_t size = read(terminal_fd, &byte, 1);
        if (size < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            error = errno; break;
        }
        if (!size) { error = ECANCELED; break; }
        if (byte == '\n' || byte == '\r') break;
        if (count == capacity) { error = EOVERFLOW; break; }
        output[count++] = byte;
    }
cleanup:
    if (changed) {
        (void)write(terminal_fd, "\n", 1);
        int restored;
        do { restored = tcsetattr(terminal_fd, TCSANOW, &original); } while (restored < 0 && errno == EINTR);
        (void)tcflush(terminal_fd, TCIFLUSH);
        if (restored < 0) error = errno;
    }
    if (fcntl(terminal_fd, F_SETFL, flags) < 0) error = errno;
    while (installed) {
        installed--;
        if (sigaction(signals[installed], &saved[installed], 0) < 0) error = errno;
    }
    int interrupted = password_signal;
    if (interrupted || cancelled) error = EINTR;
    if (error) memset(output, 0, capacity);
    else *output_size = count;
    if (interrupted) kill(getpid(), interrupted);
    return error;
}
