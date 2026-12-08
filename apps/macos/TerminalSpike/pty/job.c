// Disposable foreground job and deliberate cleanup counterexample. No network.
#include <sys/ioctl.h>
#include <sys/types.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
static volatile sig_atomic_t resized = 0, continued = 0;
static void winch(int sig) { (void)sig; resized = 1; }
static void resume(int sig) { (void)sig; continued = 1; }
int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc == 2 && !strcmp(argv[1], "fds")) {
        int leaked = 0;
        // Enumerate before opening any utility files.
        for (int fd = 3; fd < getdtablesize(); ++fd) if (fcntl(fd, F_GETFD) >= 0) ++leaked;
        printf("FDS=%d TTY=%d%d%d\n", leaked, isatty(0), isatty(1), isatty(2));
        return leaked != 0;
    }
    if (argc == 3 && !strcmp(argv[1], "resistant")) {
        signal(SIGHUP, SIG_IGN); signal(SIGTERM, SIG_IGN);
        printf("RESISTANT_READY=%d SID=%d\n", getpid(), getsid(0));
        while (access(argv[2], F_OK)) usleep(10000);
        return 0;
    }
    struct sigaction action = {0};
    sigemptyset(&action.sa_mask); action.sa_handler = winch; sigaction(SIGWINCH, &action, NULL);
    action.sa_handler = resume; sigaction(SIGCONT, &action, NULL);
    printf("JOB_READY=%d TTY=%d\n", getpid(), isatty(0));
    for (;;) {
        if (continued) { printf("JOB_CONTINUED\n"); continued = 0; }
        if (resized) {
            struct winsize w = {0}; ioctl(0, TIOCGWINSZ, &w);
            printf("WINCH=%dx%d\n", w.ws_col, w.ws_row); resized = 0;
        }
        usleep(10000);
    }
}
