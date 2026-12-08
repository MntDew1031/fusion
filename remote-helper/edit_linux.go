package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path"
	"strconv"

	"golang.org/x/sys/unix"
)

const (
	lockName        = ".fusion-lock"
	installLockName = ".fusion-write-lock"
	stagePrefix     = ".fusion-stage-"
)

var absentRevision = hexDigest(sha256.Sum256([]byte("fusion-revision-absent-v2")))

type stagedWrite struct {
	file               *os.File
	parent             int
	temporary          string
	path               string
	upload             request
	written            int
	rollbackMode       *uint32
	rollbackRecoveryID string
	rollbackBefore     string
}

type editReceipt struct {
	Outcome    string `json:"outcome"`
	RecoveryID string `json:"recoveryId,omitempty"`
	Revision   string `json:"revision"`
}

type recoveryReceipt struct {
	RecoveryID string `json:"recoveryId"`
}

func hexDigest(sum [sha256.Size]byte) string { return hex.EncodeToString(sum[:]) }

func newID() (string, error) {
	var bytes [16]byte
	_, err := rand.Read(bytes[:])
	return hex.EncodeToString(bytes[:]), err
}

func privateFile(info unix.Stat_t, mode uint32) bool {
	return info.Mode == unix.S_IFREG|mode && info.Nlink == 1 && info.Uid == uint32(os.Geteuid())
}

func openPrivateFile(dir int, name string) (int, error) {
	fd, err := openAt(dir, name, unix.O_PATH|unix.O_NOFOLLOW)
	if err != nil {
		return -1, err
	}
	defer unix.Close(fd)
	var info unix.Stat_t
	if err = unix.Fstat(fd, &info); err != nil {
		return -1, err
	}
	if !privateFile(info, 0600) {
		return -1, unix.EACCES
	}
	return unix.Open("/proc/self/fd/"+strconv.Itoa(fd), unix.O_RDONLY|unix.O_CLOEXEC, 0)
}

func (f *filesystem) withLock(action func() (any, status)) (any, status) {
	// All roots for this install share a lock before taking their individual root lock.
	install, err := acquireLock(f.install, installLockName)
	if err != nil {
		return nil, fsStatus(err)
	}
	defer unix.Close(install)
	root, err := acquireLock(f.root, lockName)
	if err != nil {
		return nil, fsStatus(err)
	}
	defer unix.Close(root)
	if recovered, code := f.recoverTransactions(); code != ok {
		return recovered, code
	}
	if !f.checkpointReconciled {
		if _, code := f.checkpointEntries(); code != ok {
			return nil, code
		}
		f.checkpointReconciled = true
	}
	return action()
}

