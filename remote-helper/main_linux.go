package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path"
	"runtime"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

const (
	resolveNoLinks = unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_MAGICLINKS
	resolveInRoot  = resolveNoLinks | unix.RESOLVE_BENEATH | unix.RESOLVE_NO_XDEV
	pageSize       = 32 // A page fits one frame even if all filename characters need JSON escaping.
)

type entry struct {
	Name  string `json:"name"`
	Kind  string `json:"kind"`
	Size  int64  `json:"size"`
	Mode  uint32 `json:"mode"`
	Mtime int64  `json:"mtime"`
}

type listing struct {
	Entries    []entry `json:"entries"`
	NextCursor string  `json:"nextCursor,omitempty"`
}

type content struct {
	Entry    entry  `json:"entry"`
	Data     []byte `json:"data"`
	SHA256   string `json:"sha256"`
	Revision string `json:"revision"`
	Offset   int    `json:"offset"`
	Total    int    `json:"total"`
}

type readSnapshot struct {
	content
	key  string
	next int
}

type filesystem struct {
	root                 int
	install              int
	page                 *os.File
	pagePath             string
	cursor               string
	read                 *readSnapshot
	stage                *stagedWrite
	rollbackAction       bool
	checkpointReconciled bool
	checkpointFault      func(string) bool
	transaction          *transactionUpload
	transactionFault     func(string, int) bool
}

func openRoot(name string) (*filesystem, error) {
	if !path.IsAbs(name) || len(name) > maxPath || path.Clean(name) != name {
		return nil, errFrame
	}
	if name != "/" {
		for _, component := range strings.Split(name[1:], "/") {
			if !validComponent(component) {
				return nil, errFrame
			}
		}
	}
	fd, err := unix.Openat2(unix.AT_FDCWD, name, &unix.OpenHow{
		Flags:   unix.O_PATH | unix.O_DIRECTORY | unix.O_CLOEXEC,
		Resolve: resolveNoLinks,
	})
	if err != nil {
		return nil, err
	}
	return &filesystem{root: fd, install: -1}, nil
}

func (f *filesystem) closePage() {
	if f.page != nil {
		f.page.Close()
		f.page = nil
	}
	f.cursor = ""
}

func (f *filesystem) close() {
	f.closePage()
	f.closeStage()
	f.transaction = nil
	if f.install >= 0 {
		unix.Close(f.install)
	}
	unix.Close(f.root)
}

func (f *filesystem) access(op byte, req request) (any, status) {
	name := req.path
	if name == "" {
		name = "."
	}
	switch op {
	case recoverTransactionsOp:
		body, code := f.withLock(func() (any, status) { return f.transactionAccess(op, req) })
		if _, valid := body.(transactionRecovery); valid && code == uncertain {
			return body, ok
		}
		return body, code
	case beginTransactionOp, transactionChunkOp, commitTransactionOp, undoTransactionOp:
		return f.withLock(func() (any, status) { return f.transactionAccess(op, req) })
	case listOp:
		return f.list(name, req.cursor)
	case statOp:
		info, err := statAt(f.root, name)
		if err != nil {
			return nil, fsStatus(err)
		}
		return describe(name, info), ok
	case readOp:
		return f.readChunk(f.root, name, path.Base(name), "file:"+name, req.offset)
	case readRecoveryOp:
		return f.readRecovery(req.id, req.offset)
	case listTrashOp:
		return f.withLock(func() (any, status) { return f.listTrash() })
	case listCheckpointsOp:
		return f.withLock(func() (any, status) { return f.checkpointEntries() })
	case checkpointPreviewOp:
		return f.withLock(func() (any, status) { return f.previewCheckpoint(req.id) })
	case readCheckpointOp:
		return f.withLock(func() (any, status) { return f.readCheckpoint(req) })
	case gitConflictOp:
		return f.gitConflict(req.path)
	case gitResolveOp:
		return f.withLock(func() (any, status) { return f.gitResolve(req.path, req.expected) })
	case beginOp, chunkOp, commitOp, createOp, renameOp, trashOp, restoreOp, emptyTrashOp, rollbackCheckpointOp, purgeCheckpointOp:
		return f.withLock(func() (any, status) { return f.mutate(op, req) })
	}
	return nil, unsupported
}

func openAt(dir int, name string, flags uint64) (int, error) {
	return unix.Openat2(dir, name, &unix.OpenHow{Flags: flags | unix.O_CLOEXEC, Resolve: resolveInRoot})
}

func statAt(dir int, name string) (unix.Stat_t, error) {
	var info unix.Stat_t
	fd, err := openAt(dir, name, unix.O_PATH|unix.O_NOFOLLOW)
	if err != nil {
		return info, err
	}
	defer unix.Close(fd)
	err = unix.Fstat(fd, &info)
	return info, err
}

