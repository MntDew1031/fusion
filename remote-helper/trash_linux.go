package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path"
	"sort"
	"strings"

	"golang.org/x/sys/unix"
)

const (
	trashName      = ".fusion-trash"
	trashPayload   = "item"
	trashMetadata  = "record.json"
	maxTreeEntries = 8192
	maxTreeDepth   = 64
)

type recoveryEntry struct {
	ID     string `json:"id"`
	Path   string `json:"path"`
	Kind   string `json:"kind"`
	Reason string `json:"reason"`
}

type recoveryMetadata struct {
	recoveryEntry
	StagedDevice uint64 `json:"stagedDevice,omitempty"`
	StagedInode  uint64 `json:"stagedInode,omitempty"`
}

type recoveryList struct {
	Entries []recoveryEntry `json:"entries"`
	slots   int
}

type purgeReceipt struct {
	Count int `json:"count"`
}

type recoveryRecord struct {
	trash int
	fd    int
	info  recoveryMetadata
}

func (r *recoveryRecord) close() {
	unix.Close(r.fd)
	unix.Close(r.trash)
}

// Remove the journal only after its payload is absent.
func (r *recoveryRecord) removeEmpty() bool {
	if _, err := statAt(r.fd, trashPayload); !errors.Is(err, unix.ENOENT) {
		return false
	}
	if err := unix.Unlinkat(r.fd, trashMetadata, 0); err != nil && !errors.Is(err, unix.ENOENT) {
		return false
	}
	return unix.Unlinkat(r.trash, r.info.ID, unix.AT_REMOVEDIR) == nil && unix.Fsync(r.trash) == nil
}

func (r *recoveryRecord) removePending() {
	item, err := statAt(r.fd, trashPayload)
	if err == nil && r.info.matchesStage(item) {
		if unix.Unlinkat(r.fd, trashPayload, 0) == nil {
			r.removeEmpty()
		}
	}
}

func (m recoveryMetadata) matchesStage(info unix.Stat_t) bool {
	return m.StagedInode != 0 && uint64(info.Dev) == m.StagedDevice && info.Ino == m.StagedInode
}

func openPrivateDirectory(parent int, name string) (int, error) {
	fd, err := openAt(parent, name, unix.O_RDONLY|unix.O_DIRECTORY)
	if err != nil {
		return -1, err
	}
	var info unix.Stat_t
	if err := unix.Fstat(fd, &info); err != nil {
		unix.Close(fd)
		return -1, err
	}
	if info.Mode != unix.S_IFDIR|0700 || info.Uid != uint32(os.Geteuid()) {
		unix.Close(fd)
		return -1, unix.EACCES
	}
	return fd, nil
}

func (f *filesystem) trashDirectory(create bool) (int, error) {
	if create {
		switch err := unix.Mkdirat(f.root, trashName, 0700); {
		case err == nil:
			root, err := openAt(f.root, ".", unix.O_RDONLY|unix.O_DIRECTORY)
			if err != nil {
				return -1, err
			}
			defer unix.Close(root)
			if err := unix.Fsync(root); err != nil {
				return -1, err
			}
		case !errors.Is(err, unix.EEXIST):
			return -1, err
		}
	}
	return openPrivateDirectory(f.root, trashName)
}

