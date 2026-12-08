"""Exercise the signed helper's five-descriptor protocol with synthetic account data only."""

import fcntl
import os
import pathlib
import pty
import select
import struct
import subprocess
import sys
import tempfile
import time


def check(helper, mode, root, reviewed_policy):
    personal = mode == "user"
    private = root / "private"
    home = root / "synthetic-home"
    private.mkdir(mode=0o700)
    home.mkdir(mode=0o700)
    (home / ".zprofile").write_text("export FIXTURE_LOGIN=yes\nexport PATH=/fixture/bin:$PATH\n")
    (home / ".zshrc").write_text("unset HISTFILE\nexport FIXTURE_INTERACTIVE=yes\n")
    master, slave = pty.openpty()
    device = os.ttyname(slave)
    cwd = os.open(root, os.O_RDONLY)
    private_fd = os.open(private, os.O_RDONLY)
    report, writer = os.pipe()
    config, sender = os.pipe()
    shell_id = 3 if personal else 1
    os.write(sender, struct.pack("=5I", 2, 80, 24, shell_id, 0))
    os.close(sender)
    environment = {
        "HOME": str(home), "SHELL": "/bin/zsh", "USER": "fixture", "LOGNAME": "fixture",
        "PATH": "fixture-workspace-bin:/usr/bin:/bin", "SSH_AUTH_SOCK": "/fixture/socket",
        "ZDOTDIR": "fixture-ambient-startup", "XDG_CONFIG_HOME": "fixture-ambient-config",
        "UNRELATED_PRIVATE_VAR": "must not pass",
    }
    sources = [slave, cwd, private_fd, writer, config]
    held = [fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 20) for fd in sources]
    actions = [(os.POSIX_SPAWN_DUP2, fd, i + 3) for i, fd in enumerate(held)]
    pid = os.posix_spawn(helper, [helper], environment, file_actions=actions)
    for fd in sources + held:
        os.close(fd)
    try:
        if not select.select([report], [], [], 5)[0]:
            return 10
        record = os.read(report, 8)
        if len(record) != 8:
            return 11
        stage, _ = struct.unpack("=2i", record)
        if stage != 0:
            return 20 + stage
        # The ready record precedes exec. Wait for the shell's first prompt so
        # interactive startup cannot flush typeahead from the PTY.
        if not select.select([master], [], [], 5)[0] or not os.read(master, 65536):
            return 40
        if personal and reviewed_policy:
            # Even knowing the exact device of a live personal PTY gives a reviewed
            # command no read or write handle. No bytes are read from or typed into it.
            scratch = root / "agent-scratch"
            scratch.mkdir(mode=0o700)
            probe = subprocess.run(
                ["/usr/bin/sandbox-exec", "-p", reviewed_policy, "-D", "WORKSPACE=" + str(root),
                 "-D", "SCRATCH=" + str(scratch), "/bin/sh", "-c",
                 'test -c "$1" && test -d "$HOME" && test -z "${SSH_AUTH_SOCK+x}" || exit 1; '
                 'if (: < "$1") || (: > "$1"); then exit 1; fi; exit 0', "fixture", device],
                env={"HOME": str(scratch), "PATH": "/usr/bin:/bin"}, stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5, check=False)
            if probe.returncode:
                return 45
        # The shell writes one boolean result under the disposable working directory.
        # Never print or collect the terminal stream or any environment contents.
        if personal:
            condition = ('[[ -o login && -o interactive && $HOME == $PWD/synthetic-home '
                         '&& $SSH_AUTH_SOCK == /fixture/socket && :$PATH: == *:/fixture/bin:* '
                         '&& $FIXTURE_LOGIN == yes && $FIXTURE_INTERACTIVE == yes '
                         '&& :$PATH: != *:fixture-workspace-bin:* '
                         '&& -z ${ZDOTDIR+x} && -z ${XDG_CONFIG_HOME+x} '
                         '&& -z ${UNRELATED_PRIVATE_VAR+x} ]]')
        else:
            condition = ('[[ ! -o login && -o interactive && $HOME == $PWD/private && $ZDOTDIR == $HOME '
                         '&& -z ${SSH_AUTH_SOCK+x} && -z ${FIXTURE_LOGIN+x} '
                         '&& -z ${FIXTURE_INTERACTIVE+x} && -z ${UNRELATED_PRIVATE_VAR+x} ]]')
        os.write(master, f"unset HISTFILE\nif {condition}; then print yes > result; else print no > result; fi\nexit\n".encode())
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            child, _ = os.waitpid(pid, os.WNOHANG)
            if child:
                pid = None
                result = root / "result"
                if not result.exists():
                    return 41
                return 0 if result.read_text().strip() == "yes" else 42
            if select.select([master], [], [], 0.01)[0]:
                try:
                    os.read(master, 65536)
                except OSError:
                    pass
        return 43
    finally:
        os.close(master)
        os.close(report)
        if pid is not None:
            # This fixture owns this unreaped direct child.
            os.kill(pid, 9)
            os.waitpid(pid, 0)


if __name__ == "__main__":
    try:
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            status = check(sys.argv[1], sys.argv[2], pathlib.Path(directory), sys.argv[3] if len(sys.argv) > 3 else None)
    except Exception as error:
        print(type(error).__name__, file=sys.stderr)
        status = 44
    sys.exit(status)