func (f *filesystem) list(name, cursor string) (any, status) {
	if cursor == "" {
		f.closePage()
		fd, err := openAt(f.root, name, unix.O_RDONLY|unix.O_DIRECTORY)
		if err != nil {
			return nil, fsStatus(err)
		}
		f.page = os.NewFile(uintptr(fd), "")
		f.pagePath = name
	} else if f.page == nil || f.pagePath != name || f.cursor != cursor {
		return nil, invalid
	}

	names, err := f.page.Readdirnames(pageSize)
	if err != nil && err != io.EOF {
		f.closePage()
		return nil, fsStatus(err)
	}
	page := listing{Entries: make([]entry, 0, len(names))}
	for _, child := range names {
		if !validComponent(child) || strings.HasPrefix(child, ".fusion-") {
			continue
		}
		// Revalidate the complete path against the root descriptor for every displayed entry.
		info, statErr := statAt(f.root, path.Join(name, child))
		if statErr != nil {
			continue
		}
		page.Entries = append(page.Entries, describe(child, info))
	}
	if len(names) < pageSize {
		f.closePage()
	} else {
		var nonce [16]byte
		if _, err := rand.Read(nonce[:]); err != nil {
			f.closePage()
			return nil, failed
		}
		f.cursor = hex.EncodeToString(nonce[:])
		page.NextCursor = f.cursor
	}
	return page, ok
}

func (f *filesystem) readChunk(dir int, name, label, key string, offset int) (any, status) {
	if offset == 0 {
		f.read = nil
		data, info, sum, code := readFile(dir, name)
		if code != ok {
			return nil, code
		}
		f.read = &readSnapshot{key: key, content: content{
			Entry: describe(label, info), Data: data, SHA256: hex.EncodeToString(sum[:]),
			Revision: revision(info, sum), Total: len(data),
		}}
	}
	current := f.read
	if current == nil || current.key != key || current.next != offset {
		return nil, invalid
	}
	reply := current.content
	end := min(offset+maxRead, reply.Total)
	reply.Data, reply.Offset = reply.Data[offset:end], offset
	current.next = end
	if end == reply.Total {
		f.read = nil
	}
	return reply, ok
}

// Bind the revision to an existing file, its identity and mode, and the exact bytes.
func revision(info unix.Stat_t, sum [sha256.Size]byte) string {
	var fields [25]byte
	fields[0] = 1
	binary.BigEndian.PutUint64(fields[1:9], uint64(info.Dev))
	binary.BigEndian.PutUint64(fields[9:17], info.Ino)
	binary.BigEndian.PutUint32(fields[17:21], info.Mode)
	binary.BigEndian.PutUint32(fields[21:25], uint32(info.Nlink))
	digest := sha256.New()
	digest.Write(fields[:])
	digest.Write(sum[:])
	return hex.EncodeToString(digest.Sum(nil))
}

func readFile(dir int, name string) ([]byte, unix.Stat_t, [sha256.Size]byte, status) {
	var before unix.Stat_t
	var sum [sha256.Size]byte
	fd, err := openAt(dir, name, unix.O_PATH)
	if err != nil {
		return nil, before, sum, fsStatus(err)
	}
	defer unix.Close(fd)
	if unix.Fstat(fd, &before) != nil {
		return nil, before, sum, failed
	}
	if before.Mode&unix.S_IFMT != unix.S_IFREG || before.Nlink != 1 {
		return nil, before, sum, denied
	}
	if before.Size < 0 || before.Size > maxFile {
		return nil, before, sum, limit
	}
	// Open the checked inode so a replaced pathname cannot open a device or pipe.
	reader, err := os.Open(fmt.Sprintf("/proc/self/fd/%d", fd))
	if err != nil {
		return nil, before, sum, fsStatus(err)
	}
	defer reader.Close()
	data, err := io.ReadAll(io.LimitReader(reader, maxFile+1))
	if err != nil {
		return nil, before, sum, failed
	}
	if len(data) > maxFile {
		return nil, before, sum, limit
	}
	var after unix.Stat_t
	if unix.Fstat(int(reader.Fd()), &after) != nil ||
		after.Dev != before.Dev || after.Ino != before.Ino || after.Nlink != 1 ||
		after.Mode != before.Mode || after.Size != before.Size || after.Size != int64(len(data)) ||
		after.Ctim != before.Ctim || after.Mtim != before.Mtim {
		return nil, before, sum, conflict
	}
	return data, after, sha256.Sum256(data), ok
}

