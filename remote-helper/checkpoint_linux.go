package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"sort"

	"golang.org/x/sys/unix"
)

const checkpointName = ".fusion-checkpoints"
const checkpointMetadata = "record.json"
const checkpointBeforeImage = "before-image"
const maxCheckpoints = 16

type checkpointEntry struct {
	ID          string `json:"id"`
	Path        string `json:"path"`
	Destination string `json:"destination,omitempty"`
	Kind        string `json:"kind"`
	Action      string `json:"action"`
	State       string `json:"state"`
	RecoveryID  string `json:"recoveryId,omitempty"`
}
type checkpointMetadataRecord struct {
	checkpointEntry
	Operation         string  `json:"operation"`
	Before            string  `json:"before"`
	BeforeExists      bool    `json:"beforeExists"`
	BeforeMode        *uint32 `json:"beforeMode"`
	Post              string  `json:"post"`
	BeforeImageSHA256 string  `json:"beforeImageSHA256,omitempty"`
}
type checkpointList struct {
	Entries []checkpointEntry `json:"entries"`
	Limit   int               `json:"limit"`
}
type checkpointPreview struct {
	Entry           checkpointEntry `json:"entry"`
	BeforeRevision  string          `json:"beforeRevision"`
	PostRevision    string          `json:"postRevision"`
	CurrentRevision string          `json:"currentRevision"`
	BeforeExists    bool            `json:"beforeExists"`
	CurrentExists   bool            `json:"currentExists"`
	Conflict        bool            `json:"conflict"`
}
type checkpointRecord struct {
	directory, fd int
	info          checkpointMetadataRecord
}

func (r *checkpointRecord) close() { unix.Close(r.fd); unix.Close(r.directory) }

func (f *filesystem) checkpointDirectory(create bool) (int, error) {
	if create {
		if err := unix.Mkdirat(f.root, checkpointName, 0700); err != nil && !errors.Is(err, unix.EEXIST) {
			return -1, err
		}
		root, err := openAt(f.root, ".", unix.O_RDONLY|unix.O_DIRECTORY)
		if err != nil {
			return -1, err
		}
		defer unix.Close(root)
		if err := unix.Fsync(root); err != nil {
			return -1, err
		}
	}
	return openPrivateDirectory(f.root, checkpointName)
}
func (r *checkpointRecord) write() error {
	// A leftover next.json was never published; preserve the last complete record.
	if info, err := statAt(r.fd, "next.json"); err == nil {
		if !privateFile(info, 0600) {
			return unix.EACCES
		}
		if err := unix.Unlinkat(r.fd, "next.json", 0); err != nil {
			return err
		}
	} else if !errors.Is(err, unix.ENOENT) {
		return err
	}
	fd, err := unix.Openat(r.fd, "next.json", unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return err
	}
	file := os.NewFile(uintptr(fd), "")
	err = json.NewEncoder(file).Encode(r.info)
	if err == nil {
		err = file.Sync()
	}
	err = errors.Join(err, file.Close())
	if err != nil {
		return err
	}
	if err = unix.Renameat2(r.fd, "next.json", r.fd, checkpointMetadata, 0); err != nil {
		return err
	}
	return errors.Join(unix.Fsync(r.fd), unix.Fsync(r.directory))
}
func (f *filesystem) openCheckpoint(id string) (*checkpointRecord, status) {
	if !validHex(id, 32) {
		return nil, invalid
	}
	directory, err := f.checkpointDirectory(false)
	if err != nil {
		return nil, fsStatus(err)
	}
	fd, err := openPrivateDirectory(directory, id)
	if err != nil {
		unix.Close(directory)
		return nil, fsStatus(err)
	}
	r := &checkpointRecord{directory: directory, fd: fd}
	meta, err := openPrivateFile(fd, checkpointMetadata)
	if err != nil {
		r.close()
		return nil, fsStatus(err)
	}
	file := os.NewFile(uintptr(meta), "")
	raw, err := io.ReadAll(io.LimitReader(file, maxPath*12+4097))
	file.Close()
	if err != nil || len(raw) > maxPath*12+4096 {
		r.close()
		return nil, denied
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&r.info) != nil {
		r.close()
		return nil, denied
	}
	m := r.info
	if _, err := decoder.Token(); err != io.EOF || m.ID != id || !validRelativePath(m.Path) ||
		(m.Kind != "file" && m.Kind != "directory") || (m.State != "prepared" && m.State != "committed" && m.State != "published" && m.State != "not-published" && m.State != "uncertain") ||
		!validHex(m.Before, 64) || !validHex(m.Post, 64) ||
		m.BeforeExists != (m.Before != absentRevision) || m.BeforeExists != (m.BeforeMode != nil) || (m.BeforeMode != nil && *m.BeforeMode > 07777) ||
		(m.Operation != "save" && m.Operation != "create" && m.Operation != "rename" && m.Operation != "trash" && m.Operation != "restore") ||
		(m.Action != m.Operation && m.Action != "rollback") ||
		(m.Operation == "rename" && !validRelativePath(m.Destination)) ||
		(m.Operation == "rename" && m.Kind == "file" && !validHex(m.BeforeImageSHA256, 64)) ||
		((m.Operation != "rename" || m.Kind != "file") && m.BeforeImageSHA256 != "") ||
		(m.Operation != "rename" && m.Destination != "") ||
		(m.RecoveryID != "" && !validHex(m.RecoveryID, 32)) ||
		((m.Operation == "trash" || m.Operation == "restore") && m.RecoveryID == "") {
		r.close()
		return nil, denied
	}
	return r, ok
}

