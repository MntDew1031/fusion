#include "FusionTerminalSupport.h"
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/proc_info.h>
#include <sys/proc.h>
#include <libproc.h>
#include <util.h>
#include <spawn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <termios.h>
#include <pwd.h>

int fusion_terminal_interrupt_character(int master, uint8_t *character) {
    if (!character) { errno = EINVAL; return -1; }
    struct termios settings;
    if (tcgetattr(master, &settings) < 0) return -1;
    if (!(settings.c_lflag & ISIG) || settings.c_cc[VINTR] == _POSIX_VDISABLE) {
        errno = ENOTSUP; return -1;
    }
    *character = settings.c_cc[VINTR];
    return 0;
}

static int write_all(int fd, const void *bytes, size_t size) {
    const char *p = bytes;
    while (size) {
        ssize_t n = write(fd, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n; size -= (size_t)n;
    }
    return 0;
}
static void launch_fail(int stage) {
    int32_t record[2] = {stage, errno};
    (void)write_all(6, record, sizeof(record));
    _exit(127);
}
// Fixed inherited protocol: slave3, cwd4, privateHOME5, report6, configuration7.
// Launch IDs 1 and 2 isolate zsh/bash, 3 selects the manual login shell, and 4 selects SSH.
// Startup commands remain in the owning session's approved input stream.
int fusion_terminal_bootstrap_main(int argc, char *argv[]) {
    for (int fd = 8; fd < getdtablesize(); ++fd) close(fd);
    if (fcntl(6, F_SETFD, FD_CLOEXEC) < 0) launch_fail(1);
    uint32_t config[5]; size_t have = 0;
    while (have < sizeof(config)) {
        ssize_t n = read(7, (char *)config + have, sizeof(config) - have);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { errno = EINVAL; launch_fail(2); }
        have += (size_t)n;
    }
    if (config[0] != 2 || config[1] < 1 || config[1] > 1000 ||
        config[2] < 1 || config[2] > 1000 || config[3] < 1 || config[3] > 4 ||
        config[4] > 2048 || (config[3] == 4 ? argc < 2 : argc != 1)) { errno = EINVAL; launch_fail(2); }
    char imported[2048]; have = 0;
    while (have < config[4]) {
        ssize_t n = read(7, imported + have, config[4] - have);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { errno = EINVAL; launch_fail(2); }
        have += (size_t)n;
    }
    close(7);
    struct stat cwd, home, slave;
    if (fstat(4, &cwd) || !S_ISDIR(cwd.st_mode)) { errno = ENOTDIR; launch_fail(3); }
    if (fstat(5, &home) || !S_ISDIR(home.st_mode) || home.st_uid != getuid() ||
        (home.st_mode & 07777) != 0700) { errno = EACCES; launch_fail(4); }
    if (fstat(3, &slave) || !S_ISCHR(slave.st_mode) || !isatty(3)) { errno = ENOTTY; launch_fail(5); }
    char home_path[PATH_MAX];
    if (fcntl(5, F_GETPATH, home_path) < 0) launch_fail(4);
    struct stat checked;
    if (lstat(home_path, &checked) || checked.st_dev != home.st_dev || checked.st_ino != home.st_ino) {
        errno = ESTALE; launch_fail(4);
    }
    if (fchdir(4)) launch_fail(3);
    close(4); close(5);
    if (fusion_terminal_resize(3, config[1], config[2])) launch_fail(5);
    sigset_t mask; sigemptyset(&mask);
    if (sigprocmask(SIG_SETMASK, &mask, NULL)) launch_fail(6);
    for (int sig = 1; sig < NSIG; ++sig) {
        if (sig != SIGKILL && sig != SIGSTOP) signal(sig, SIG_DFL);
    }
    if (login_tty(3)) launch_fail(7);
    char home_env[PATH_MAX + 6], zdot_env[PATH_MAX + 9];
    snprintf(home_env, sizeof(home_env), "HOME=%s", home_path);
    snprintf(zdot_env, sizeof(zdot_env), "ZDOTDIR=%s", home_path);
    char *env[4 + 5 + 16 + 1] = {"TERM=xterm-256color", "LANG=en_US.UTF-8", "LC_ALL=en_US.UTF-8",
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin"};
    int count = 4;
    const char *shell = config[3] == 2 ? "/bin/bash" : "/bin/zsh";
    char agent_env[sizeof(imported) + sizeof("SSH_AUTH_SOCK=")];
    char login_name[PATH_MAX + 1];
    if (config[3] == 4) {
        env[3] = "PATH=/usr/bin:/bin";
        env[count++] = home_env;
        env[count++] = "SSH_ASKPASS_REQUIRE=never";
        if (config[4]) {
            if (imported[0] != '/') { errno = EINVAL; launch_fail(2); }
            for (size_t i = 0; i < config[4]; ++i) {
                if ((unsigned char)imported[i] < 32 || imported[i] == 127) {
                    errno = EINVAL; launch_fail(2);
                }
            }
            snprintf(agent_env, sizeof(agent_env), "SSH_AUTH_SOCK=%.*s", (int)config[4], imported);
            env[count++] = agent_env;
        }
        argv[0] = "/usr/bin/ssh";
        env[count] = NULL;
        int32_t ready[2] = {0, 0};
        if (write_all(6, ready, sizeof(ready))) _exit(127);
        execve("/usr/bin/ssh", argv, env);
        launch_fail(8);
    } else if (config[3] == 3) {
        // This child receives only the account and startup inputs selected at manual Start.
        // Reconstruct execve's environment so unrelated helper variables never reach the shell.
        shell = getenv("SHELL");
        const char *home = getenv("HOME");
        const char *base = shell ? strrchr(shell, '/') : NULL;
        if (!shell || shell[0] != '/' || !base || !base[1] || !home || home[0] != '/' ||
            snprintf(login_name, sizeof(login_name), "-%s", base + 1) >= (int)sizeof(login_name)) {
            errno = EINVAL; launch_fail(2);
        }
        const char *keys[] = {"HOME", "SHELL", "USER", "LOGNAME", "SSH_AUTH_SOCK"};
        for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); ++i) {
            const char *value = getenv(keys[i]);
            if (value && asprintf(&env[count++], "%s=%s", keys[i], value) < 0) launch_fail(2);
        }
    } else {
        env[count++] = home_env;
        env[count++] = zdot_env;
    }
    size_t offset = 0;
    int imported_count = 0;
    while (offset < config[4]) {
        char *entry = imported + offset;
        size_t length = strnlen(entry, config[4] - offset);
        char *equals = memchr(entry, '=', length);
        if (length == config[4] - offset || imported_count >= 16 || !equals ||
            equals - entry <= 15 || equals - entry > 64 ||
            strncmp(entry, "FUSION_PROFILE_", 15)) { errno = EINVAL; launch_fail(2); }
        for (char *p = entry; p < equals; ++p) {
            if (!((*p >= 'A' && *p <= 'Z') || (*p >= '0' && *p <= '9') || *p == '_')) {
                errno = EINVAL; launch_fail(2);
            }
        }
        for (char *p = equals + 1; p < entry + length; ++p) {
            if ((unsigned char)*p < 32 || *p == 127) { errno = EINVAL; launch_fail(2); }
        }
        env[count++] = entry; ++imported_count; offset += length + 1;
    }
    env[count] = NULL;
    char *zsh[] = {"/bin/zsh", "-f", "-i", NULL};
    char *bash[] = {"/bin/bash", "--noprofile", "--norc", "-i", NULL};
    // A controlling PTY makes the login shell interactive. A leading dash in
    // argv[0] is the login convention across zsh, bash, fish and the BSD shells.
    char *login[] = {login_name, NULL};
    char **args = config[3] == 3 ? login : (config[3] == 2 ? bash : zsh);
    int32_t ready[2] = {0, 0};
    if (write_all(6, ready, sizeof(ready))) _exit(127);
    execve(shell, args, env);
    launch_fail(8);
    return 127;
}