func (f *filesystem) reserveRecovery(original, kind, reason string, staged *unix.Stat_t) (*recoveryRecord, status) {
	trash, err := f.trashDirectory(true)
	if err != nil {
		return nil, fsStatus(err)
	}
	defer func() {
		if trash >= 0 {
			unix.Close(trash)
		}
	}()

	checkpoints, code := f.checkpointEntries()
	if code != ok {
		return nil, code
	}
	protected := make(map[string]bool)
	for _, entry := range checkpoints.Entries {
		if entry.RecoveryID != "" {
			protected[entry.RecoveryID] = true
		}
	}
	list, code := readRecoveryList(trash, true, protected)
	if code != ok || list.slots >= maxTrash {
		if code == ok {
			code = limit
		}
		return nil, code
	}
	id, err := newID()
	if err != nil {
		return nil, failed
	}
	info := recoveryMetadata{recoveryEntry: recoveryEntry{ID: id, Path: original, Kind: kind, Reason: reason}}
	if staged != nil {
		info.StagedDevice = uint64(staged.Dev)
		info.StagedInode = staged.Ino
		// Displaced is the longer label and reserves room for either state.
		list.Entries = append(list.Entries, recoveryEntry{ID: id, Path: original, Kind: kind, Reason: "displaced"})
	} else {
		list.Entries = append(list.Entries, info.recoveryEntry)
	}
	if !fitsRecoveryList(list) {
		return nil, limit
	}
	if err := unix.Mkdirat(trash, id, 0700); err != nil {
		return nil, fsStatus(err)
	}
	fd, err := openPrivateDirectory(trash, id)
	if err != nil {
		return nil, fsStatus(err)
	}
	record := &recoveryRecord{trash: trash, fd: fd, info: info}
	trash = -1

	meta, err := unix.Openat(fd, trashMetadata, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0600)
	if err != nil {
		record.removeEmpty()
		record.close()
		return nil, fsStatus(err)
	}
	file := os.NewFile(uintptr(meta), trashMetadata)
	err = json.NewEncoder(file).Encode(info)
	if err == nil {
		err = file.Sync()
	}
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil || unix.Fsync(fd) != nil || unix.Fsync(record.trash) != nil {
		record.removeEmpty()
		record.close()
		return nil, failed
	}
	return record, ok
}

func readRecoveryMetadata(slot int, id string) (recoveryMetadata, error) {
	var metadata recoveryMetadata
	fd, err := openPrivateFile(slot, trashMetadata)
	if err != nil {
		return metadata, err
	}
	file := os.NewFile(uintptr(fd), trashMetadata)
	defer file.Close()
	const maxMetadata = maxPath*6 + 1024
	raw, err := io.ReadAll(io.LimitReader(file, maxMetadata+1))
	if err != nil {
		return metadata, err
	}
	if len(raw) > maxMetadata {
		return metadata, unix.EINVAL
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&metadata); err != nil {
		return metadata, unix.EINVAL
	}
	if _, err := decoder.Token(); err != io.EOF || metadata.ID != id || !validRelativePath(metadata.Path) ||
		(metadata.Kind != "file" && metadata.Kind != "directory") ||
		(metadata.Reason == "deleted" && (metadata.StagedInode != 0 || metadata.StagedDevice != 0)) ||
		(metadata.Reason == "displaced" && (metadata.Kind != "file" || metadata.StagedInode == 0)) ||
		(metadata.Reason != "deleted" && metadata.Reason != "displaced") {
		return metadata, unix.EINVAL
	}
	return metadata, nil
}

func readRecoveryList(trash int, reclaim bool, protected ...map[string]bool) (recoveryList, status) {
	out := recoveryList{Entries: []recoveryEntry{}}
	listFD, err := openAt(trash, ".", unix.O_RDONLY|unix.O_DIRECTORY)
	if err != nil {
		return out, fsStatus(err)
	}
	directory := os.NewFile(uintptr(listFD), trashName)
	defer directory.Close()
	names, err := directory.Readdirnames(maxTrash + 1)
	if err != nil && !errors.Is(err, io.EOF) {
		return out, fsStatus(err)
	}
	// Limit even interrupted reservations so untrusted directories cannot expand work.
	if len(names) > maxTrash {
		return out, limit
	}
	out.slots = len(names)
	sort.Strings(names)
	for _, name := range names {
		if !validHex(name, 32) {
			return out, denied
		}
		slot, err := openPrivateDirectory(trash, name)
		if err != nil {
			return out, fsStatus(err)
		}
		item, itemErr := statAt(slot, trashPayload)
		if errors.Is(itemErr, unix.ENOENT) {
			referenced := len(protected) > 0 && protected[0][name]
			if reclaim && !referenced && reclaimEmptyReservation(trash, slot, name) {
				out.slots--
			}
			unix.Close(slot)
			continue
		}
		info, metaErr := readRecoveryMetadata(slot, name)
		unix.Close(slot)
		if itemErr != nil || metaErr != nil {
			return out, denied
		}
		entry := info.recoveryEntry
		if info.matchesStage(item) {
			entry.Reason = "pending"
		}
		out.Entries = append(out.Entries, entry)
	}
	if !fitsRecoveryList(out) {
		return out, limit
	}
	return out, ok
}

