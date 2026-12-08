package main

import (
	"bytes"
	"crypto/rand"
	"crypto/subtle"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const ptyCapacity = 1024 * 1024
const ptyExpiry = 24 * time.Hour

type ptyRequest struct {
	Secret  string  `json:"secret,omitempty"`
	Cols    uint16  `json:"cols,omitempty"`
	Rows    uint16  `json:"rows,omitempty"`
	Data    []byte  `json:"data,omitempty"`
	Root    string  `json:"root,omitempty"`
	RootDev *uint64 `json:"rootDev,omitempty"`
	RootIno *uint64 `json:"rootIno,omitempty"`
}
type ptyEvent struct {
	Type     string       `json:"type"`
	ID       string       `json:"id,omitempty"`
	Offset   uint64       `json:"offset"`
	Data     []byte       `json:"data,omitempty"`
	Sessions []ptySession `json:"sessions,omitempty"`
	Root     string       `json:"root,omitempty"`
	Dev      uint64       `json:"dev,omitempty"`
	Ino      uint64       `json:"ino,omitempty"`
	Reason   string       `json:"reason,omitempty"`
}
type ptySession struct {
	ID string `json:"id"`
}
type ptyBootstrap struct {
	ID      string
	Request ptyRequest
}

func ptyDecode(f frame) (ptyRequest, error) {
	var r ptyRequest
	d := json.NewDecoder(bytes.NewReader(f.payload))
	d.DisallowUnknownFields()
	if err := d.Decode(&r); err != nil {
		return r, err
	}
	if d.Decode(new(any)) != io.EOF {
		return r, errFrame
	}
	return r, nil
}

var errPTYRootChanged = fmt.Errorf("reviewed remote project root changed or cannot be opened without symlinks")

func ptyRoot(root string, expectedDev, expectedIno *uint64) (int, unix.Stat_t, error) {
	var info unix.Stat_t
	if (expectedDev == nil) != (expectedIno == nil) {
		return -1, info, errPTYRootChanged
	}
	opened, err := openRoot(root)
	if err != nil {
		return -1, info, errPTYRootChanged
	}
	fd := opened.root
	if err = unix.Fstat(fd, &info); err != nil || info.Mode&unix.S_IFMT != unix.S_IFDIR ||
		(expectedDev != nil && (uint64(info.Dev) != *expectedDev || info.Ino != *expectedIno)) {
		opened.close()
		return -1, info, errPTYRootChanged
	}
	return fd, info, nil
}

// PTY errors carry a human-readable refusal without changing filesystem error frames.
func ptyRefusal(output io.Writer, code status, reason string) error {
	payload, err := json.Marshal(ptyEvent{Type: "refused", Reason: reason})
	if err != nil {
		return err
	}
	packet := make([]byte, 9+len(payload))
	binary.BigEndian.PutUint32(packet[:4], uint32(5+len(payload)))
	packet[4] = byte(code)
	binary.BigEndian.PutUint32(packet[5:9], 1)
	copy(packet[9:], payload)
	n, err := output.Write(packet)
	if err == nil && n != len(packet) {
		return io.ErrShortWrite
	}
	return err
}

func ptyDirectory() (int, error) {
	base, name := os.Getenv("XDG_RUNTIME_DIR"), "fusion-pty"
	if base == "" {
		base, name = os.Getenv("HOME"), ".fusion-pty"
	}
	root, err := openRoot(base)
	if err != nil {
		return -1, err
	}
	defer root.close()
	var st unix.Stat_t
	if unix.Fstat(root.root, &st) != nil || st.Uid != uint32(os.Geteuid()) || st.Mode&0022 != 0 {
		return -1, unix.EACCES
	}
	if err = unix.Mkdirat(root.root, name, 0700); err != nil && err != unix.EEXIST {
		return -1, err
	}
	return openPrivateDirectory(root.root, name)
}
func ptySocket(dir int, id string) string { return fmt.Sprintf("/proc/self/fd/%d/%s.sock", dir, id) }
func ptyPeer(c *net.UnixConn) error {
	raw, err := c.SyscallConn()
	if err != nil {
		return err
	}
	var peerErr error
	err = raw.Control(func(fd uintptr) {
		u, e := unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
		peerErr = e
		if e == nil && u.Uid != uint32(os.Geteuid()) {
			peerErr = unix.EACCES
		}
	})
	if err != nil {
		return err
	}
	return peerErr
}
func ptyDial(dir int, id string) (*net.UnixConn, error) {
	if !validHex(id, 32) {
		return nil, errFrame
	}
	st, err := statAt(dir, id+".sock")
	if err != nil {
		return nil, err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFSOCK || st.Uid != uint32(os.Geteuid()) {
		return nil, unix.EACCES
	}
	c, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: ptySocket(dir, id), Net: "unix"})
	if err != nil {
		return nil, err
	}
	if err = ptyPeer(c); err != nil {
		c.Close()
		return nil, err
	}
	return c, nil
}