func acquireLock(directory int, name string) (int, error) {
	if directory < 0 {
		return -1, unix.EACCES
	}
	fd, err := openPrivateFile(directory, name)
	if errors.Is(err, unix.ENOENT) {
		fd, err = unix.Openat(directory, name, unix.O_RDWR|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
		if errors.Is(err, unix.EEXIST) {
			fd, err = openPrivateFile(directory, name)
		}
	}
	if err != nil {
		return -1, err
	}
	if err := unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err != nil {
		unix.Close(fd)
		return -1, err
	}
	var locked unix.Stat_t
	bound, err := statAt(directory, name)
	if err != nil || unix.Fstat(fd, &locked) != nil || !privateFile(locked, 0600) ||
		bound.Dev != locked.Dev || bound.Ino != locked.Ino {
		unix.Close(fd)
		return -1, unix.EACCES
	}
	return fd, nil
}

func (f *filesystem) mutate(op byte, req request) (any, status) {
	switch op {
	case beginOp:
		return nil, f.beginWrite(req)
	case chunkOp:
		return nil, f.appendWrite(req.offset, req.data)
	case commitOp:
		return f.commitWrite(unix.Renameat2)
	case createOp:
		return nil, f.create(req.path, req.kind, req.operationID)
	case renameOp:
		return nil, f.rename(req.path, req.destination, req.operationID)
	case trashOp:
		return f.trash(req.path, req.operationID)
	case restoreOp:
		return nil, f.restore(req.id, req.operationID)
	case emptyTrashOp:
		return f.emptyTrash(req.ids)
	case rollbackCheckpointOp:
		return f.rollbackCheckpoint(req)
	case purgeCheckpointOp:
		return f.purgeCheckpoint(req.id)
	}
	return nil, unsupported
}

func (f *filesystem) parent(name string) (int, string, error) {
	if !validRelativePath(name) {
		return -1, "", unix.EACCES
	}
	fd, err := openAt(f.root, path.Dir(name), unix.O_RDONLY|unix.O_DIRECTORY)
	return fd, path.Base(name), err
}

func supportedItem(info unix.Stat_t) bool {
	switch info.Mode & unix.S_IFMT {
	case unix.S_IFDIR:
		return true
	case unix.S_IFREG:
		return info.Nlink == 1
	}
	return false
}

func (f *filesystem) beginWrite(req request) status {
	if !validHex(req.operationID, 32) || f.stage != nil || f.transaction != nil || req.size < 0 || req.size > maxFile ||
		!validHex(req.sha256, 64) || !validHex(req.expected, 64) {
		return invalid
	}
	parent, name, err := f.parent(req.path)
	if err != nil {
		return fsStatus(err)
	}
	defer func() {
		if f.stage == nil {
			unix.Close(parent)
		}
	}()

	item, err := statAt(parent, name)
	if req.expected == absentRevision {
		if !errors.Is(err, unix.ENOENT) {
			if err != nil {
				return fsStatus(err)
			}
			return conflict
		}
	} else {
		if errors.Is(err, unix.ENOENT) {
			return conflict
		}
		if err != nil {
			return fsStatus(err)
		}
		if !supportedItem(item) || item.Mode&unix.S_IFMT != unix.S_IFREG {
			return denied
		}
	}
	id, err := newID()
	if err != nil {
		return failed
	}
	temporary := stagePrefix + id
	fd, err := unix.Openat(parent, temporary, unix.O_RDWR|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return fsStatus(err)
	}
	if err := unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err != nil {
		_ = unix.Unlinkat(parent, temporary, 0)
		unix.Close(fd)
		return fsStatus(err)
	}
	f.stage = &stagedWrite{
		file: os.NewFile(uintptr(fd), temporary), parent: parent,
		temporary: temporary, path: req.path, upload: req,
	}
	return ok
}

func (f *filesystem) appendWrite(offset int, data []byte) status {
	stage := f.stage
	if stage == nil || offset != stage.written || len(data) == 0 ||
		len(data) > maxRead || len(data) > stage.upload.size-stage.written {
		return invalid
	}
	n, err := stage.file.Write(data)
	if err != nil || n != len(data) {
		f.closeStage()
		return failed
	}
	stage.written += n
	return ok
}

func (f *filesystem) closeStage() {
	if stage := f.stage; stage != nil {
		var info unix.Stat_t
		if current, err := statAt(stage.parent, stage.temporary); err == nil &&
			unix.Fstat(int(stage.file.Fd()), &info) == nil && current.Dev == info.Dev && current.Ino == info.Ino {
			_ = unix.Unlinkat(stage.parent, stage.temporary, 0)
		}
		stage.file.Close()
		unix.Close(stage.parent)
		f.stage = nil
	}
}

func (f *filesystem) commitWrite(exchange func(int, string, int, string, uint) error) (any, status) {
	stage := f.stage
	if stage == nil {
		return nil, invalid
	}
	defer f.closeStage()
	if stage.written != stage.upload.size {
		return nil, conflict
	}
	staged, err := stage.seal()
	if err != nil {
		return nil, fsStatus(err)
	}
	parent, name, err := f.parent(stage.path)
	if err != nil {
		return nil, fsStatus(err)
	}
	defer unix.Close(parent)
	var a, b unix.Stat_t
	if unix.Fstat(parent, &a) != nil || unix.Fstat(stage.parent, &b) != nil ||
		a.Dev != b.Dev || a.Ino != b.Ino {
		return nil, conflict
	}

	mode := uint32(0600)
	if stage.upload.expected != absentRevision {
		_, before, sum, code := readFile(parent, name)
		if code == missing || code == conflict || (code == ok && revision(before, sum) != stage.upload.expected) {
			return nil, conflict
		}
		if code != ok {
			return nil, code
		}
		mode = before.Mode & 0777
	}
	if stage.rollbackMode != nil {
		mode = *stage.rollbackMode
	}
	if stage.file.Sync() != nil {
		return nil, failed
	}
	sum, _ := hex.DecodeString(stage.upload.sha256)
	digest := [sha256.Size]byte(sum)
	out := editReceipt{Outcome: "saved"}

	if stage.upload.expected == absentRevision {
		out.Revision = revision(staged, digest)
		cp, code := f.prepareCheckpoint(checkpointMetadataRecord{checkpointEntry: checkpointEntry{ID: stage.upload.operationID, Path: stage.path, Kind: "file"}, Operation: "save", Before: absentRevision, Post: out.Revision})
		if code != ok {
			return nil, code
		}
		defer cp.close()
		if f.checkpointInterrupted("before-publication") {
			return nil, uncertain
		}
		if err := unix.Renameat2(parent, stage.temporary, parent, name, unix.RENAME_NOREPLACE); err != nil {
			return nil, fsStatus(err)
		}
		if unix.Fsync(parent) != nil {
			return nil, uncertain
		}
		return out, f.finishCheckpoint(cp)
	}

	record, code := f.reserveRecovery(stage.path, "file", "displaced", &staged)
	if code != ok {
		return nil, code
	}
	defer record.close()
	if err := unix.Renameat2(parent, stage.temporary, record.fd, trashPayload, unix.RENAME_NOREPLACE); err != nil {
		record.removeEmpty()
		return nil, fsStatus(err)
	}
	out.RecoveryID = record.info.ID
	if errors.Join(unix.Fsync(parent), unix.Fsync(record.fd)) != nil {
		return recoveryReceipt{out.RecoveryID}, uncertain
	}
	fd := int(stage.file.Fd())
	if unix.Fchmod(fd, mode) != nil || stage.file.Sync() != nil || unix.Fstat(fd, &staged) != nil {
		return recoveryReceipt{out.RecoveryID}, uncertain
	}
	out.Revision = revision(staged, digest)
	cp, code := f.prepareCheckpoint(checkpointMetadataRecord{checkpointEntry: checkpointEntry{ID: stage.upload.operationID, Path: stage.path, Kind: "file", RecoveryID: out.RecoveryID}, Operation: "save", Before: stage.upload.expected, Post: out.Revision})
	if code != ok {
		record.removePending()
		return nil, code
	}
	defer cp.close()
	if f.checkpointInterrupted("before-publication") {
		return recoveryReceipt{out.RecoveryID}, uncertain
	}
	if stage.rollbackRecoveryID != "" {
		source, code := f.openRecovery(stage.rollbackRecoveryID)
		if code != ok {
			record.removePending()
			return nil, code
		}
		before, code := itemRevision(source.fd, trashPayload)
		source.close()
		if code != ok {
			record.removePending()
			return nil, code
		}
		if before != stage.rollbackBefore {
			record.removePending()
			return nil, conflict
		}
	}
	if err := exchange(record.fd, trashPayload, parent, name, unix.RENAME_EXCHANGE); err != nil {
		// The journal still owns the uploaded inode, not the original file.
		record.removePending()
		if errors.Is(err, unix.ENOENT) {
			return nil, conflict
		}
		return nil, fsStatus(err)
	}
	if errors.Join(unix.Fsync(parent), unix.Fsync(record.fd)) != nil {
		return recoveryReceipt{out.RecoveryID}, uncertain
	}
	_, displaced, displacedSum, code := readFile(record.fd, trashPayload)
	if code != ok || revision(displaced, displacedSum) != stage.upload.expected {
		out.Outcome = "displaced"
	}
	return out, f.finishCheckpoint(cp)
}

func (s *stagedWrite) seal() (unix.Stat_t, error) {
	var info unix.Stat_t
	if err := unix.Fstat(int(s.file.Fd()), &info); err != nil {
		return info, err
	}
	bound, err := statAt(s.parent, s.temporary)
	if err != nil || !privateFile(info, 0600) || info.Size != int64(s.upload.size) ||
		bound.Dev != info.Dev || bound.Ino != info.Ino {
		return info, unix.EACCES
	}
	digest := sha256.New()
	section := io.NewSectionReader(s.file, 0, int64(s.upload.size)+1)
	count, err := io.Copy(digest, section)
	if err != nil {
		return info, err
	}
	if count != int64(s.upload.size) || hex.EncodeToString(digest.Sum(nil)) != s.upload.sha256 {
		return info, unix.EEXIST
	}
	return info, nil
}

func (f *filesystem) create(target, kind, operationID string) status {
	parent, name, err := f.parent(target)
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(parent)
	if kind != "file" && kind != "directory" {
		return invalid
	}
	if _, err := statAt(parent, name); !errors.Is(err, unix.ENOENT) {
		if err != nil {
			return fsStatus(err)
		}
		return conflict
	}
	id, err := newID()
	if err != nil {
		return failed
	}
	temporary := stagePrefix + id
	flags := 0
	if kind == "directory" {
		if err = unix.Mkdirat(parent, temporary, 0700); err != nil {
			return fsStatus(err)
		}
		flags = unix.AT_REMOVEDIR
	} else {
		fd, err := unix.Openat(parent, temporary, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
		if err != nil {
			return fsStatus(err)
		}
		err = unix.Fsync(fd)
		unix.Close(fd)
		if err != nil {
			unix.Unlinkat(parent, temporary, 0)
			return failed
		}
	}
	defer unix.Unlinkat(parent, temporary, flags)
	post, code := itemRevision(parent, temporary)
	if code != ok {
		return code
	}
	cp, code := f.prepareCheckpoint(checkpointMetadataRecord{checkpointEntry: checkpointEntry{ID: operationID, Path: target, Kind: kind}, Operation: "create", Before: absentRevision, Post: post})
	if code != ok {
		return code
	}
	defer cp.close()
	if f.checkpointInterrupted("before-publication") {
		return uncertain
	}
	if err = unix.Renameat2(parent, temporary, parent, name, unix.RENAME_NOREPLACE); err != nil {
		return fsStatus(err)
	}
	if unix.Fsync(parent) != nil {
		return uncertain
	}
	return f.finishCheckpoint(cp)
}

func (f *filesystem) rename(source, destination, operationID string, expected ...string) status {
	from, name, err := f.parent(source)
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(from)
	to, newName, err := f.parent(destination)
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(to)
	info, err := statAt(from, name)
	if err != nil {
		return fsStatus(err)
	}
	if !supportedItem(info) {
		return denied
	}
	budget := maxTreeEntries
	if code := visitSafeTree(from, name, &budget, 0, false); code != ok {
		return code
	}
	before, code := itemRevision(from, name)
	if code != ok {
		return code
	}
	if len(expected) > 0 && before != expected[0] {
		return conflict
	}
	if _, err := statAt(to, newName); !errors.Is(err, unix.ENOENT) {
		if err != nil {
			return fsStatus(err)
		}
		return conflict
	}
	cp, code := f.prepareCheckpoint(checkpointMetadataRecord{checkpointEntry: checkpointEntry{ID: operationID, Path: source, Destination: destination, Kind: describe(name, info).Kind}, Operation: "rename", Before: before, Post: before})
	if code != ok {
		return code
	}
	defer cp.close()
	if f.checkpointInterrupted("before-publication") {
		return uncertain
	}
	current, code := itemRevision(from, name)
	if code != ok {
		return code
	}
	if current != before {
		return conflict
	}
	if err := unix.Renameat2(from, name, to, newName, unix.RENAME_NOREPLACE); err != nil {
		return fsStatus(err)
	}
	if errors.Join(unix.Fsync(from), unix.Fsync(to)) != nil {
		return uncertain
	}
	return f.finishCheckpoint(cp)
}