static int spawn_terminal(const char *helper, int cwd, int home,
                          uint32_t columns, uint32_t rows, uint32_t launch_type,
                          const uint8_t *payload, uint32_t payload_size, char *const user_environment[],
                          char *const ssh_argv[], struct fusion_terminal_launch *result) {
    if (!helper || !result || columns < 1 || columns > 1000 || rows < 1 || rows > 1000 ||
        launch_type < 1 || launch_type > 4 || (launch_type == 3 && !user_environment) ||
        (launch_type == 4 && (!ssh_argv || !ssh_argv[1])) || payload_size > 2048 ||
        (!payload && payload_size)) return EINVAL;
    result->pid = -1; result->master_fd = -1; result->report_fd = -1;
    int master = -1, slave = -1, report[2] = {-1,-1}, config[2] = {-1,-1};
    int held[5] = {-1,-1,-1,-1,-1}, error = 0;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attrs;
    int have_actions = 0, have_attrs = 0;
    if (openpty(&master, &slave, NULL, NULL, NULL) || pipe(report) || pipe(config)) { error = errno; goto done; }
    if (fcntl(master, F_SETFD, FD_CLOEXEC) || fcntl(report[0], F_SETFD, FD_CLOEXEC) ||
        fcntl(master, F_SETFL, O_NONBLOCK) || fcntl(report[0], F_SETFL, O_NONBLOCK)) { error = errno; goto done; }
    uint32_t wire[5] = {2, columns, rows, launch_type, payload_size};
    if (write_all(config[1], wire, sizeof(wire)) || write_all(config[1], payload, payload_size)) { error = errno; goto done; }
    close(config[1]); config[1] = -1;
    int sources[5] = {slave, cwd, home, report[1], config[0]};
    for (int i = 0; i < 5; ++i) {
        held[i] = fcntl(sources[i], F_DUPFD_CLOEXEC, 20);
        if (held[i] < 0) { error = errno; goto done; }
    }
    if ((error = posix_spawn_file_actions_init(&actions))) goto done;
    have_actions = 1;
    if ((error = posix_spawnattr_init(&attrs))) goto done;
    have_attrs = 1;
    if ((error = posix_spawnattr_setflags(&attrs, POSIX_SPAWN_CLOEXEC_DEFAULT))) goto done;
    for (int fd = 0; fd < 3; ++fd) {
        if ((error = posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_RDWR, 0))) goto done;
    }
    for (int i = 0; i < 5; ++i) {
        if ((error = posix_spawn_file_actions_adddup2(&actions, held[i], i + 3))) goto done;
    }
    char *args[] = {(char *)helper, NULL};
    char *env[] = {"PATH=/usr/bin:/bin", NULL};
    pid_t child = -1;
    error = posix_spawn(&child, helper, &actions, &attrs, ssh_argv ? ssh_argv : args,
                        launch_type == 3 ? user_environment : env);
    if (!error) {
        result->pid = child; result->master_fd = master; result->report_fd = report[0];
        master = -1; report[0] = -1;
    }