// PTY commands deliberately use a separate stream so filesystem request ordering stays unchanged.
func ptyCommand(args []string, input io.Reader, output io.Writer) error {
	if len(args) == 1 && args[0] == "pty-holder" {
		return ptyHolderMain()
	}
	if len(args) < 1 {
		return errFrame
	}
	op := args[0]
	if !((op == "pty-start" || op == "pty-list" || op == "pty-root") && len(args) == 1 || op == "pty-close" && len(args) == 2 || op == "pty-attach" && len(args) == 3) {
		return errFrame
	}
	var offset uint64
	var err error
	if op == "pty-attach" {
		offset, err = strconv.ParseUint(args[2], 10, 64)
		if err != nil {
			return err
		}
	}
	first, err := readFrame(input)
	if err != nil {
		return err
	}
	req, err := ptyDecode(first)
	if err != nil || first.code != 1 || first.id != 1 {
		return errFrame
	}
	if op == "pty-root" {
		if req.Root == "" || req.RootDev != nil || req.RootIno != nil || req.Secret != "" || req.Rows != 0 || req.Cols != 0 || len(req.Data) != 0 {
			return ptyRefusal(output, invalid, "Enter an absolute remote project folder.")
		}
		fd, info, err := ptyRoot(req.Root, nil, nil)
		if err != nil {
			return ptyRefusal(output, conflict, errPTYRootChanged.Error())
		}
		defer unix.Close(fd)
		return writeFrame(output, 1, ok, ptyEvent{Type: "root", Root: req.Root, Dev: uint64(info.Dev), Ino: info.Ino})
	}
	if op != "pty-start" && (req.Root != "" || req.RootDev != nil || req.RootIno != nil) {
		return errFrame
	}
	if op == "pty-start" {
		if (req.Root == "") != (req.RootDev == nil && req.RootIno == nil) ||
			(req.Root != "" && (req.RootDev == nil || req.RootIno == nil || *req.RootIno == 0)) {
			return errFrame
		}
		if req.Root != "" {
			fd, _, err := ptyRoot(req.Root, req.RootDev, req.RootIno)
			if err != nil {
				return ptyRefusal(output, conflict, errPTYRootChanged.Error())
			}
			unix.Close(fd)
		}
	}
	if op != "pty-list" && !validHex(req.Secret, 64) {
		return errFrame
	}
	if (op == "pty-start" || op == "pty-attach") && (req.Rows == 0 || req.Cols == 0) {
		return errFrame
	}
	dir, err := ptyDirectory()
	if err != nil {
		return err
	}
	defer unix.Close(dir)
	if op == "pty-list" {
		names, err := os.ReadDir(fmt.Sprintf("/proc/self/fd/%d", dir))
		if err != nil {
			return err
		}
		sessions := []ptySession{}
		for _, name := range names {
			id := strings.TrimSuffix(name.Name(), ".sock")
			if !validHex(id, 32) {
				continue
			}
			c, e := ptyDial(dir, id)
			if e == nil {
				c.Close()
				sessions = append(sessions, ptySession{id})
			}
		}
		return writeFrame(output, 1, ok, map[string]any{"type": "sessions", "offset": 0, "sessions": sessions})
	}
	var id string
	if op == "pty-start" {
		id, err = ptyStart(req)
		if err != nil {
			if errors.Is(err, errPTYRootChanged) {
				return ptyRefusal(output, conflict, err.Error())
			}
			return err
		}
	} else {
		id = args[1]
	}
	c, err := ptyDial(dir, id)
	if err != nil {
		return err
	}
	defer c.Close()
	// Socket handshake carries the command/offset; secret never enters argv or disk.
	handshake := struct {
		Op      string     `json:"op"`
		Offset  uint64     `json:"offset"`
		Request ptyRequest `json:"request"`
	}{op, offset, req}
	if err = writeFrame(c, 1, ok, handshake); err != nil {
		return err
	}
	if op == "pty-close" {
		f, e := readFrame(c)
		if e != nil {
			return e
		}
		return writeFrame(output, f.id, status(f.code), json.RawMessage(f.payload))
	}
	go func() { _, _ = io.Copy(c, input); c.CloseWrite() }()
	_, err = io.Copy(output, c)
	return err
}
func ptyStart(req ptyRequest) (string, error) {
	nonce := make([]byte, 16)
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}
	id := hex.EncodeToString(nonce)
	r, w, err := os.Pipe()
	if err != nil {
		return "", err
	}
	defer r.Close()
	defer w.Close()
	readyR, readyW, err := os.Pipe()
	if err != nil {
		return "", err
	}
	defer readyR.Close()
	defer readyW.Close()
	cmd := exec.Command("/proc/self/exe", "pty-holder")
	cmd.ExtraFiles = []*os.File{r, readyW}
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err = cmd.Start(); err != nil {
		return "", err
	}
	r.Close()
	readyW.Close()
	if err = json.NewEncoder(w).Encode(ptyBootstrap{id, req}); err != nil {
		w.Close()
		go cmd.Wait()
		return "", err
	}
	readyR.SetReadDeadline(time.Now().Add(10 * time.Second))
	var ready [1]byte
	if _, err = io.ReadFull(readyR, ready[:]); err != nil || ready[0] != 1 {
		w.Close()
		go cmd.Wait()
		if ready[0] == 2 {
			return "", errPTYRootChanged
		}
		return "", fmt.Errorf("PTY holder failed")
	}
	if err = json.NewEncoder(w).Encode(true); err != nil {
		w.Close()
		go cmd.Wait()
		return "", err
	}
	w.Close()
	go cmd.Wait()
	return id, nil
}

