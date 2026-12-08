package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

type ptyAccount struct{ name, home, shell string }

var errPTYAccountMissing = errors.New("effective UID missing from local passwd")

// Static builds use local passwd entries, with SSH environment fallback for NSS-only accounts.
func ptyLookupAccount(passwd io.Reader, uid int) (ptyAccount, error) {
	scanner := bufio.NewScanner(io.LimitReader(passwd, 4*1024*1024))
	for scanner.Scan() {
		fields := strings.Split(scanner.Text(), ":")
		if len(fields) != 7 {
			continue
		}
		id, err := strconv.ParseUint(fields[2], 10, 32)
		if err == nil && id == uint64(uid) {
			if fields[0] == "" || !filepath.IsAbs(fields[5]) {
				return ptyAccount{}, fmt.Errorf("invalid local passwd account")
			}
			return ptyAccount{fields[0], fields[5], fields[6]}, nil
		}
	}
	if err := scanner.Err(); err != nil {
		return ptyAccount{}, err
	}
	return ptyAccount{}, errPTYAccountMissing
}

func ptySelectShell(shell, shellsPath string, requireListed bool) string {
	if !filepath.IsAbs(shell) {
		return "/bin/sh"
	}
	info, err := os.Stat(shell)
	if err != nil || !info.Mode().IsRegular() || unix.Access(shell, unix.X_OK) != nil {
		return "/bin/sh"
	}
	shells, err := os.Open(shellsPath)
	if os.IsNotExist(err) && !requireListed {
		return shell
	}
	if err != nil {
		return "/bin/sh"
	}
	defer shells.Close()
	scanner := bufio.NewScanner(io.LimitReader(shells, 1024*1024))
	for scanner.Scan() {
		if strings.TrimSpace(scanner.Text()) == shell {
			return shell
		}
	}
	return "/bin/sh"
}

func ptyLoginCommand() (*exec.Cmd, error) {
	passwd, err := os.Open("/etc/passwd")
	if os.IsNotExist(err) {
		return ptyLoginCommandFrom(strings.NewReader(""), os.Geteuid(), "/etc/shells")
	}
	if err != nil {
		return nil, err
	}
	defer passwd.Close()
	return ptyLoginCommandFrom(passwd, os.Geteuid(), "/etc/shells")
}

func ptyLoginCommandFrom(passwd io.Reader, uid int, shellsPath string) (*exec.Cmd, error) {
	account, err := ptyLookupAccount(passwd, uid)
	fallback := errors.Is(err, errPTYAccountMissing)
	logname := account.name
	if fallback {
		account = ptyAccount{os.Getenv("USER"), os.Getenv("HOME"), os.Getenv("SHELL")}
		logname = os.Getenv("LOGNAME")
		if !filepath.IsAbs(account.home) || account.name == "" || logname == "" || strings.ContainsAny(account.home+account.name+logname, "\x00\r\n") {
			return nil, fmt.Errorf("invalid SSH account environment")
		}
	} else if err != nil {
		return nil, err
	}
	shell := ptySelectShell(account.shell, shellsPath, fallback)
	cmd := exec.Command(shell, "-i")
	cmd.Args[0] = "-" + filepath.Base(shell)
	cmd.Dir = account.home
	cmd.Env = []string{"HOME=" + account.home, "USER=" + account.name, "LOGNAME=" + logname, "SHELL=" + shell, "TERM=xterm-256color"}
	for _, entry := range os.Environ() {
		name, _, found := strings.Cut(entry, "=")
		if found && (name == "PATH" || name == "LANG" || strings.HasPrefix(name, "LC_")) {
			cmd.Env = append(cmd.Env, entry)
		}
	}
	return cmd, nil
}

type ptyProcessIdentity struct {
	sid   int
	start string
	uid   [4]uint32
	state string
}

