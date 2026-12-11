#include "veil_pty.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

int veil_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *directory,
                   unsigned short rows, unsigned short columns, int *master_out, pid_t *pid_out) {
    struct winsize size;
    memset(&size, 0, sizeof size);
    size.ws_row = rows;
    size.ws_col = columns;

    // Everything the child needs is prepared before fork.
    long max_fd = sysconf(_SC_OPEN_MAX);
    if (max_fd < 0) max_fd = 65536;
    if (max_fd > 262144) max_fd = 262144;
    sigset_t no_signals;
    sigemptyset(&no_signals);
    struct sigaction defaults;
    memset(&defaults, 0, sizeof defaults);
    defaults.sa_handler = SIG_DFL;

    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &size);
    if (pid < 0) return errno;
    if (pid == 0) {
        for (int sig = 1; sig < NSIG; sig++) {
            if (sig != SIGKILL && sig != SIGSTOP) sigaction(sig, &defaults, NULL);
        }
        sigprocmask(SIG_SETMASK, &no_signals, NULL);
        for (int fd = 3; fd < max_fd; fd++) close(fd);
        if (directory != NULL && chdir(directory) != 0) _exit(126);
        execve(path, argv, envp);
        _exit(127);
    }
    fcntl(master, F_SETFD, FD_CLOEXEC);
    int flags = fcntl(master, F_GETFL);
    if (flags >= 0) fcntl(master, F_SETFL, flags | O_NONBLOCK);
    *master_out = master;
    *pid_out = pid;
    return 0;
}

int veil_pty_resize(int master, unsigned short rows, unsigned short columns) {
    struct winsize size;
    memset(&size, 0, sizeof size);
    size.ws_row = rows;
    size.ws_col = columns;
    return ioctl(master, TIOCSWINSZ, &size) == 0 ? 0 : errno;
}