done:
    if (have_attrs) posix_spawnattr_destroy(&attrs);
    if (have_actions) posix_spawn_file_actions_destroy(&actions);
    for (int i = 0; i < 5; ++i) if (held[i] >= 0) close(held[i]);
    if (master >= 0) close(master);
    if (slave >= 0) close(slave);
    for (int i = 0; i < 2; ++i) {
        if (report[i] >= 0) close(report[i]);
        if (config[i] >= 0) close(config[i]);
    }
    return error;
}
int fusion_terminal_spawn(const char *helper, int cwd, int home,
                          uint32_t columns, uint32_t rows, uint32_t shell,
                          const uint8_t *environment, uint32_t environment_size,
                          char *const user_environment[], struct fusion_terminal_launch *result) {
    return spawn_terminal(helper, cwd, home, columns, rows, shell, environment, environment_size,
                          user_environment, NULL, result);
}
int fusion_terminal_spawn_ssh(const char *helper, int home, uint32_t columns, uint32_t rows,
                              const uint8_t *agent_socket, uint32_t agent_socket_size,
                              char *const argv[], struct fusion_terminal_launch *result) {
    return spawn_terminal(helper, home, home, columns, rows, 4, agent_socket, agent_socket_size,
                          NULL, argv, result);
}
int fusion_terminal_resize(int master, uint32_t columns, uint32_t rows) {
    if (columns < 1 || columns > 1000 || rows < 1 || rows > 1000) { errno = EINVAL; return -1; }
    struct winsize size = {.ws_row=(unsigned short)rows, .ws_col=(unsigned short)columns};
    return ioctl(master, TIOCSWINSZ, &size);
}
int fusion_terminal_observe(pid_t pid) {
    siginfo_t info = {0};
    if (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT)) return -errno;
    return info.si_pid == pid ? 1 : 0;
}
static int scan_terminal_members(pid_t sid, fusion_terminal_name_receiver receive, void *context) {
    int needed = proc_listpids(PROC_UID_ONLY, getuid(), NULL, 0);
    if (needed <= 0 || needed > 4*1024*1024) return -1;
    int capacity = needed + 1024 * (int)sizeof(pid_t);
    pid_t *pids = calloc(1, (size_t)capacity);
    if (!pids) return -1;
    int used = proc_listpids(PROC_UID_ONLY, getuid(), pids, capacity), live = 0;
    if (used <= 0 || used >= capacity) { free(pids); return -1; }
    for (int i = 0; i < used / (int)sizeof(pid_t); ++i) {
        pid_t pid = pids[i];
        if (pid <= 0 || (pid == sid && !receive)) continue;
        pid_t observed_sid = getsid(pid);
        if (observed_sid < 0) {
            if (errno == ESRCH) continue;
            free(pids); return -1;
        }
        if (observed_sid != sid) continue;
        struct proc_bsdinfo info;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) { free(pids); return -1; }
        if (info.pbi_status == SZOMB) continue;
        ++live;
        if (receive) {
            // Recheck the exact retained session after the name observation.
            // Never use the result as a process handle or to target a signal.
            if (info.pbi_pid != (uint32_t)pid || getsid(pid) != sid) continue;
            const char *name = info.pbi_name;
            if (!name[0] || !memchr(name, 0, sizeof(info.pbi_name))) name = NULL;
            receive(context, name);
        }
    }
    free(pids); return live;
}
int fusion_terminal_members(pid_t sid) {
    return scan_terminal_members(sid, NULL, NULL);
}
int fusion_terminal_member_names(pid_t sid, fusion_terminal_name_receiver receive, void *context) {
    if (!receive) return -1;
    return scan_terminal_members(sid, receive, context);
}
int fusion_terminal_default_shell(void) {
    struct passwd record, *found = NULL;
    char buffer[16384];
    if (getpwuid_r(getuid(), &record, buffer, sizeof(buffer), &found) == 0 && found &&
        found->pw_shell && strcmp(found->pw_shell, "/bin/bash") == 0) return 2;
    return 1;
}
int fusion_terminal_is_shell(pid_t pid, const char *expected) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, path, sizeof(path)) <= 0) return -1;
    return expected && strcmp(path, expected) == 0;
}
