package main

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestPTYLoginShellFromPasswd(t *testing.T) {
	if os.Getenv("FUSION_PTY_LOGIN_FIXTURE") != "1" {
		t.Skip("requires disposable passwd/profile fixture")
	}
	home := t.TempDir()
	c := ptyTestStart(t, home, "pty-start")
	secret := strings.Repeat("7", 64)
	c.send(t, 1, ptyRequest{Secret: secret, Rows: 24, Cols: 80})
	ready, code := c.read(t)
	if code != ok {
		t.Fatal("start failed")
	}
	t.Cleanup(func() {
		closeClient := ptyTestStart(t, home, "pty-close", ready.ID)
		closeClient.send(t, 1, ptyRequest{Secret: secret})
		closeClient.read(t)
	})
	c.send(t, 2, ptyRequest{Data: []byte("printf '\\nLOGIN_CHECK:%s:%s:%s:%s:%s:%s:%s\\n' \"$0\" \"$SHELL\" \"$HOME\" \"$USER\" \"$LOGNAME\" \"$FUSION_PROFILE_MARKER\" \"$-\"\n")})
	var output []byte
	for !bytes.Contains(output, []byte("\r\nLOGIN_CHECK:")) {
		e, _ := c.read(t)
		output = append(output, e.Data...)
	}
	if !bytes.Contains(output, []byte("LOGIN_CHECK:-bash:/bin/bash:/root:root:root:fixture-profile:")) {
		t.Fatalf("account login/profile missing: %q", output)
	}
}

func TestPTYBackgroundJobCleanup(t *testing.T) {
	for _, expiry := range []bool{false, true} {
		t.Run(fmt.Sprintf("expiry=%v", expiry), func(t *testing.T) {
			shell := exec.Command("/bin/bash", "-c", "set -m; trap '' HUP; sleep 300 & echo $!; wait")
			shell.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
			out, err := shell.StdoutPipe()
			if err != nil {
				t.Fatal(err)
			}
			if err = shell.Start(); err != nil {
				t.Fatal(err)
			}
			var job int
			if _, err = fmt.Fscanln(out, &job); err != nil {
				t.Fatal(err)
			}
			jobFD, err := unix.PidfdOpen(job, 0)
			if err != nil {
				t.Fatal(err)
			}
			defer unix.Close(jobFD)
			defer func() { unix.PidfdSendSignal(jobFD, unix.SIGKILL, nil, 0); shell.Process.Kill(); shell.Wait() }()
			pgid, err := unix.Getpgid(job)
			if err != nil || pgid == shell.Process.Pid {
				t.Fatalf("no independent job group: %d %v", pgid, err)
			}
			sid, err := unix.Getsid(job)
			if err != nil || sid != shell.Process.Pid {
				t.Fatalf("wrong fixture session: %d %v", sid, err)
			}
			h := &ptyHolder{shell: shell, detached: time.Now().Add(-ptyExpiry)}
			if expiry {
				if !h.expire(time.Now()) {
					t.Fatal("did not expire")
				}
			} else {
				h.stop()
			}
			deadline := time.Now().Add(4 * time.Second)
			for time.Now().Before(deadline) {
				fds := []unix.PollFd{{Fd: int32(jobFD), Events: unix.POLLIN}}
				unix.Poll(fds, 50)
				if fds[0].Revents&unix.POLLIN != 0 {
					<-h.cleanupDone
					return
				}
			}
			stat, _ := os.ReadFile("/proc/" + strconv.Itoa(job) + "/stat")
			t.Fatalf("background job survived cleanup: %s", stat)
		})
	}
}