// Only a writer holding both locks may reclaim an empty preparation slot.
func reclaimEmptyReservation(trash, slot int, id string) bool {
	fd, err := openAt(slot, ".", unix.O_RDONLY|unix.O_DIRECTORY)
	if err != nil {
		return false
	}
	directory := os.NewFile(uintptr(fd), "")
	defer directory.Close()
	names, err := directory.Readdirnames(2)
	if (err != nil && !errors.Is(err, io.EOF)) || len(names) > 1 {
		return false
	}

	bound, err := statAt(trash, id)
	if err != nil || bound.Mode != unix.S_IFDIR|0700 || bound.Uid != uint32(os.Geteuid()) || !sameItem(slot, bound) {
		return false
	}
	if len(names) == 1 {
		if names[0] != trashMetadata {
			return false
		}
		metadata, err := statAt(slot, trashMetadata)
		if err != nil || !privateFile(metadata, 0600) {
			return false
		}
		if metadata.Size != 0 {
			if _, err := readRecoveryMetadata(slot, id); err != nil {
				return false
			}
		}
		current, err := statAt(slot, trashMetadata)
		if err != nil || !privateFile(current, 0600) || current.Dev != metadata.Dev ||
			current.Ino != metadata.Ino || current.Size != metadata.Size ||
			current.Ctim != metadata.Ctim || current.Mtim != metadata.Mtim {
			return false
		}
		if _, err := statAt(slot, trashPayload); !errors.Is(err, unix.ENOENT) {
			return false
		}
		if unix.Unlinkat(slot, trashMetadata, 0) != nil || unix.Fsync(slot) != nil {
			return false
		}
	}
	return unix.Unlinkat(trash, id, unix.AT_REMOVEDIR) == nil && unix.Fsync(trash) == nil
}

func fitsRecoveryList(list recoveryList) bool {
	body, err := json.Marshal(list)
	return err == nil && len(body)+5 <= maxFrame
}

func (f *filesystem) listTrash() (any, status) {
	trash, err := f.trashDirectory(false)
	if errors.Is(err, unix.ENOENT) {
		return recoveryList{Entries: []recoveryEntry{}}, ok
	}
	if err != nil {
		return nil, fsStatus(err)
	}
	defer unix.Close(trash)
	return readRecoveryList(trash, false)
}

func (f *filesystem) openRecovery(id string) (*recoveryRecord, status) {
	if !validHex(id, 32) {
		return nil, invalid
	}
	trash, err := f.trashDirectory(false)
	if err != nil {
		return nil, fsStatus(err)
	}
	slot, err := openPrivateDirectory(trash, id)
	if err != nil {
		unix.Close(trash)
		return nil, fsStatus(err)
	}
	info, err := readRecoveryMetadata(slot, id)
	if err != nil {
		unix.Close(slot)
		unix.Close(trash)
		return nil, fsStatus(err)
	}
	return &recoveryRecord{trash: trash, fd: slot, info: info}, ok
}

func (f *filesystem) readRecovery(id string, offset int) (any, status) {
	record, code := f.openRecovery(id)
	if code != ok {
		return nil, code
	}
	defer record.close()
	return f.readChunk(record.fd, trashPayload, path.Base(record.info.Path), "trash:"+id, offset)
}