func ptyProcess(pid int) (ptyProcessIdentity, error) {
	var identity ptyProcessIdentity
	read := func(name string) ([]byte, error) {
		file, err := os.Open(fmt.Sprintf("/proc/%d/%s", pid, name))
		if err != nil {
			return nil, err
		}
		defer file.Close()
		return io.ReadAll(io.LimitReader(file, 16*1024))
	}
	stat, err := read("stat")
	if err != nil {
		return identity, err
	}
	// The comm field can contain spaces and parentheses.
	end := strings.LastIndexByte(string(stat), ')')
	if end < 0 {
		return identity, fmt.Errorf("invalid proc stat")
	}
	fields := strings.Fields(string(stat[end+1:]))
	if len(fields) < 20 {
		return identity, fmt.Errorf("short proc stat")
	}
	identity.sid, err = strconv.Atoi(fields[3])
	if err != nil {
		return identity, err
	}
	identity.state, identity.start = fields[0], fields[19]
	status, err := read("status")
	if err != nil {
		return identity, err
	}
	for _, line := range strings.Split(string(status), "\n") {
		if !strings.HasPrefix(line, "Uid:") {
			continue
		}
		ids := strings.Fields(strings.TrimPrefix(line, "Uid:"))
		if len(ids) != 4 {
			break
		}
		for i, id := range ids {
			value, e := strconv.ParseUint(id, 10, 32)
			if e != nil {
				return identity, e
			}
			identity.uid[i] = uint32(value)
		}
		return identity, nil
	}
	return identity, fmt.Errorf("missing proc UID")
}

func (p ptyProcessIdentity) owned(sid, uid int) bool {
	if p.sid != sid {
		return false
	}
	if uid == 0 {
		return true
	}
	for _, id := range p.uid {
		if id != uint32(uid) {
			return false
		}
	}
	return true
}

// The caller keeps the session leader unreaped, so its numeric SID cannot be reused.
func ptySignalSession(sid, uid int, signal unix.Signal) (int, error) {
	proc, err := os.Open("/proc")
	if err != nil {
		return 0, err
	}
	defer proc.Close()
	live := 0
	// Linux pid_max is at most 2^22; stream names instead of allocating a process table.
	for scanned := 0; scanned < 1<<23; {
		names, readErr := proc.Readdirnames(128)
		scanned += len(names)
		for _, name := range names {
			pid, e := strconv.Atoi(name)
			if e != nil || pid <= 0 {
				continue
			}
			before, e := ptyProcess(pid)
			if e != nil || !before.owned(sid, uid) || before.state == "Z" || before.state == "X" {
				continue
			}
			fd, e := unix.PidfdOpen(pid, 0)
			if e == unix.ESRCH {
				continue
			}
			if e != nil {
				return live, e
			}
			// Revalidate after pinning: an exited/reused candidate must never redirect a signal.
			after, e := ptyProcess(pid)
			if e == nil && after.owned(sid, uid) && before.start == after.start && before.uid == after.uid && after.state != "Z" && after.state != "X" {
				e = unix.PidfdSendSignal(fd, signal, nil, 0)
				if e == nil {
					live++
				}
			}
			unix.Close(fd)
			if e != nil && !os.IsNotExist(e) && e != unix.ESRCH {
				return live, e
			}
		}
		if readErr == io.EOF {
			return live, nil
		}
		if readErr != nil {
			return live, readErr
		}
	}
	return live, fmt.Errorf("proc scan exceeded Linux PID bound")
}

func ptyTerminateSession(sid int) {
	if _, err := ptySignalSession(sid, os.Geteuid(), unix.SIGHUP); err != nil {
		fmt.Fprintln(os.Stderr, "PTY session hangup:", err)
	}
	time.Sleep(2 * time.Second)
	for {
		live, err := ptySignalSession(sid, os.Geteuid(), unix.SIGKILL)
		if err == nil && live == 0 {
			return
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, "PTY session cleanup:", err)
			time.Sleep(time.Second)
		} else {
			time.Sleep(20 * time.Millisecond)
		}
	}
}
