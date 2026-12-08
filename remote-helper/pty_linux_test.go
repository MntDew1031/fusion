package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestPTYRingWrapPreservesAbsoluteOffsets(t *testing.T) {
	h := &ptyHolder{changed: make(chan struct{}), detached: time.Now().Add(-ptyExpiry)}
	h.append(bytes.Repeat([]byte("a"), ptyCapacity))
	h.append([]byte("end"))
	if h.end != ptyCapacity+3 || len(h.buffer) != ptyCapacity || string(h.replayLocked(ptyCapacity-2, h.end)) != "aaend" {
		t.Fatal("ring offsets")
	}
	oversized := make([]byte, 2*ptyCapacity+17)
	for index := range oversized {
		oversized[index] = byte(index % 251)
	}
	h.append(oversized)
	if h.end != uint64(3*ptyCapacity+20) {
		t.Fatal("monotonic offset lost")
	}
	if !bytes.Equal(h.replayLocked(h.end-ptyCapacity, h.end), oversized[len(oversized)-ptyCapacity:]) {
		t.Fatal("multiwrap replay changed bytes")
	}
}
func TestPTYDirectoryRejectsSymlinksAndWrongOwner(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_RUNTIME_DIR", "")
	target := t.TempDir()
	if err := os.Symlink(target, filepath.Join(home, ".fusion-pty")); err != nil {
		t.Fatal(err)
	}
	if fd, err := ptyDirectory(); err == nil {
		unix.Close(fd)
		t.Fatal("accepted symlink")
	}
	os.Remove(filepath.Join(home, ".fusion-pty"))
	os.Mkdir(filepath.Join(home, ".fusion-pty"), 0700)
	if os.Geteuid() != 0 {
		t.Skip("wrong-owner fixture requires container root")
	}
	if err := os.Chown(filepath.Join(home, ".fusion-pty"), 12345, 12345); err != nil {
		t.Fatal(err)
	}
	if fd, err := ptyDirectory(); err == nil {
		unix.Close(fd)
		t.Fatal("accepted wrong owner")
	}
}

