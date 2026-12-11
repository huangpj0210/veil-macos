#ifndef VEIL_PTY_H
#define VEIL_PTY_H

#include <sys/types.h>

/// Starts `path` on a new pseudo-terminal in its own session and process
/// group (§9.5). Returns 0 or an errno value. The master end is non-blocking
/// and close-on-exec. Between fork and exec the child only makes
/// async-signal-safe calls: it resets signal dispositions and the mask, closes
/// every inherited descriptor above stderr, changes directory and execs.
int veil_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *directory,
                   unsigned short rows, unsigned short columns, int *master_out, pid_t *pid_out);

/// Sets the terminal size; returns 0 or an errno value.
int veil_pty_resize(int master, unsigned short rows, unsigned short columns);

#endif