type ptyHolder struct {
	mu          sync.Mutex
	buffer      [ptyCapacity]byte
	end         uint64
	changed     chan struct{}
	done        chan struct{}
	exited      chan struct{}
	cleanupDone chan struct{}
	stopped     bool
	closing     bool
	serving     sync.WaitGroup
	attached    int
	detached    time.Time
	master      *os.File
	shell       *exec.Cmd
	listener    *net.UnixListener
	root        ptyRequest
}

func (h *ptyHolder) notify() { close(h.changed); h.changed = make(chan struct{}) }
func (h *ptyHolder) append(data []byte) {
	h.mu.Lock()
	defer h.mu.Unlock()
	start := h.end
	h.end += uint64(len(data))
	if len(data) > ptyCapacity {
		skipped := len(data) - ptyCapacity
		start += uint64(skipped)
		data = data[skipped:]
	}
	index := int(start % ptyCapacity)
	copied := copy(h.buffer[index:], data)
	copy(h.buffer[:], data[copied:])
	h.notify()
}

// Caller holds mu and supplies retained absolute byte offsets.
func (h *ptyHolder) replayLocked(start, end uint64) []byte {
	data := make([]byte, int(end-start))
	index := int(start % ptyCapacity)
	copied := copy(data, h.buffer[index:])
	copy(data[copied:], h.buffer[:])
	return data
}
func (h *ptyHolder) stop() {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.stopLocked()
}
func (h *ptyHolder) expire(now time.Time) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.attached != 0 || now.Sub(h.detached) < ptyExpiry {
		return false
	}
	h.stopLocked()
	return true
}
func (h *ptyHolder) stopLocked() {
	if h.closing {
		return
	}
	h.closing = true
	// Keep draining output during grace; the waiter joins cleanup before reaping.
	h.cleanupDone = make(chan struct{})
	go func() { ptyTerminateSession(h.shell.Process.Pid); close(h.cleanupDone) }()
}

// A missing discovery socket must mean both shell reap and PTY drain completed.
func (h *ptyHolder) settleListener() {
	<-h.exited
	<-h.done
	h.listener.Close()
}

func ptyOpen(rows, cols uint16) (*os.File, *os.File, error) {
	fd, err := unix.Open("/dev/ptmx", unix.O_RDWR|unix.O_NOCTTY|unix.O_CLOEXEC|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, nil, err
	}
	master := os.NewFile(uintptr(fd), "pty")
	fail := func(e error) (*os.File, *os.File, error) { master.Close(); return nil, nil, e }
	if err = unix.IoctlSetPointerInt(fd, unix.TIOCSPTLCK, 0); err != nil {
		return fail(err)
	}
	n, err := unix.IoctlGetInt(fd, unix.TIOCGPTN)
	if err != nil {
		return fail(err)
	}
	slave, err := os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		return fail(err)
	}
	if err = unix.IoctlSetWinsize(fd, unix.TIOCSWINSZ, &unix.Winsize{Row: rows, Col: cols}); err != nil {
		slave.Close()
		return fail(err)
	}
	return master, slave, nil
}

