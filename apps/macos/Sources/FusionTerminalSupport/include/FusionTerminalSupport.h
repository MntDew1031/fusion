#ifndef FUSION_TERMINAL_SUPPORT_H
#define FUSION_TERMINAL_SUPPORT_H
#include <stdint.h>
#include <sys/types.h>

struct fusion_terminal_launch {
    pid_t pid;
    int master_fd;
    int report_fd;
};
// Caller retains cwd/home; returns owned master/report and original unreaped PID.
// All failures occur before a child is launched. Returns errno value, or zero.
int fusion_terminal_spawn(const char *helper, int cwd, int home,
                          uint32_t columns, uint32_t rows, uint32_t shell,
                          const uint8_t *environment, uint32_t environment_size,
                          char *const user_environment[], struct fusion_terminal_launch *result);
// SSH uses private HOME as cwd, a closed environment, and the fixed system
// executable. The caller supplies the helper argv including its argv[0].
int fusion_terminal_spawn_ssh(const char *helper, int home, uint32_t columns, uint32_t rows,
                              const uint8_t *agent_socket, uint32_t agent_socket_size,
                              char *const argv[], struct fusion_terminal_launch *result);
int fusion_terminal_bootstrap_main(int argc, char *argv[]);
// 0=live original child, 1=exited but NOT reaped, negative=errno/unknown.
int fusion_terminal_observe(pid_t pid);
// Same-session live members excluding retained original shell; -1=unknown.
// Observation only: this is not atomic descendant containment.
int fusion_terminal_members(pid_t pid);
// Report same-session kernel executable names only; null means unavailable.
// This observation grants no additional signalling or cleanup authority.
typedef void (*fusion_terminal_name_receiver)(void *context, const char *name);
int fusion_terminal_member_names(pid_t pid, fusion_terminal_name_receiver receive, void *context);
// System account login shell, with a safe zsh fallback: 1=zsh, 2=bash.
int fusion_terminal_default_shell(void);
// Exact expected executable observation while PID is retained.
int fusion_terminal_is_shell(pid_t pid, const char *expected);
int fusion_terminal_resize(int master, uint32_t columns, uint32_t rows);
// Read the terminal's configured interrupt byte; no direct PID/PGID signalling.
int fusion_terminal_interrupt_character(int master, uint8_t *character);
#endif