func TestPTYReviewedRootStartAndSwappedRootRefusal(t *testing.T) {
	home := t.TempDir()
	root := filepath.Join(home, "project")
	if err := os.Mkdir(root, 0700); err != nil {
		t.Fatal(err)
	}
	if opened, err := openRoot(root); err != nil {
		t.Fatalf("fixture root %q: %v", root, err)
	} else {
		opened.close()
	}
	review := ptyTestStart(t, home, "pty-root")
	review.send(t, 1, map[string]any{"root": root})
	observed, code := review.read(t)
	if code != ok || observed.Type != "root" || observed.Root != root || observed.Dev == 0 || observed.Ino == 0 {
		t.Fatalf("root preflight: %+v %d", observed, code)
	}
	if _, err := os.Stat(filepath.Join(home, ".fusion-pty")); !os.IsNotExist(err) {
		t.Fatalf("preflight created a PTY before Run: %v", err)
	}
	info, err := os.Stat(root)
	if err != nil {
		t.Fatal(err)
	}
	stat := info.Sys().(*syscall.Stat_t)
	secret := strings.Repeat("b", 64)
	request := map[string]any{"secret": secret, "rows": 24, "cols": 80,
		"root": root, "rootDev": uint64(stat.Dev), "rootIno": stat.Ino}
	c := ptyTestStart(t, home, "pty-start")
	c.send(t, 1, request)
	ready, code := c.read(t)
	if code != ok || ready.Type != "ready" {
		t.Fatalf("reviewed start: %+v %d", ready, code)
	}
	t.Cleanup(func() {
		closeClient := ptyTestStart(t, home, "pty-close", ready.ID)
		closeClient.send(t, 1, ptyRequest{Secret: secret})
		closeClient.read(t)
	})
	c.send(t, 2, ptyRequest{Data: []byte("pwd\n")})
	var output []byte
	for !bytes.Contains(output, []byte(root+"\r\n")) {
		e, status := c.read(t)
		if status != ok {
			t.Fatal(status)
		}
		output = append(output, e.Data...)
		if len(output) > 65536 {
			t.Fatalf("reviewed root not used: %q", output)
		}
	}
	if err := os.Rename(root, root+"-old"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(root, 0700); err != nil {
		t.Fatal(err)
	}
	c.send(t, 2, ptyRequest{Data: []byte("touch D3_MARKER\n")})
	for {
		refusal, code := c.read(t)
		if code == conflict {
			if refusal.Type != "refused" {
				t.Fatalf("late swap missing reason: %+v", refusal)
			}
			break
		}
		if code != ok {
			t.Fatalf("late swap failed without reason: %+v %d", refusal, code)
		}
	}
	if _, err := os.Stat(filepath.Join(root+"-old", "D3_MARKER")); !os.IsNotExist(err) {
		t.Fatalf("payload reached detached reviewed root: %v", err)
	}
	swapped := ptyTestStart(t, home, "pty-start")
	swapped.send(t, 1, request)
	refusal, code := swapped.read(t)
	if code != conflict || refusal.Type != "refused" || !strings.Contains(refusal.Reason, "root changed") {
		t.Fatalf("swapped root accepted or reason missing: %+v %d", refusal, code)
	}
	if err := os.Remove(root); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(root+"-old", root); err != nil {
		t.Fatal(err)
	}
	linked := ptyTestStart(t, home, "pty-start")
	linked.send(t, 1, request)
	refusal, code = linked.read(t)
	if code != conflict || refusal.Type != "refused" {
		t.Fatalf("symlink root accepted: %+v %d", refusal, code)
	}
}

func TestPTYDelayedWriteRechecksRootAfterReadiness(t *testing.T) {
	root := filepath.Join(t.TempDir(), "project")
	if err := os.Mkdir(root, 0700); err != nil {
		t.Fatal(err)
	}
	fd, info, err := ptyRoot(root, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	unix.Close(fd)
	dev, ino := uint64(info.Dev), info.Ino
	master, slave, err := ptyOpen(24, 80)
	if err != nil {
		t.Fatal(err)
	}
	defer master.Close()
	defer slave.Close()
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: fmt.Sprintf("@fusion-pty-delay-%d", os.Getpid()), Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	client, err := net.DialUnix("unix", nil, listener.Addr().(*net.UnixAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	server, err := listener.AcceptUnix()
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	ready := make(chan struct{})
	release := make(chan struct{})
	done := make(chan error, 1)
	go func() {
		done <- ptyInput(master, server, []byte("touch D3_DELAY_MARKER\n"), make(chan struct{}), func() error {
			close(ready)
			<-release
			fd, _, err := ptyRoot(root, &dev, &ino)
			if err == nil {
				unix.Close(fd)
			}
			return err
		})
	}()
	select {
	case <-ready:
	case <-time.After(3 * time.Second):
		t.Fatal("PTY did not reach write readiness")
	}
	if err := os.Rename(root, root+"-old"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(root, 0700); err != nil {
		t.Fatal(err)
	}
	close(release)
	select {
	case err := <-done:
		if !errors.Is(err, errPTYRootChanged) {
			t.Fatalf("late root swap was not refused: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("delayed input did not settle")
	}
	fds := []unix.PollFd{{Fd: int32(slave.Fd()), Events: unix.POLLIN}}
	if _, err := unix.Poll(fds, 0); err != nil || fds[0].Revents&unix.POLLIN != 0 {
		t.Fatalf("payload reached PTY after root swap: %v %+v", err, fds)
	}
}

type ptyTestClient struct {
	cmd *exec.Cmd
	in  io.WriteCloser
	out io.ReadCloser
	seq uint32
}

func ptyTestStart(t *testing.T, home string, args ...string) *ptyTestClient {
	t.Helper()
	binary := os.Getenv("FUSION_PTY_TEST_HELPER")
	if binary == "" {
		t.Skip("set FUSION_PTY_TEST_HELPER to the built Linux helper")
	}
	cmd := exec.Command(binary, args...)
	cmd.Env = []string{"HOME=" + home, "PATH=/usr/bin:/bin"}
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stderr = os.Stderr
	if err = cmd.Start(); err != nil {
		t.Fatal(err)
	}
	c := &ptyTestClient{cmd: cmd, in: in, out: out}
	t.Cleanup(func() { in.Close(); out.Close(); cmd.Process.Kill(); cmd.Wait() })
	return c
}
func (c *ptyTestClient) send(t *testing.T, op byte, body any) {
	t.Helper()
	c.seq++
	payload, _ := json.Marshal(body)
	packet := make([]byte, 9+len(payload))
	binary.BigEndian.PutUint32(packet, uint32(5+len(payload)))
	packet[4] = op
	binary.BigEndian.PutUint32(packet[5:], c.seq)
	copy(packet[9:], payload)
	if _, err := c.in.Write(packet); err != nil {
		t.Fatal(err)
	}
}
func (c *ptyTestClient) read(t *testing.T) (ptyEvent, status) {
	t.Helper()
	type result struct {
		f   frame
		err error
	}
	ch := make(chan result, 1)
	go func() { f, e := readFrame(c.out); ch <- result{f, e} }()
	select {
	case r := <-ch:
		if r.err != nil {
			t.Fatal(r.err)
		}
		var e ptyEvent
		if err := json.Unmarshal(r.f.payload, &e); err != nil {
			t.Fatal(err)
		}
		return e, status(r.f.code)
	case <-time.After(8 * time.Second):
		c.cmd.Process.Kill()
		t.Fatal("PTY frame timeout")
	}
	return ptyEvent{}, failed
}
func TestPTYStartDetachReplayGapAuthAndClose(t *testing.T) {
	home := t.TempDir()
	secret := strings.Repeat("1", 64)
	auth := ptyRequest{Secret: secret, Rows: 24, Cols: 80}
	c := ptyTestStart(t, home, "pty-start")
	c.send(t, 1, auth)
	ready, code := c.read(t)
	if code != ok || ready.Type != "ready" || !validHex(ready.ID, 32) || ready.Offset != 0 {
		t.Fatalf("ready: %+v %d", ready, code)
	}
	id := ready.ID
	t.Cleanup(func() {
		if _, err := os.Stat(filepath.Join(home, ".fusion-pty", id+".sock")); os.IsNotExist(err) {
			return
		}
		closeClient := ptyTestStart(t, home, "pty-close", id)
		closeClient.send(t, 1, ptyRequest{Secret: secret})
		closeClient.read(t)
	})
	c.send(t, 2, ptyRequest{Data: []byte("printf 'REPLAY_MARKER\\n'\n")})
	var output []byte
	var offset uint64
	for !bytes.Contains(output, []byte("REPLAY_MARKER\r\n")) {
		e, s := c.read(t)
		if s != ok {
			t.Fatal(s)
		}
		if e.Type == "data" {
			if e.Offset != offset {
				t.Fatal("noncontiguous output")
			}
			output = append(output, e.Data...)
			offset += uint64(len(e.Data))
		}
	}
	wrong := ptyTestStart(t, home, "pty-attach", id, "0")
	wrong.send(t, 1, ptyRequest{Secret: strings.Repeat("2", 64), Rows: 24, Cols: 80})
	_, code = wrong.read(t)
	if code != denied {
		t.Fatal("wrong secret accepted")
	}
	exclusive := ptyTestStart(t, home, "pty-attach", id, "0")
	exclusive.send(t, 1, auth)
	_, code = exclusive.read(t)
	if code == ok {
		t.Fatal("concurrent attachment accepted")
	}
	future := ptyTestStart(t, home, "pty-attach", id, "18446744073709551615")
	future.send(t, 1, auth)
	_, code = future.read(t)
	if code == ok {
		t.Fatal("future offset accepted")
	}
	c.cmd.Process.Kill()
	c.cmd.Wait()
	time.Sleep(100 * time.Millisecond)
	replay := ptyTestStart(t, home, "pty-attach", id, "0")
	replay.send(t, 1, auth)
	e, code := replay.read(t)
	if code != ok || e.Type != "ready" {
		t.Fatal("reattach failed")
	}
	var replayed []byte
	var replayOffset uint64
	for len(replayed) < len(output) {
		e, code = replay.read(t)
		if code != ok || e.Type != "data" || e.Offset != replayOffset {
			t.Fatal("bad replay")
		}
		replayed = append(replayed, e.Data...)
		replayOffset += uint64(len(e.Data))
	}
	if !bytes.Equal(replayed[:len(output)], output) {
		t.Fatal("replay changed bytes")
	}
	// Suppress input echo; generate enough detached output to scroll the ring.
	replay.send(t, 2, ptyRequest{Data: []byte("stty -echo; head -c 1200000 /dev/zero; printf GAP_DONE\n")})
	var tail []byte
	for !bytes.Contains(tail, []byte("GAP_DONE")) {
		e, code = replay.read(t)
		if code != ok {
			t.Fatal(code)
		}
		if e.Type == "data" {
			tail = append(tail, e.Data...)
			if len(tail) > 100 {
				tail = tail[len(tail)-100:]
			}
		}
	}
	// The echoed command contains GAP_DONE too; read until the actual binary output finishes.
	if !bytes.Contains(tail, []byte{0}) {
		for {
			e, _ = replay.read(t)
			if e.Type == "data" && bytes.Contains(e.Data, []byte{0}) {
				break
			}
		}
		for {
			e, _ = replay.read(t)
			if e.Type == "data" && bytes.Contains(e.Data, []byte("GAP_DONE")) {
				break
			}
		}
	}
	replay.cmd.Process.Kill()
	replay.cmd.Wait()
	time.Sleep(100 * time.Millisecond)
	gap := ptyTestStart(t, home, "pty-attach", id, "0")
	gap.send(t, 1, auth)
	gap.read(t)
	e, code = gap.read(t)
	if code != ok || e.Type != "gap" || e.Offset == 0 {
		t.Fatalf("missing gap %+v", e)
	}
	list := ptyTestStart(t, home, "pty-list")
	list.send(t, 1, ptyRequest{})
	e, code = list.read(t)
	if code != ok || len(e.Sessions) != 1 || e.Sessions[0].ID != id {
		t.Fatalf("list %+v", e)
	}
	closeBad := ptyTestStart(t, home, "pty-close", id)
	closeBad.send(t, 1, ptyRequest{Secret: strings.Repeat("2", 64)})
	_, code = closeBad.read(t)
	if code != denied {
		t.Fatal("unauthenticated close")
	}
	closeGood := ptyTestStart(t, home, "pty-close", id)
	closeGood.send(t, 1, ptyRequest{Secret: secret})
	e, code = closeGood.read(t)
	if code != ok || e.Type != "exit" {
		t.Fatal("close failed")
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		_, err := os.Stat(filepath.Join(home, ".fusion-pty", id+".sock"))
		if os.IsNotExist(err) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal(fmt.Sprintf("socket remains: %v", err))
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestPTYExpiryKillsOwnedGroup(t *testing.T) {
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: filepath.Join(t.TempDir(), "holder.sock"), Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	shell := exec.Command("/bin/sh", "-c", "sleep 300")
	shell.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err = shell.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if shell.ProcessState == nil {
			unix.Kill(-shell.Process.Pid, unix.SIGKILL)
			shell.Wait()
		}
	}()
	h := &ptyHolder{shell: shell, listener: listener, detached: time.Now(), attached: 0}
	if h.expire(time.Now()) {
		t.Fatal("fresh detach expired")
	}
	h.detached = time.Now().Add(-ptyExpiry)
	h.attached = 1
	if h.expire(time.Now()) {
		t.Fatal("attached session expired")
	}
	h.attached = 0
	if !h.expire(time.Now()) {
		t.Fatal("old detached session survived")
	}
	<-h.cleanupDone
	if err = shell.Wait(); err == nil {
		t.Fatal("expiry did not terminate shell")
	}
}

func TestPTYDrainsFinalOutputBeforeExit(t *testing.T) {
	home := t.TempDir()
	c := ptyTestStart(t, home, "pty-start")
	c.send(t, 1, ptyRequest{Secret: strings.Repeat("3", 64), Rows: 24, Cols: 80})
	ready, code := c.read(t)
	if code != ok || ready.Type != "ready" {
		t.Fatal("start failed")
	}
	c.send(t, 2, ptyRequest{Data: []byte("printf 'TAIL_%s\\n' MARKER; exit\n")})
	var output []byte
	var offset uint64
	for {
		event, code := c.read(t)
		if code != ok {
			t.Fatal("stream failed")
		}
		if event.Type == "exit" {
			if event.Offset != offset {
				t.Fatal("exit cursor")
			}
			break
		}
		if event.Type == "data" {
			if event.Offset != offset {
				t.Fatal("output cursor")
			}
			output = append(output, event.Data...)
			offset += uint64(len(event.Data))
		}
	}
	if !bytes.Contains(output, []byte("TAIL_MARKER\r\n")) {
		t.Fatalf("final output lost: %q", output)
	}
}

func TestPTYAbandonedStartupCleansOwnedShell(t *testing.T) {
	binary := os.Getenv("FUSION_PTY_TEST_HELPER")
	if binary == "" {
		t.Skip("set FUSION_PTY_TEST_HELPER")
	}
	home := t.TempDir()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	readyR, readyW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer readyR.Close()
	defer readyW.Close()
	cmd := exec.Command(binary, "pty-holder")
	cmd.Env = []string{"HOME=" + home}
	cmd.ExtraFiles = []*os.File{r, readyW}
	if err = cmd.Start(); err != nil {
		t.Fatal(err)
	}
	r.Close()
	readyW.Close()
	id := strings.Repeat("a", 32)
	if err = json.NewEncoder(w).Encode(ptyBootstrap{id, ptyRequest{Secret: strings.Repeat("4", 64), Rows: 24, Cols: 80}}); err != nil {
		t.Fatal(err)
	}
	readyR.SetReadDeadline(time.Now().Add(8 * time.Second))
	var ready [1]byte
	if _, err = io.ReadFull(readyR, ready[:]); err != nil {
		t.Fatal(err)
	}
	if ready[0] != 1 {
		t.Fatal("not ready")
	}
	w.Close()
	finished := make(chan error, 1)
	go func() { finished <- cmd.Wait() }()
	select {
	case <-finished:
	case <-time.After(8 * time.Second):
		t.Fatal("abandoned startup holder did not clean up")
	}
	if _, err = os.Stat(filepath.Join(home, ".fusion-pty", id+".sock")); !os.IsNotExist(err) {
		t.Fatal("abandoned socket remains")
	}
	empty := ptyTestStart(t, home, "pty-list")
	empty.send(t, 1, ptyRequest{})
	event, code := empty.read(t)
	if code != ok || event.Type != "sessions" || event.Sessions == nil || len(event.Sessions) != 0 {
		t.Fatalf("empty list: %+v", event)
	}
}

func TestPTYBackpressurePreservesPasteAndDetachesWithoutStaleInput(t *testing.T) {
	master, slave, err := ptyOpen(24, 80)
	if err != nil {
		t.Fatal(err)
	}
	defer master.Close()
	defer slave.Close()
	slaveFD := int(slave.Fd())
	settings, err := unix.IoctlGetTermios(slaveFD, unix.TCGETS)
	if err != nil {
		t.Fatal(err)
	}
	settings.Iflag = 0
	settings.Oflag = 0
	settings.Lflag = 0
	settings.Cflag = unix.CS8 | unix.CREAD
	settings.Cc[unix.VMIN] = 1
	settings.Cc[unix.VTIME] = 0
	if err = unix.IoctlSetTermios(slaveFD, unix.TCSETS, settings); err != nil {
		t.Fatal(err)
	}
	h := &ptyHolder{master: master, changed: make(chan struct{}), done: make(chan struct{})}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: filepath.Join(t.TempDir(), "s"), Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	secret := strings.Repeat("5", 64)
	id := strings.Repeat("b", 32)
	attach := func() (*net.UnixConn, chan struct{}) {
		t.Helper()
		c, e := net.DialUnix("unix", nil, listener.Addr().(*net.UnixAddr))
		if e != nil {
			t.Fatal(e)
		}
		server, e := listener.AcceptUnix()
		if e != nil {
			t.Fatal(e)
		}
		done := make(chan struct{})
		go func() { h.serve(server, id, secret); close(done) }()
		if e = writeFrame(c, 1, ok, map[string]any{"op": "pty-attach", "offset": 0, "request": ptyRequest{Secret: secret, Rows: 24, Cols: 80}}); e != nil {
			t.Fatal(e)
		}
		c.SetReadDeadline(time.Now().Add(3 * time.Second))
		f, e := readFrame(c)
		if e != nil || f.code != byte(ok) {
			t.Fatalf("attach: %v %d", e, f.code)
		}
		return c, done
	}
	first, finished := attach()
	defer first.Close()
	writer := &ptyTestClient{in: first, seq: 1}
	if err = unix.SetNonblock(slaveFD, true); err != nil {
		t.Fatal(err)
	}
	paste := bytes.Repeat([]byte("paste123"), maxRead/8)
	writer.send(t, 2, ptyRequest{Data: paste})
	// Let the raw PTY queue fill before the consumer starts draining it.
	time.Sleep(50 * time.Millisecond)
	var pasted []byte
	pasteDeadline := time.Now().Add(2 * time.Second)
	for len(pasted) < len(paste) {
		buf := make([]byte, 1024)
		n, e := unix.Read(slaveFD, buf)
		if n > 0 {
			pasted = append(pasted, buf[:n]...)
		}
		if e != nil && e != unix.EAGAIN {
			t.Fatal(e)
		}
		if time.Now().After(pasteDeadline) {
			t.Fatalf("valid paste truncated: got %d of %d", len(pasted), len(paste))
		}
		time.Sleep(time.Millisecond)
	}
	if !bytes.Equal(pasted, paste) {
		t.Fatal("paste bytes changed")
	}
	select {
	case <-finished:
		t.Fatal("valid paste dropped attachment")
	default:
	}
	writer.send(t, 2, ptyRequest{Data: bytes.Repeat([]byte("OLD"), maxRead/3)})
	time.Sleep(50 * time.Millisecond)
	first.CloseWrite()
	select {
	case <-finished:
	case <-time.After(2 * time.Second):
		t.Fatal("backpressured input retained attachment")
	}
	if _, err = readFrame(first); err == nil {
		t.Fatal("dropped input did not detach transport")
	}
	// Discard bytes already accepted by the kernel; no former writer may refill it.
	if err = unix.IoctlSetInt(slaveFD, unix.TCFLSH, unix.TCIFLUSH); err != nil {
		t.Fatal(err)
	}
	second, secondFinished := attach()
	defer func() { second.Close(); <-secondFinished }()
	fresh := []byte("NEW_ATTACHMENT")
	(&ptyTestClient{in: second, seq: 1}).send(t, 2, ptyRequest{Data: fresh})
	if err = unix.SetNonblock(slaveFD, true); err != nil {
		t.Fatal(err)
	}
	var received []byte
	deadline := time.Now().Add(2 * time.Second)
	for len(received) < len(fresh) {
		buf := make([]byte, 32768)
		n, e := unix.Read(slaveFD, buf)
		if n > 0 {
			received = append(received, buf[:n]...)
		}
		if e != nil && e != unix.EAGAIN {
			t.Fatal(e)
		}
		if time.Now().After(deadline) {
			t.Fatal("new input stalled")
		}
		time.Sleep(time.Millisecond)
	}
	if !bytes.Equal(received, fresh) {
		t.Fatalf("stale input after reattach: %q", received)
	}
}

func TestPTYCloseAcknowledgesOnlyAfterSettlement(t *testing.T) {
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: filepath.Join(t.TempDir(), "s"), Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	client, err := net.DialUnix("unix", nil, listener.Addr().(*net.UnixAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	server, err := listener.AcceptUnix()
	if err != nil {
		t.Fatal(err)
	}
	h := &ptyHolder{closing: true, exited: make(chan struct{}), done: make(chan struct{})}
	secret := strings.Repeat("6", 64)
	finished := make(chan struct{})
	go func() { h.serve(server, strings.Repeat("c", 32), secret); close(finished) }()
	if err = writeFrame(client, 1, ok, map[string]any{"op": "pty-close", "request": ptyRequest{Secret: secret}}); err != nil {
		t.Fatal(err)
	}
	client.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
	if _, err = readFrame(client); err == nil {
		t.Fatal("ack before shell settlement")
	}
	close(h.exited)
	client.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
	if _, err = readFrame(client); err == nil {
		t.Fatal("ack before PTY drain")
	}
	close(h.done)
	client.SetReadDeadline(time.Now().Add(time.Second))
	f, err := readFrame(client)
	if err != nil || f.code != 0 {
		t.Fatalf("settled close: %v", err)
	}
	var event ptyEvent
	if json.Unmarshal(f.payload, &event) != nil || event.Type != "exit" {
		t.Fatal("wrong close event")
	}
	<-finished
}

func TestPTYListRetainsClosingSessionUntilReapAndDrain(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_RUNTIME_DIR", "")
	dir, err := ptyDirectory()
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(dir)
	id := strings.Repeat("d", 32)
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: ptySocket(dir, id), Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	shell := exec.Command("/bin/sh", "-c", "sleep 300")
	shell.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err = shell.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if shell.ProcessState == nil {
			unix.Kill(-shell.Process.Pid, unix.SIGKILL)
			shell.Wait()
		}
	}()
	h := &ptyHolder{shell: shell, listener: listener, exited: make(chan struct{}), done: make(chan struct{})}
	settled := make(chan struct{})
	go func() { h.settleListener(); close(settled) }()
	h.stop()
	listed := func() bool {
		t.Helper()
		var input, output bytes.Buffer
		// Client opcode one and status zero share the frame encoder's header format.
		input.Write(requestFrame(1, 1, `{}`))
		if err := ptyCommand([]string{"pty-list"}, &input, &output); err != nil {
			t.Fatal(err)
		}
		frame, err := readFrame(&output)
		if err != nil {
			t.Fatal(err)
		}
		var event ptyEvent
		if err = json.Unmarshal(frame.payload, &event); err != nil {
			t.Fatal(err)
		}
		for _, session := range event.Sessions {
			if session.ID == id {
				return true
			}
		}
		return false
	}
	if !listed() {
		t.Fatal("signalled but unreaped session vanished")
	}
	<-h.cleanupDone
	shell.Wait()
	close(h.exited)
	if !listed() {
		t.Fatal("undrained session vanished")
	}
	close(h.done)
	select {
	case <-settled:
	case <-time.After(time.Second):
		t.Fatal("settlement did not close discovery")
	}
	if listed() {
		t.Fatal("settled session remains discoverable")
	}
}