func (f *filesystem) trash(target, operationID string, expected ...string) (any, status) {
	parent, name, err := f.parent(target)
	if err != nil {
		return nil, fsStatus(err)
	}
	defer unix.Close(parent)
	budget := maxTreeEntries
	if code := visitSafeTree(parent, name, &budget, 0, false); code != ok {
		return nil, code
	}
	info, err := statAt(parent, name)
	if err != nil {
		return nil, fsStatus(err)
	}
	before, code := itemRevision(parent, name)
	if code != ok {
		return nil, code
	}
	if len(expected) > 0 && before != expected[0] {
		return nil, conflict
	}
	record, code := f.reserveRecovery(target, describe(name, info).Kind, "deleted", nil)
	if code != ok {
		return nil, code
	}
	defer record.close()
	cp, code := f.prepareCheckpoint(checkpointMetadataRecord{checkpointEntry: checkpointEntry{ID: operationID, Path: target, Kind: record.info.Kind, RecoveryID: record.info.ID}, Operation: "trash", Before: before, Post: absentRevision})
	if code != ok {
		record.removeEmpty()
		return nil, code
	}
	defer cp.close()
	if f.checkpointInterrupted("before-publication") {
		return nil, uncertain
	}
	current, code := itemRevision(parent, name)
	if code != ok {
		return nil, code
	}
	if current != before {
		return nil, conflict
	}
	if err := unix.Renameat2(parent, name, record.fd, trashPayload, unix.RENAME_NOREPLACE); err != nil {
		record.removeEmpty()
		return nil, fsStatus(err)
	}
	receipt := recoveryReceipt{record.info.ID}
	if errors.Join(unix.Fsync(parent), unix.Fsync(record.fd)) != nil {
		return receipt, uncertain
	}
	return receipt, f.finishCheckpoint(cp)
}

func (f *filesystem) restore(id, operationID string) status {
	record, code := f.openRecovery(id)
	if code != ok {
		return code
	}
	defer record.close()
	parent, name, err := f.parent(record.info.Path)
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(parent)
	budget := maxTreeEntries
	if code = visitSafeTree(record.fd, trashPayload, &budget, 0, false); code != ok {
		return code
	}
	if _, err := statAt(parent, name); !errors.Is(err, unix.ENOENT) {
		if err != nil {
			return fsStatus(err)
		}
		return conflict
	}
	before, code := itemRevision(record.fd, trashPayload)
	if code != ok {
		return code
	}
	f.rollbackAction = true
	defer func() { f.rollbackAction = false }()
	return f.restoreCheckpoint(checkpointMetadataRecord{checkpointEntry: checkpointEntry{Path: record.info.Path, Kind: record.info.Kind, RecoveryID: id}}, operationID, before)
}

func (f *filesystem) emptyTrash(ids []string) (any, status) {
	result, code := f.listTrash()
	if code != ok {
		return nil, code
	}
	current := result.(recoveryList).Entries
	if len(current) != len(ids) {
		return nil, conflict
	}
	seen := make(map[string]bool, len(ids))
	for _, id := range ids {
		seen[id] = true
	}
	budget := maxTreeEntries
	for _, item := range current {
		if !seen[item.ID] {
			return nil, conflict
		}
		record, code := f.openRecovery(item.ID)
		if code != ok {
			return nil, code
		}
		code = visitSafeTree(record.fd, trashPayload, &budget, 0, false)
		record.close()
		if code != ok {
			return nil, code
		}
	}
	for _, item := range current {
		if referenced, code := f.recoveryReferenced(item.ID); code != ok {
			return nil, code
		} else if referenced {
			return nil, checkpointReferenced
		}
	}
	receipt := purgeReceipt{}
	budget = maxTreeEntries
	for _, item := range current {
		record, code := f.openRecovery(item.ID)
		if code != ok {
			return receipt, uncertain
		}
		code = visitSafeTree(record.fd, trashPayload, &budget, 0, true)
		clean := code == ok && unix.Fsync(record.fd) == nil && record.removeEmpty()
		record.close()
		if !clean {
			return receipt, uncertain
		}
		receipt.Count++
	}
	return receipt, ok
}