func TestPTYShellValidationAndAccount(t *testing.T) {
	account, err := ptyLookupAccount(strings.NewReader("bad\nwrong:x:23:23::/wrong:/bin/sh\nfixture:x:42:42::/home/fixture:/bin/bash\n"), 42)
	if err != nil || account != (ptyAccount{"fixture", "/home/fixture", "/bin/bash"}) {
		t.Fatalf("passwd lookup: %+v %v", account, err)
	}
	if _, err = ptyLookupAccount(strings.NewReader("fixture:x:43:43::relative:/bin/bash\n"), 43); err == nil {
		t.Fatal("relative home accepted")
	}
	shells := filepath.Join(t.TempDir(), "shells")
	if err = os.WriteFile(shells, []byte("# fixture\n/bin/sh\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := ptySelectShell("/bin/bash", shells, false); got != "/bin/sh" {
		t.Fatalf("unlisted shell accepted: %s", got)
	}
	if err = os.WriteFile(shells, []byte("/bin/bash\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := ptySelectShell("/bin/bash", shells, false); got != "/bin/bash" {
		t.Fatal("listed shell rejected")
	}
	for _, shell := range []string{"relative", "/missing", t.TempDir()} {
		if got := ptySelectShell(shell, shells, false); got != "/bin/sh" {
			t.Fatalf("invalid shell accepted: %s", got)
		}
	}
	nonExecutable := filepath.Join(t.TempDir(), "shell")
	os.WriteFile(nonExecutable, []byte("fixture"), 0600)
	if got := ptySelectShell(nonExecutable, shells+"-absent", false); got != "/bin/sh" {
		t.Fatal("non-executable accepted")
	}
	if got := ptySelectShell("/bin/bash", shells+"-absent", false); got != "/bin/bash" {
		t.Fatal("missing shells file rejected valid shell")
	}
}

func TestPTYLoginEnvironmentAllowlist(t *testing.T) {
	t.Setenv("PATH", "/fixture/bin:/usr/bin:/bin")
	t.Setenv("LANG", "C.UTF-8")
	t.Setenv("LC_CTYPE", "C.UTF-8")
	t.Setenv("BASH_ENV", "/untrusted")
	t.Setenv("ENV", "/untrusted")
	t.Setenv("HOME", "/untrusted")
	t.Setenv("USER", "untrusted")
	cmd, err := ptyLoginCommand()
	if err != nil {
		t.Fatal(err)
	}
	vars := map[string]string{}
	for _, entry := range cmd.Env {
		key, value, _ := strings.Cut(entry, "=")
		vars[key] = value
	}
	if vars["PATH"] != "/fixture/bin:/usr/bin:/bin" || vars["LANG"] != "C.UTF-8" || vars["LC_CTYPE"] != "C.UTF-8" || vars["TERM"] != "xterm-256color" {
		t.Fatalf("trusted inherited environment missing: %v", vars)
	}
	if _, found := vars["ENV"]; found {
		t.Fatal("ENV leaked")
	}
	if _, found := vars["BASH_ENV"]; found {
		t.Fatal("BASH_ENV leaked")
	}
	if vars["HOME"] == "/untrusted" || vars["USER"] == "untrusted" || cmd.Dir != vars["HOME"] {
		t.Fatal("client account override accepted")
	}
	if !strings.HasPrefix(cmd.Args[0], "-") || !reflect.DeepEqual(cmd.Args[1:], []string{"-i"}) {
		t.Fatalf("not an interactive login shell: %v", cmd.Args)
	}
}

func TestPTYExplicitSweepFixture(t *testing.T) {
	switch os.Getenv("FUSION_PTY_SWEEP_FIXTURE") {
	case "foreign":
		if os.Getuid() != 1000 || os.Geteuid() != 0 {
			t.Fatal("setuid-root fixture did not gain effective root")
		}
		if err := syscall.Setgroups(nil); err != nil {
			t.Fatal(err)
		}
		if err := syscall.Setgid(65534); err != nil {
			t.Fatal(err)
		}
		if err := syscall.Setuid(65534); err != nil {
			t.Fatal(err)
		}
		if err := syscall.Exec("/bin/sleep", []string{"sleep", "300"}, os.Environ()); err != nil {
			t.Fatal(err)
		}
	case "leader":
		child := exec.Command(os.Getenv("FUSION_PTY_SETUID_BINARY"), "-test.run=^TestPTYExplicitSweepFixture$")
		child.Env = append(os.Environ(), "FUSION_PTY_SWEEP_FIXTURE=foreign")
		child.Stdout = os.Stderr
		child.Stderr = os.Stderr
		if err := child.Start(); err != nil {
			t.Fatal(err)
		}
		fmt.Println(child.Process.Pid)
		time.Sleep(300 * time.Second)
	case "sweep":
		sid, err := strconv.Atoi(os.Getenv("FUSION_PTY_SWEEP_SID"))
		if err != nil {
			t.Fatal(err)
		}
		count, err := ptySignalSession(sid, os.Geteuid(), unix.SIGCONT)
		if err != nil {
			t.Fatal(err)
		}
		fmt.Printf("SWEEP:%d\n", count)
	}
}

func TestPTYHangupGraceDrainsBeforeClose(t *testing.T) {
	home := t.TempDir()
	c := ptyTestStart(t, home, "pty-start")
	secret := strings.Repeat("8", 64)
	c.send(t, 1, ptyRequest{Secret: secret, Rows: 24, Cols: 80})
	ready, code := c.read(t)
	if code != ok {
		t.Fatal("start failed")
	}
	c.send(t, 2, ptyRequest{Data: []byte("trap 'printf \"HANGUP_%s\\n\" DRAINED' HUP; printf 'TRAP_%s\\n' READY; while :; do :; done\n")})
	var output []byte
	for !bytes.Contains(output, []byte("TRAP_READY\r\n")) {
		event, _ := c.read(t)
		output = append(output, event.Data...)
	}
	closeClient := ptyTestStart(t, home, "pty-close", ready.ID)
	started := time.Now()
	closeClient.send(t, 1, ptyRequest{Secret: secret})
	for {
		event, code := c.read(t)
		if code != ok {
			t.Fatal("stream failed")
		}
		output = append(output, event.Data...)
		if event.Type == "exit" {
			break
		}
	}
	if time.Since(started) < 2*time.Second {
		t.Fatal("exit preceded two-second hangup grace")
	}
	if !bytes.Contains(output, []byte("HANGUP_DRAINED\r\n")) {
		t.Fatalf("hangup handler output lost: %q", output)
	}
	event, code := closeClient.read(t)
	if code != ok || event.Type != "exit" {
		t.Fatal("close not settled")
	}
}

func TestPTYExplicitSweepUnprivilegedExcludesForeignUID(t *testing.T) {
	ptyCheckExplicitSweep(t, 1000)
}

func TestPTYExplicitSweepRootIncludesForeignUIDOnlyWithinSID(t *testing.T) {
	ptyCheckExplicitSweep(t, 0)
}

func ptyCheckExplicitSweep(t *testing.T, sweepUID int) {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Skip("requires disposable container root for setuid fixture")
	}
	if _, err := exec.LookPath("strace"); err != nil {
		t.Skip("requires strace in disposable container")
	}
	source, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dir, err := os.MkdirTemp("", "pty-sweep-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	if err := os.Chmod(dir, 0755); err != nil {
		t.Fatal(err)
	}
	copyBinary := func(name string, mode os.FileMode) string {
		t.Helper()
		path := filepath.Join(dir, name)
		in, err := os.Open(source)
		if err != nil {
			t.Fatal(err)
		}
		defer in.Close()
		out, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0700)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := io.Copy(out, in); err != nil {
			out.Close()
			t.Fatal(err)
		}
		if err := out.Close(); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(path, mode); err != nil {
			t.Fatal(err)
		}
		return path
	}
	binary := copyBinary("sweep.test", 0755)
	setuidBinary := copyBinary("foreign.test", 0755|os.ModeSetuid)
	leader := exec.Command(binary, "-test.run=^TestPTYExplicitSweepFixture$")
	leader.Env = append(os.Environ(), "FUSION_PTY_SWEEP_FIXTURE=leader", "FUSION_PTY_SETUID_BINARY="+setuidBinary)
	leader.Stderr = os.Stderr
	leader.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Credential: &syscall.Credential{Uid: 1000, Gid: 1000}}
	out, err := leader.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := leader.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { leader.Process.Kill(); leader.Wait() }()
	var foreignPID int
	if _, err := fmt.Fscanln(out, &foreignPID); err != nil {
		t.Fatal(err)
	}
	foreignFD, err := unix.PidfdOpen(foreignPID, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(foreignFD)
	defer unix.PidfdSendSignal(foreignFD, unix.SIGKILL, nil, 0)
	deadline := time.Now().Add(2 * time.Second)
	for {
		identity, err := ptyProcess(foreignPID)
		if err == nil && identity.sid == leader.Process.Pid && identity.uid == [4]uint32{65534, 65534, 65534, 65534} {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("setuid foreign UID fixture did not settle: %+v %v", identity, err)
		}
		time.Sleep(time.Millisecond)
	}
	unrelated := exec.Command("/bin/sleep", "300")
	unrelated.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := unrelated.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { unrelated.Process.Kill(); unrelated.Wait() }()
	trace := filepath.Join(dir, "sweep.trace")
	if err := os.WriteFile(trace, nil, 0666); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(trace, 0666); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("strace", "-e", "trace=pidfd_open,pidfd_send_signal", "-o", trace, binary, "-test.run=^TestPTYExplicitSweepFixture$")
	cmd.Env = append(os.Environ(), "FUSION_PTY_SWEEP_FIXTURE=sweep", "FUSION_PTY_SWEEP_SID="+strconv.Itoa(leader.Process.Pid))
	if sweepUID != 0 {
		cmd.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: uint32(sweepUID), Gid: uint32(sweepUID)}}
	}
	output, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("straced sweep failed: %v: %s", err, output)
	}
	wantCount := 1
	if sweepUID == 0 {
		wantCount = 2
	}
	if !bytes.Contains(output, []byte(fmt.Sprintf("SWEEP:%d\n", wantCount))) {
		t.Fatalf("unexpected sweep count: %s", output)
	}
	data, err := os.ReadFile(trace)
	if err != nil {
		t.Fatal(err)
	}
	opened := regexp.MustCompile(`pidfd_open\(([0-9]+), 0\)\s+=\s+([0-9]+)`)
	signaled := regexp.MustCompile(`pidfd_send_signal\(([0-9]+), SIGCONT, NULL, 0\)\s+=\s+0`)
	fds := map[string]int{}
	signals := map[int]int{}
	for _, line := range strings.Split(string(data), "\n") {
		if match := opened.FindStringSubmatch(line); match != nil {
			fds[match[2]], _ = strconv.Atoi(match[1])
		}
		if strings.Contains(line, "pidfd_send_signal(") {
			match := signaled.FindStringSubmatch(line)
			if match == nil || fds[match[1]] == 0 {
				t.Fatalf("unmapped or failed explicit signal: %s", line)
			}
			signals[fds[match[1]]]++
		}
	}
	if signals[leader.Process.Pid] != 1 || signals[foreignPID] != wantCount-1 || signals[unrelated.Process.Pid] != 0 || len(signals) != wantCount {
		t.Fatalf("wrong explicit sweep targets: leader=%d foreign=%d other=%d signals=%v trace=%s", leader.Process.Pid, foreignPID, unrelated.Process.Pid, signals, data)
	}
	t.Logf("sweep UID=%d: signaled same-SID UID 1000=%t, same-SID UID 65534=%t, other SID=%t", sweepUID, signals[leader.Process.Pid] == 1, signals[foreignPID] == 1, signals[unrelated.Process.Pid] == 1)
	t.Logf("explicit sweep syscalls:\n%s", data)
	if identity, err := ptyProcess(unrelated.Process.Pid); err != nil || identity.state == "Z" || identity.state == "X" {
		t.Fatalf("other session did not survive: %+v %v", identity, err)
	}
}