// Directory revisions include the bounded complete tree, file identities, modes and bytes.
func treeRevision(parent int, name string, budget *int, bytesLeft *int, depth int) (string, status) {
	if *budget <= 0 || depth > maxTreeDepth {
		return "", limit
	}
	*budget--
	info, err := statAt(parent, name)
	if errors.Is(err, unix.ENOENT) {
		return absentRevision, ok
	}
	if err != nil {
		return "", fsStatus(err)
	}
	if !supportedItem(info) {
		return "", denied
	}
	if info.Mode&unix.S_IFMT == unix.S_IFREG {
		if info.Size > int64(*bytesLeft) {
			return "", limit
		}
		data, info, sum, code := readFile(parent, name)
		if code != ok {
			return "", code
		}
		*bytesLeft -= len(data)
		return revision(info, sum), ok
	}
	fd, err := openAt(parent, name, unix.O_RDONLY|unix.O_DIRECTORY)
	if err != nil {
		return "", fsStatus(err)
	}
	dir := os.NewFile(uintptr(fd), "")
	defer dir.Close()
	if !sameItem(fd, info) {
		return "", conflict
	}
	names, err := dir.Readdirnames(*budget + 1)
	if err != nil && err != io.EOF {
		return "", fsStatus(err)
	}
	if len(names) > *budget {
		return "", limit
	}
	sort.Strings(names)
	digest := sha256.New()
	for _, child := range names {
		if !validRelativePath(child) {
			return "", denied
		}
		childRevision, code := treeRevision(fd, child, budget, bytesLeft, depth+1)
		if code != ok {
			return "", code
		}
		fmt.Fprintf(digest, "%d:%s:%s;", len(child), child, childRevision)
	}
	current, err := statAt(parent, name)
	var after unix.Stat_t
	if err != nil || !sameItem(fd, current) || unix.Fstat(fd, &after) != nil || after.Mtim != info.Mtim || after.Ctim != info.Ctim {
		return "", conflict
	}
	return revision(info, [sha256.Size]byte(digest.Sum(nil))), ok
}
func itemRevision(parent int, name string) (string, status) {
	budget, bytesLeft := maxTreeEntries, maxFile
	return treeRevision(parent, name, &budget, &bytesLeft, 0)
}
func (f *filesystem) currentCheckpoint(m checkpointMetadataRecord) (string, status) {
	name := m.Path
	if m.Operation == "rename" {
		name = m.Destination
	}
	return itemRevision(f.root, name)
}
func (f *filesystem) checkpointState(m checkpointMetadataRecord) (string, status) {
	if m.State != "prepared" {
		return m.State, ok
	}
	current, code := f.currentCheckpoint(m)
	if code != ok {
		return "uncertain", ok
	}
	if m.Operation == "rename" {
		source, code := itemRevision(f.root, m.Path)
		if code != ok {
			return "uncertain", ok
		}
		if source == absentRevision && current == m.Post {
			return "published", ok
		}
		if source == m.Before && current == absentRevision {
			return "not-published", ok
		}
		return "uncertain", ok
	}
	if current == m.Post {
		if m.RecoveryID != "" && m.Operation != "restore" {
			record, code := f.openRecovery(m.RecoveryID)
			if code != ok {
				return "uncertain", ok
			}
			retained, code := itemRevision(record.fd, trashPayload)
			record.close()
			if code != ok || retained != m.Before {
				return "uncertain", ok
			}
		}
		return "published", ok
	}
	if current == m.Before {
		return "not-published", ok
	}
	return "uncertain", ok
}
func (f *filesystem) checkpointEntries() (checkpointList, status) {
	out := checkpointList{Entries: []checkpointEntry{}, Limit: maxCheckpoints}
	dir, err := f.checkpointDirectory(false)
	if errors.Is(err, unix.ENOENT) {
		return out, ok
	}
	if err != nil {
		return out, fsStatus(err)
	}
	file := os.NewFile(uintptr(dir), "")
	defer file.Close()
	names, err := file.Readdirnames(maxCheckpoints + 1)
	if err != nil && err != io.EOF {
		return out, fsStatus(err)
	}
	if len(names) > maxCheckpoints {
		return out, checkpointLimit
	}
	sort.Strings(names)
	for _, id := range names {
		r, code := f.openCheckpoint(id)
		if code != ok {
			if code == missing && reclaimCheckpointReservation(dir, id) {
				continue
			}
			return out, code
		}
		entry := r.info.checkpointEntry
		entry.State, code = f.reconcileCheckpoint(r)
		r.close()
		if code != ok {
			return out, code
		}
		out.Entries = append(out.Entries, entry)
	}
	if !fitsCheckpointList(out) {
		return out, checkpointLimit
	}
	return out, ok
}
func fitsCheckpointList(out checkpointList) bool {
	raw, err := json.Marshal(out)
	return err == nil && len(raw)+5 <= maxFrame
}
func (f *filesystem) prepareCheckpoint(m checkpointMetadataRecord) (*checkpointRecord, status) {
	if !validHex(m.ID, 32) {
		return nil, invalid
	}
	out, code := f.checkpointEntries()
	if code != ok {
		return nil, code
	}
	for _, entry := range out.Entries {
		if entry.ID == m.ID {
			return nil, conflict
		}
	}
	if len(out.Entries) >= maxCheckpoints {
		return nil, checkpointLimit
	}
	m.BeforeExists = m.Before != absentRevision
	if m.BeforeExists {
		info, err := statAt(f.root, m.Path)
		if err != nil {
			return nil, fsStatus(err)
		}
		observed, code := itemRevision(f.root, m.Path)
		if code != ok {
			return nil, code
		}
		if observed != m.Before {
			return nil, conflict
		}
		mode := info.Mode & 07777
		m.BeforeMode = &mode
	}
	m.State = "prepared"
	if f.rollbackAction {
		m.Action = "rollback"
	} else {
		m.Action = m.Operation
	}
	candidate := m.checkpointEntry
	candidate.State = "not-published"
	out.Entries = append(out.Entries, candidate)
	if !fitsCheckpointList(out) {
		return nil, checkpointLimit
	}
	dir, err := f.checkpointDirectory(true)
	if err != nil {
		return nil, fsStatus(err)
	}
	if err = unix.Mkdirat(dir, m.ID, 0700); err != nil {
		unix.Close(dir)
		return nil, fsStatus(err)
	}
	fd, err := openPrivateDirectory(dir, m.ID)
	if err != nil {
		unix.Close(dir)
		return nil, fsStatus(err)
	}
	r := &checkpointRecord{directory: dir, fd: fd, info: m}
	if m.Operation == "rename" && m.Kind == "file" {
		data, info, sum, code := readFile(f.root, m.Path)
		if code != ok || revision(info, sum) != m.Before {
			r.close()
			if code != ok {
				return nil, code
			}
			return nil, conflict
		}
		mode := info.Mode & 07777
		r.info.BeforeMode = &mode
		r.info.BeforeImageSHA256 = hexDigest(sum)
		imageFD, err := unix.Openat(fd, checkpointBeforeImage, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
		if err != nil {
			r.close()
			return nil, fsStatus(err)
		}
		image := os.NewFile(uintptr(imageFD), "")
		count, writeErr := image.Write(data)
		err = writeErr
		if err == nil && count != len(data) {
			err = io.ErrShortWrite
		}
		if err == nil {
			err = image.Sync()
		}
		err = errors.Join(err, image.Close())
		if err != nil {
			r.close()
			return nil, fsStatus(err)
		}
	}
	if err = r.write(); err != nil {
		r.close()
		return nil, fsStatus(err)
	}
	return r, ok
}
func (f *filesystem) checkpointInterrupted(point string) bool {
	return f.checkpointFault != nil && f.checkpointFault(point)
}
func (f *filesystem) finishCheckpoint(r *checkpointRecord) status {
	if f.checkpointInterrupted("after-publication") {
		return uncertain
	}
	if r.info.Operation != "save" {
		state, _ := f.checkpointState(r.info)
		if state != "published" {
			return uncertain
		}
	}
	r.info.State = "committed"
	if r.write() != nil {
		return uncertain
	}
	return ok
}
func (f *filesystem) previewCheckpoint(id string) (any, status) {
	r, code := f.openCheckpoint(id)
	if code != ok {
		return nil, code
	}
	defer r.close()
	m := r.info
	entry := m.checkpointEntry
	entry.State, code = f.reconcileCheckpoint(r)
	if code != ok {
		return nil, code
	}
	current, code := f.currentCheckpoint(m)
	if code != ok {
		return nil, code
	}
	before := m.Before
	published := entry.State == "committed" || entry.State == "published"
	if !published {
		before = absentRevision
	}
	if published && m.RecoveryID != "" && m.Operation != "restore" {
		record, code := f.openRecovery(m.RecoveryID)
		if code != ok {
			return nil, code
		}
		before, code = itemRevision(record.fd, trashPayload)
		record.close()
		if code != ok {
			return nil, code
		}
	}
	conflictNow := current != m.Post || (entry.State != "committed" && entry.State != "published")
	if m.Operation == "rename" {
		source, code := itemRevision(f.root, m.Path)
		if code != ok {
			return nil, code
		}
		conflictNow = conflictNow || source != absentRevision
	}
	return checkpointPreview{entry, before, m.Post, current, before != absentRevision, current != absentRevision, conflictNow}, ok
}
func (f *filesystem) readCheckpoint(req request) (any, status) {
	r, code := f.openCheckpoint(req.id)
	if code != ok {
		return nil, code
	}
	defer r.close()
	m := r.info
	if m.Kind != "file" {
		return nil, denied
	}
	key := "checkpoint:" + req.id + ":" + req.image
	state, code := f.reconcileCheckpoint(r)
	if code != ok {
		return nil, code
	}
	if req.image == "before" && (m.Before == absentRevision || (state != "committed" && state != "published")) {
		return nil, missing
	}
	if req.image == "before" && m.Operation == "rename" {
		fd, err := openPrivateFile(r.fd, checkpointBeforeImage)
		if err != nil {
			return nil, fsStatus(err)
		}
		unix.Close(fd)
		value, code := f.readChunk(r.fd, checkpointBeforeImage, path.Base(m.Path), key, req.offset)
		if code != ok {
			return nil, code
		}
		image := value.(content)
		if image.SHA256 != m.BeforeImageSHA256 {
			f.read = nil
			return nil, conflict
		}
		image.Revision = m.Before
		image.Entry.Mode = *m.BeforeMode
		return image, ok
	}
	if req.image == "before" && m.RecoveryID != "" && m.Operation != "restore" {
		record, code := f.openRecovery(m.RecoveryID)
		if code != ok {
			return nil, code
		}
		defer record.close()
		return f.readChunk(record.fd, trashPayload, path.Base(m.Path), key, req.offset)
	}
	if req.image != "before" && req.image != "current" {
		return nil, invalid
	}
	name := m.Path
	if m.Operation == "rename" {
		name = m.Destination
	}
	return f.readChunk(f.root, name, path.Base(name), key, req.offset)
}
func (f *filesystem) recoveryReferenced(id string) (bool, status) {
	out, code := f.checkpointEntries()
	if code != ok {
		return false, code
	}
	for _, entry := range out.Entries {
		if entry.RecoveryID == id {
			return true, ok
		}
	}
	return false, ok
}
func (f *filesystem) purgeCheckpoint(id string) (any, status) {
	r, code := f.openCheckpoint(id)
	if code != ok {
		return nil, code
	}
	defer r.close()
	// Purging the named checkpoint never implicitly destroys retained Trash inodes.
	if err := unix.Unlinkat(r.fd, checkpointMetadata, 0); err != nil {
		return nil, fsStatus(err)
	}
	if err := unix.Unlinkat(r.fd, checkpointBeforeImage, 0); err != nil && !errors.Is(err, unix.ENOENT) {
		return nil, uncertain
	}
	if err := unix.Unlinkat(r.fd, "next.json", 0); err != nil && !errors.Is(err, unix.ENOENT) {
		return nil, uncertain
	}
	if errors.Join(unix.Fsync(r.fd), unix.Unlinkat(r.directory, id, unix.AT_REMOVEDIR), unix.Fsync(r.directory)) != nil {
		return nil, uncertain
	}
	return nil, ok
}

func (f *filesystem) rollbackCheckpoint(req request) (any, status) {
	if !validHex(req.operationID, 32) || !validHex(req.expectedBefore, 64) {
		return nil, invalid
	}
	value, code := f.previewCheckpoint(req.id)
	if code != ok {
		return nil, code
	}
	preview := value.(checkpointPreview)
	if preview.Conflict || preview.BeforeRevision != req.expectedBefore {
		return nil, conflict
	}
	r, code := f.openCheckpoint(req.id)
	if code != ok {
		return nil, code
	}
	m := r.info
	r.close()
	f.rollbackAction = true
	defer func() { f.rollbackAction = false }()
	switch m.Operation {
	case "rename":
		code = f.rename(m.Destination, m.Path, req.operationID, preview.CurrentRevision)
	case "restore":
		code = f.returnToRecovery(m, req.operationID)
	case "create":
		_, code = f.trash(m.Path, req.operationID, preview.CurrentRevision)
	case "trash":
		code = f.restoreCheckpoint(m, req.operationID, req.expectedBefore)
	case "save":
		if m.Before == absentRevision {
			_, code = f.trash(m.Path, req.operationID, preview.CurrentRevision)
			break
		}
		record, openCode := f.openRecovery(m.RecoveryID)
		if openCode != ok {
			return nil, openCode
		}
		data, info, sum, readCode := readFile(record.fd, trashPayload)
		record.close()
		if readCode != ok {
			return nil, readCode
		}
		if revision(info, sum) != req.expectedBefore {
			return nil, conflict
		}
		upload := request{path: m.Path, expected: preview.CurrentRevision, size: len(data), sha256: hexDigest(sum), operationID: req.operationID}
		if code = f.beginWrite(upload); code != ok {
			return nil, code
		}
		originalMode := info.Mode & 0777
		f.stage.rollbackMode = &originalMode
		f.stage.rollbackRecoveryID = m.RecoveryID
		f.stage.rollbackBefore = req.expectedBefore
		for offset := 0; offset < len(data); offset += maxRead {
			if code = f.appendWrite(offset, data[offset:min(offset+maxRead, len(data))]); code != ok {
				return nil, code
			}
		}
		result, saveCode := f.commitWrite(unix.Renameat2)
		code = saveCode
		if receipt, exists := result.(editReceipt); exists && receipt.Outcome != "saved" {
			code = uncertain
		}
	}
	if code != ok {
		return nil, code
	}
	return map[string]string{"checkpointId": req.operationID}, ok
}
func (f *filesystem) restoreCheckpoint(m checkpointMetadataRecord, id, expected string) status {
	record, code := f.openRecovery(m.RecoveryID)
	if code != ok {
		return code
	}
	defer record.close()
	current, code := itemRevision(record.fd, trashPayload)
	if code != ok {
		return code
	}
	if current != expected {
		return conflict
	}
	parent, name, err := f.parent(m.Path)
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(parent)
	if _, err := statAt(parent, name); !errors.Is(err, unix.ENOENT) {
		if err != nil {
			return fsStatus(err)
		}
		return conflict
	}
	cp, code := f.prepareCheckpoint(checkpointMetadataRecord{checkpointEntry: checkpointEntry{ID: id, Path: m.Path, Kind: m.Kind, RecoveryID: m.RecoveryID}, Operation: "restore", Before: absentRevision, Post: expected})
	if code != ok {
		return code
	}
	defer cp.close()
	if f.checkpointInterrupted("before-publication") {
		return uncertain
	}
	current, code = itemRevision(record.fd, trashPayload)
	if code != ok {
		return code
	}
	if current != expected {
		return conflict
	}
	if err = unix.Renameat2(record.fd, trashPayload, parent, name, unix.RENAME_NOREPLACE); err != nil {
		return fsStatus(err)
	}
	if errors.Join(unix.Fsync(record.fd), unix.Fsync(parent)) != nil {
		return uncertain
	}
	return f.finishCheckpoint(cp)
}

func (f *filesystem) returnToRecovery(m checkpointMetadataRecord, id string) status {
	record, code := f.openRecovery(m.RecoveryID)
	if code != ok {
		return code
	}
	defer record.close()
	if _, err := statAt(record.fd, trashPayload); !errors.Is(err, unix.ENOENT) {
		if err != nil {
			return fsStatus(err)
		}
		return conflict
	}
	parent, name, err := f.parent(m.Path)
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(parent)
	before, code := itemRevision(parent, name)
	if code != ok {
		return code
	}
	if before != m.Post {
		return conflict
	}
	cp, code := f.prepareCheckpoint(checkpointMetadataRecord{checkpointEntry: checkpointEntry{ID: id, Path: m.Path, Kind: m.Kind, RecoveryID: m.RecoveryID}, Operation: "trash", Before: before, Post: absentRevision})
	if code != ok {
		return code
	}
	defer cp.close()
	if f.checkpointInterrupted("before-publication") {
		return uncertain
	}
	current, code := itemRevision(parent, name)
	if code != ok {
		return code
	}
	if current != before {
		return conflict
	}
	if err = unix.Renameat2(parent, name, record.fd, trashPayload, unix.RENAME_NOREPLACE); err != nil {
		return fsStatus(err)
	}
	if errors.Join(unix.Fsync(parent), unix.Fsync(record.fd)) != nil {
		return uncertain
	}
	return f.finishCheckpoint(cp)
}

func (f *filesystem) reconcileCheckpoint(r *checkpointRecord) (string, status) {
	state, code := f.checkpointState(r.info)
	if code != ok {
		return state, code
	}
	if r.info.State == "prepared" {
		r.info.State = state
		if r.write() != nil {
			return "uncertain", uncertain
		}
	}
	return state, ok
}

// No publication can precede record.json; its absence also identifies interrupted named purge.
func reclaimCheckpointReservation(directory int, id string) bool {
	if !validHex(id, 32) {
		return false
	}
	fd, err := openPrivateDirectory(directory, id)
	if err != nil {
		return false
	}
	file := os.NewFile(uintptr(fd), "")
	defer file.Close()
	names, err := file.Readdirnames(3)
	if (err != nil && err != io.EOF) || len(names) > 2 {
		return false
	}
	if _, err := statAt(fd, checkpointMetadata); !errors.Is(err, unix.ENOENT) {
		return false
	}
	bound, err := statAt(directory, id)
	if err != nil || !sameItem(fd, bound) {
		return false
	}
	for _, name := range names {
		if name != "next.json" && name != checkpointBeforeImage {
			return false
		}
		info, err := statAt(fd, name)
		if err != nil || !privateFile(info, 0600) || info.Size < 0 || (name == checkpointBeforeImage && info.Size > maxFile) {
			return false
		}
	}
	for _, name := range names {
		if unix.Unlinkat(fd, name, 0) != nil {
			return false
		}
	}
	return unix.Fsync(fd) == nil && unix.Unlinkat(directory, id, unix.AT_REMOVEDIR) == nil && unix.Fsync(directory) == nil
}