func visitSafeTree(parent int, name string, budget *int, depth int, remove bool) status {
	if *budget <= 0 || depth > maxTreeDepth {
		return limit
	}
	*budget--
	info, err := statAt(parent, name)
	if err != nil {
		return fsStatus(err)
	}
	if !supportedItem(info) {
		return denied
	}
	flags := 0
	if info.Mode&unix.S_IFMT == unix.S_IFDIR {
		flags = unix.AT_REMOVEDIR
		fd, err := openAt(parent, name, unix.O_RDONLY|unix.O_DIRECTORY)
		if err != nil {
			return fsStatus(err)
		}
		directory := os.NewFile(uintptr(fd), "")
		defer directory.Close()
		if !sameItem(fd, info) {
			return conflict
		}
		for {
			names, err := directory.Readdirnames(32)
			if err != nil && !errors.Is(err, io.EOF) {
				return fsStatus(err)
			}
			for _, child := range names {
				if id, reserved := strings.CutPrefix(child, stagePrefix); reserved {
					if !validHex(id, 32) {
						return denied
					}
					if *budget <= 0 {
						return limit
					}
					*budget--
					if code := reclaimAbandonedStage(fd, child); code != ok {
						return code
					}
					continue
				}
				if !validRelativePath(child) {
					return denied
				}
				if code := visitSafeTree(fd, child, budget, depth+1, remove); code != ok {
					return code
				}
			}
			if len(names) < 32 {
				break
			}
		}
		if remove && unix.Fsync(fd) != nil {
			return failed
		}
	}
	if remove {
		current, err := statAt(parent, name)
		if err != nil || current.Dev != info.Dev || current.Ino != info.Ino || current.Mode != info.Mode || !supportedItem(current) {
			return conflict
		}
		if err := unix.Unlinkat(parent, name, flags); err != nil {
			return fsStatus(err)
		}
	}
	return ok
}

func reclaimAbandonedStage(directory int, name string) status {
	// Empty directory stages are created by journaled directory creation.
	if info, err := statAt(directory, name); err == nil && info.Mode&unix.S_IFMT == unix.S_IFDIR {
		fd, err := openPrivateDirectory(directory, name)
		if err != nil {
			return fsStatus(err)
		}
		file := os.NewFile(uintptr(fd), "")
		defer file.Close()
		if err := unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err != nil {
			return fsStatus(err)
		}
		names, err := file.Readdirnames(1)
		if err != nil && err != io.EOF {
			return fsStatus(err)
		}
		if len(names) != 0 {
			return denied
		}
		current, err := statAt(directory, name)
		if err != nil || !sameItem(fd, current) {
			return conflict
		}
		if err := unix.Unlinkat(directory, name, unix.AT_REMOVEDIR); err != nil {
			return fsStatus(err)
		}
		if unix.Fsync(directory) != nil {
			return failed
		}
		return ok
	}
	fd, err := openPrivateFile(directory, name)
	if errors.Is(err, unix.ENOENT) {
		return ok
	}
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(fd)
	if err := unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err != nil {
		return fsStatus(err)
	}
	var opened unix.Stat_t
	current, err := statAt(directory, name)
	if err != nil || unix.Fstat(fd, &opened) != nil || !privateFile(opened, 0600) ||
		!privateFile(current, 0600) || opened.Size < 0 || opened.Size > maxFile ||
		current.Dev != opened.Dev || current.Ino != opened.Ino || current.Size != opened.Size {
		return denied
	}
	if err := unix.Unlinkat(directory, name, 0); err != nil {
		return fsStatus(err)
	}
	if unix.Fsync(directory) != nil {
		return failed
	}
	return ok
}

func sameItem(fd int, expected unix.Stat_t) bool {
	var checked unix.Stat_t
	return unix.Fstat(fd, &checked) == nil && checked.Dev == expected.Dev && checked.Ino == expected.Ino && checked.Mode == expected.Mode
}