// Retain partial writes while observing detach even when the PTY cannot accept input.
func ptyInput(master *os.File, connection *net.UnixConn, data []byte, cancelled <-chan struct{}, validate func() error) error {
	masterRaw, err := master.SyscallConn()
	if err != nil {
		return err
	}
	connectionRaw, err := connection.SyscallConn()
	if err != nil {
		return err
	}
	for len(data) > 0 {
		select {
		case <-cancelled:
			return io.ErrClosedPipe
		default:
		}
		var operationErr error
		written := 0
		ready := false
		err = connectionRaw.Control(func(socketFD uintptr) {
			controlErr := masterRaw.Control(func(masterFD uintptr) {
				descriptors := []unix.PollFd{
					{Fd: int32(masterFD), Events: unix.POLLOUT},
					{Fd: int32(socketFD), Events: unix.POLLRDHUP},
				}
				if _, pollErr := unix.Poll(descriptors, 50); pollErr != nil {
					if pollErr != unix.EINTR {
						operationErr = pollErr
					}
					return
				}
				if descriptors[1].Revents&(unix.POLLHUP|unix.POLLRDHUP|unix.POLLERR|unix.POLLNVAL) != 0 {
					operationErr = io.EOF
					return
				}
				if descriptors[0].Revents&(unix.POLLHUP|unix.POLLERR|unix.POLLNVAL) != 0 {
					operationErr = io.ErrClosedPipe
					return
				}
				select {
				case <-cancelled:
					operationErr = io.ErrClosedPipe
					return
				default:
				}
				ready = descriptors[0].Revents&unix.POLLOUT != 0
			})
			if controlErr != nil {
				operationErr = controlErr
			}
		})
		if err != nil {
			return err
		}
		if operationErr != nil {
			return operationErr
		}
		if ready {
			// Recheck after backpressure, immediately before a nonblocking write attempt.
			if validate != nil {
				if err := validate(); err != nil {
					return err
				}
			}
			err = connectionRaw.Control(func(socketFD uintptr) {
				controlErr := masterRaw.Control(func(masterFD uintptr) {
					descriptors := []unix.PollFd{
						{Fd: int32(masterFD), Events: unix.POLLOUT},
						{Fd: int32(socketFD), Events: unix.POLLRDHUP},
					}
					if _, pollErr := unix.Poll(descriptors, 0); pollErr != nil {
						operationErr = pollErr
						return
					}
					if descriptors[1].Revents&(unix.POLLHUP|unix.POLLRDHUP|unix.POLLERR|unix.POLLNVAL) != 0 {
						operationErr = io.EOF
						return
					}
					if descriptors[0].Revents&(unix.POLLHUP|unix.POLLERR|unix.POLLNVAL) != 0 {
						operationErr = io.ErrClosedPipe
						return
					}
					select {
					case <-cancelled:
						operationErr = io.ErrClosedPipe
						return
					default:
					}
					if descriptors[0].Revents&unix.POLLOUT != 0 {
						var writeErr error
						written, writeErr = unix.Write(int(masterFD), data)
						if writeErr != nil && writeErr != unix.EAGAIN && writeErr != unix.EINTR {
							operationErr = writeErr
						}
					}
				})
				if controlErr != nil {
					operationErr = controlErr
				}
			})
			if err != nil {
				return err
			}
			if operationErr != nil {
				return operationErr
			}
		}
		if written > 0 {
			data = data[written:]
		}
	}
	return nil
}
func ptyResize(master *os.File, rows, cols uint16) error {
	raw, err := master.SyscallConn()
	if err != nil {
		return err
	}
	var resizeErr error
	err = raw.Control(func(fd uintptr) {
		resizeErr = unix.IoctlSetWinsize(int(fd), unix.TIOCSWINSZ, &unix.Winsize{Row: rows, Col: cols})
	})
	if err != nil {
		return err
	}
	return resizeErr
}
func ptyHolderMain() error {
	bootstrap := os.NewFile(3, "bootstrap")
	ready := os.NewFile(4, "ready")
	defer ready.Close()
	var b ptyBootstrap
	decoder := json.NewDecoder(io.LimitReader(bootstrap, 4096))
	defer bootstrap.Close()
	err := decoder.Decode(&b)
	if err != nil || !validHex(b.ID, 32) || !validHex(b.Request.Secret, 64) || b.Request.Rows == 0 || b.Request.Cols == 0 {
		return errFrame
	}
	dir, err := ptyDirectory()
	if err != nil {
		return err
	}
	defer unix.Close(dir)
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: ptySocket(dir, b.ID), Net: "unix"})
	if err != nil {
		return err
	}
	listener.SetUnlinkOnClose(true)
	defer listener.Close()
	defer unix.Unlinkat(dir, b.ID+".sock", 0)
	if err = unix.Fchmodat(dir, b.ID+".sock", 0600, 0); err != nil {
		return err
	}
	var reviewedRoot int = -1
	if b.Request.Root != "" {
		var rootErr error
		reviewedRoot, _, rootErr = ptyRoot(b.Request.Root, b.Request.RootDev, b.Request.RootIno)
		if rootErr != nil {
			ready.Write([]byte{2})
			return rootErr
		}
		defer unix.Close(reviewedRoot)
	}
	master, slave, err := ptyOpen(b.Request.Rows, b.Request.Cols)
	if err != nil {
		return err
	}
	cmd, err := ptyLoginCommand()
	if err != nil {
		master.Close()
		slave.Close()
		return err
	}
	if reviewedRoot >= 0 {
		// This private holder has not started concurrent workers; bind its child cwd to the checked descriptor.
		if err = unix.Fchdir(reviewedRoot); err != nil {
			ready.Write([]byte{2})
			master.Close()
			slave.Close()
			return errPTYRootChanged
		}
		// Reviewed snippets use an isolated shell so remote login profiles cannot change the cwd.
		cmd.Path, cmd.Args = "/bin/sh", []string{"sh", "-i"}
		for index, entry := range cmd.Env {
			if strings.HasPrefix(entry, "SHELL=") {
				cmd.Env[index] = "SHELL=/bin/sh"
			}
		}
		cmd.Dir = ""
		fd, _, rootErr := ptyRoot(b.Request.Root, b.Request.RootDev, b.Request.RootIno)
		if rootErr != nil {
			ready.Write([]byte{2})
			master.Close()
			slave.Close()
			return rootErr
		}
		unix.Close(fd)
	}
	cmd.Stdin = slave
	cmd.Stdout = slave
	cmd.Stderr = slave
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}
	if err = cmd.Start(); err != nil {
		master.Close()
		slave.Close()
		return err
	}
	slave.Close()
	h := &ptyHolder{changed: make(chan struct{}), done: make(chan struct{}), detached: time.Now(), master: master, shell: cmd, listener: listener, root: b.Request}
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGTERM, syscall.SIGINT)
	defer signal.Stop(signals)
	go func() {
		select {
		case <-signals:
			h.stop()
		case <-h.done:
		}
	}()
	exited := make(chan struct{})
	h.exited = exited
	go h.settleListener()
	go func() {
		var info unix.Siginfo
		for {
			e := unix.Waitid(unix.P_PID, cmd.Process.Pid, &info, unix.WEXITED|unix.WNOWAIT, nil)
			if e == unix.EINTR {
				continue
			}
			break
		}
		h.stop()
		<-h.cleanupDone
		cmd.Wait()
		close(exited)
	}()
	defer func() { h.stop(); <-exited; <-h.done; h.serving.Wait() }()
	go func() {
		defer func() {
			master.Close()
			h.mu.Lock()
			h.stopped = true
			close(h.done)
			h.notify()
			h.mu.Unlock()
		}()
		buf := make([]byte, 32*1024)
		for {
			n, e := master.Read(buf)
			if n > 0 {
				h.append(buf[:n])
			}
			if e != nil {
				return
			}
		}
	}()
	go func() {
		timer := time.NewTicker(time.Minute)
		defer timer.Stop()
		for {
			select {
			case now := <-timer.C:
				if h.expire(now) {
					return
				}
			case <-h.done:
				return
			}
		}
	}()
	if _, err = ready.Write([]byte{1}); err != nil {
		return err
	}
	ready.Close()
	// An abandoned starter closes the bootstrap pipe; clean up through owned session teardown.
	bootstrap.SetReadDeadline(time.Now().Add(10 * time.Second))
	var acknowledged bool
	if err = decoder.Decode(&acknowledged); err != nil || !acknowledged {
		return fmt.Errorf("PTY startup abandoned")
	}
	bootstrap.Close()
	for {
		c, e := listener.AcceptUnix()
		if e != nil {
			return nil
		}
		h.serving.Add(1)
		go func() { defer h.serving.Done(); h.serve(c, b.ID, b.Request.Secret) }()
	}
}
func (h *ptyHolder) serve(c *net.UnixConn, id, secret string) {
	defer c.Close()
	if ptyPeer(c) != nil {
		return
	}
	c.SetDeadline(time.Now().Add(5 * time.Second))
	first, err := readFrame(c)
	if err != nil {
		return
	}
	var auth struct {
		Op      string     `json:"op"`
		Offset  uint64     `json:"offset"`
		Request ptyRequest `json:"request"`
	}
	if json.Unmarshal(first.payload, &auth) != nil || subtle.ConstantTimeCompare([]byte(auth.Request.Secret), []byte(secret)) != 1 {
		writeFrame(c, 1, denied, nil)
		return
	}
	if auth.Op == "pty-close" {
		h.stop()
		<-h.exited
		<-h.done
		writeFrame(c, 1, ok, ptyEvent{Type: "exit", ID: id})
		return
	}
	if auth.Op != "pty-start" && auth.Op != "pty-attach" {
		return
	}
	if auth.Request.Rows == 0 || auth.Request.Cols == 0 {
		return
	}
	c.SetDeadline(time.Time{})
	h.mu.Lock()
	if auth.Offset > h.end || h.closing || h.stopped || h.attached != 0 {
		h.mu.Unlock()
		writeFrame(c, 1, invalid, nil)
		return
	}
	h.attached++
	h.mu.Unlock()
	disconnected := make(chan struct{})
	cancelled := make(chan struct{})
	defer func() {
		close(cancelled)
		c.Close()
		<-disconnected
		h.mu.Lock()
		h.attached--
		if h.attached == 0 {
			h.detached = time.Now()
		}
		h.mu.Unlock()
	}()
	ptyResize(h.master, auth.Request.Rows, auth.Request.Cols)
	go func() {
		defer close(disconnected)
		previous := uint32(1)
		for {
			f, e := readFrame(c)
			if e != nil {
				return
			}
			r, e := ptyDecode(f)
			if e != nil || f.id <= previous {
				return
			}
			previous = f.id
			select {
			case <-cancelled:
				return
			default:
			}
			switch f.code {
			case 2:
				if len(r.Data) == 0 || len(r.Data) > maxRead {
					return
				}
				if h.root.Root != "" {
					fd, _, rootErr := ptyRoot(h.root.Root, h.root.RootDev, h.root.RootIno)
					if rootErr != nil {
						_ = ptyRefusal(c, conflict, errPTYRootChanged.Error())
						h.stop()
						return
					}
					unix.Close(fd)
				}
				validate := func() error {
					if h.root.Root == "" {
						return nil
					}
					fd, _, rootErr := ptyRoot(h.root.Root, h.root.RootDev, h.root.RootIno)
					if rootErr == nil {
						unix.Close(fd)
					}
					return rootErr
				}
				if e = ptyInput(h.master, c, r.Data, cancelled, validate); e != nil {
					if errors.Is(e, errPTYRootChanged) {
						_ = ptyRefusal(c, conflict, errPTYRootChanged.Error())
						h.stop()
					}
					return
				}
			case 3:
				if r.Rows == 0 || r.Cols == 0 {
					return
				}
				if ptyResize(h.master, r.Rows, r.Cols) != nil {
					return
				}
			default:
				return
			}
		}
	}()
	send := func(e ptyEvent) error {
		c.SetWriteDeadline(time.Now().Add(10 * time.Second))
		return writeFrame(c, 1, ok, e)
	}
	offset := auth.Offset
	if send(ptyEvent{Type: "ready", ID: id, Offset: offset}) != nil {
		return
	}
	for {
		h.mu.Lock()
		oldest := h.end - min(h.end, uint64(ptyCapacity))
		gap := offset < oldest
		if gap {
			offset = oldest
		}
		end := min(h.end, offset+maxRead)
		data := h.replayLocked(offset, end)
		changed, stopped := h.changed, h.stopped
		h.mu.Unlock()
		if gap && send(ptyEvent{Type: "gap", Offset: offset}) != nil {
			return
		}
		if len(data) > 0 {
			if send(ptyEvent{Type: "data", Offset: offset, Data: data}) != nil {
				return
			}
			offset = end
			continue
		}
		if stopped {
			<-h.exited
			send(ptyEvent{Type: "exit", ID: id, Offset: offset})
			return
		}
		select {
		case <-changed:
		case <-disconnected:
			return
		}
	}
}