func describe(name string, info unix.Stat_t) entry {
	kind := "other"
	switch info.Mode & unix.S_IFMT {
	case unix.S_IFREG:
		kind = "file"
	case unix.S_IFDIR:
		kind = "directory"
	case unix.S_IFLNK:
		kind = "symlink"
	}
	return entry{path.Base(name), kind, info.Size, info.Mode & 07777, int64(info.Mtim.Sec)}
}

func fsStatus(err error) status {
	switch {
	case errors.Is(err, unix.EEXIST), errors.Is(err, unix.ENOTEMPTY), errors.Is(err, unix.EWOULDBLOCK):
		return conflict
	case errors.Is(err, unix.ENOENT):
		return missing
	case errors.Is(err, unix.ELOOP), errors.Is(err, unix.EXDEV), errors.Is(err, unix.EACCES),
		errors.Is(err, unix.EPERM), errors.Is(err, unix.ENOTDIR):
		return denied
	case errors.Is(err, unix.ENAMETOOLONG):
		return limit
	}
	return failed
}

const (
	openat2Exit = 45
	procExit    = 46
)

func startup(root string, container bool) (*filesystem, string, int) {
	probe, err := unix.Openat2(unix.AT_FDCWD, ".", &unix.OpenHow{
		Flags: unix.O_PATH | unix.O_DIRECTORY | unix.O_CLOEXEC, Resolve: resolveInRoot,
	})
	if err != nil {
		return nil, "openat2 unavailable", openat2Exit
	}
	unix.Close(probe)
	fs, err := openRoot(root)
	if err != nil {
		return nil, "approved root unavailable", 2
	}
	if !procAvailable(fs.root) {
		fs.close()
		return nil, "proc unavailable", procExit
	}
	if container {
		fs.install, err = openContainerDirectory()
	} else {
		fs.install, err = openInstallDirectory()
	}
	if err != nil {
		fs.close()
		return nil, "private installation unavailable", 2
	}
	if _, err := statAt(fs.root, transactionDirectory); err == nil {
		// Recovery needs the same locks as writers; uncertainty stays available for inspection.
		_, _ = fs.withLock(func() (any, status) { return nil, ok })
	}
	return fs, "", 0
}

func openInstallDirectory() (int, error) {
	executable, err := os.Readlink("/proc/self/exe")
	if err != nil {
		return -1, err
	}
	architecture := path.Dir(executable)
	version := path.Dir(architecture)
	base := path.Dir(version)
	if path.Base(executable) != "fusion-remote-helper" || path.Base(architecture) != runtime.GOARCH ||
		path.Base(version) != "v"+buildID || path.Base(base) != ".fusion-remote-helper" {
		return -1, unix.EACCES
	}
	home, err := openRoot(path.Dir(base))
	if err != nil {
		return -1, err
	}
	defer home.close()
	return openPrivateDirectory(home.root, ".fusion-remote-helper")
}

func procAvailable(root int) bool {
	fd, err := unix.Open(fmt.Sprintf("/proc/self/fd/%d", root), unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return false
	}
	defer unix.Close(fd)
	var a, b unix.Stat_t
	var proc unix.Statfs_t
	return unix.Statfs("/proc/self/fd", &proc) == nil && proc.Type == unix.PROC_SUPER_MAGIC &&
		unix.Fstat(root, &a) == nil && unix.Fstat(fd, &b) == nil && a.Dev == b.Dev && a.Ino == b.Ino
}

func launchArguments(args []string) (root string, container, idle bool, err error) {
	switch {
	case len(args) == 1 && args[0] == "--idle":
		return "", false, true, nil
	case len(args) == 2 && args[0] == "--root":
		return args[1], false, false, nil
	case len(args) == 3 && args[0] == "--container" && args[1] == "--root":
		return args[2], true, false, nil
	default:
		return "", false, false, errFrame
	}
}

func main() {
	if len(os.Args) > 1 && strings.HasPrefix(os.Args[1], "pty-") {
		if err := ptyCommand(os.Args[1:], os.Stdin, os.Stdout); err != nil {
			writeFrame(os.Stdout, 1, failed, nil)
			os.Exit(1)
		}
		return
	}
	root, container, idle, err := launchArguments(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, "invalid launch")
		os.Exit(2)
	}
	if idle {
		stopped := make(chan os.Signal, 1)
		signal.Notify(stopped, syscall.SIGTERM)
		<-stopped
		signal.Stop(stopped)
		return
	}
	fs, message, exit := startup(root, container)
	if exit != 0 {
		fmt.Fprintln(os.Stderr, message)
		os.Exit(exit)
	}
	s := server{arch: runtime.GOARCH, root: root, access: fs.access}
	err = s.serve(os.Stdin, os.Stdout)
	fs.close()
	if err != nil {
		fmt.Fprintln(os.Stderr, "protocol interrupted")
		os.Exit(1)
	}
}
