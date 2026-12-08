package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"io"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const transactionDirectory = ".fusion-transactions"

type transactionUpload struct {
	id       string
	changes  []transactionChange
	data     [][]byte
	modes    []uint32
	expected []string
	undoOf   string
}

type transactionImage struct {
	Change    transactionChange `json:"change"`
	Stage     string            `json:"stage"`
	Before    string            `json:"before"`
	Post      string            `json:"post"`
	Mode      uint32            `json:"mode"`
	ParentDev uint64            `json:"parentDev"`
	ParentIno uint64            `json:"parentIno"`
	BeforeIno uint64            `json:"beforeIno"`
	PostIno   uint64            `json:"postIno"`
}

type transactionJournal struct {
	ID             string             `json:"id"`
	Created        int64              `json:"created,omitempty"`
	UndoReconciled bool               `json:"undoReconciled,omitempty"`
	State          string             `json:"state"`
	UndoOf         string             `json:"undoOf,omitempty"`
	Retained       bool               `json:"retained"`
	Files          []transactionImage `json:"files"`
}

type transactionRecord struct {
	directory int
	fd        int
	info      transactionJournal
}

func (r *transactionRecord) close() { unix.Close(r.fd); unix.Close(r.directory) }

func (r *transactionRecord) receipt(files bool) transactionReceipt {
	out := transactionReceipt{ID: r.info.ID, State: r.info.State, UndoAvailable: r.info.State == "committed" && r.info.UndoOf == ""}
	if files {
		out.Files = make([]transactionFileResult, 0, len(r.info.Files))
		for _, item := range r.info.Files {
			file := transactionFileResult{Path: item.Change.Path, Kind: item.Change.Kind, SHA256: item.Change.SHA256}
			if r.info.State == "undone" {
				file.SHA256 = item.Change.ExpectedSHA256
				if file.Kind == "create" {
					file.Kind = "delete"
				} else if file.Kind == "delete" {
					file.Kind = "create"
				}
			}
			out.Files = append(out.Files, file)
		}
	}
	return out
}

func (r *transactionRecord) write() error {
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
	if err := unix.Renameat2(r.fd, "next.json", r.fd, checkpointMetadata, 0); err != nil {
		return err
	}
	return errors.Join(unix.Fsync(r.fd), unix.Fsync(r.directory))
}

func (f *filesystem) openTransactionDirectory(create bool) (int, error) {
	if create {
		if err := unix.Mkdirat(f.root, transactionDirectory, 0700); err != nil && !errors.Is(err, unix.EEXIST) {
			return -1, err
		}
		fd, err := openAt(f.root, ".", unix.O_RDONLY|unix.O_DIRECTORY)
		if err != nil {
			return -1, err
		}
		err = unix.Fsync(fd)
		unix.Close(fd)
		if err != nil {
			return -1, err
		}
	}
	return openPrivateDirectory(f.root, transactionDirectory)
}

func (f *filesystem) transactionIDs(create bool) ([]string, status) {
	fd, err := f.openTransactionDirectory(create)
	if errors.Is(err, unix.ENOENT) && !create {
		return nil, ok
	}
	if err != nil {
		return nil, fsStatus(err)
	}
	dir := os.NewFile(uintptr(fd), "")
	defer dir.Close()
	ids := make([]string, 0, maxTransactions)
	for examined := 0; ; {
		names, err := dir.Readdirnames(maxTransactions * 2)
		if err != nil && err != io.EOF {
			return nil, failed
		}
		for _, name := range names {
			examined++
			if examined > maxTransactionRecords*2 {
				return nil, checkpointLimit
			}
			if id, purging := strings.CutPrefix(name, ".purging-"); purging && validHex(id, 32) {
				if code := f.finishTransactionPurge(id); code != ok {
					return nil, code
				}
				continue
			}
			if id, preparing := strings.CutPrefix(name, ".preparing-"); preparing && validHex(id, 32) {
				if code := f.reclaimTransactionPreparation(id); code != ok {
					return nil, code
				}
				continue
			}
			if !validHex(name, 32) {
				return nil, denied
			}
			ids = append(ids, name)
			if len(ids) > maxTransactionRecords {
				return nil, checkpointLimit
			}
		}
		if len(names) < maxTransactions*2 {
			break
		}
	}
	sort.Strings(ids)
	return ids, ok
}

func (f *filesystem) openTransaction(id string) (*transactionRecord, status) {
	return f.openTransactionSlot(id, id)
}

func (f *filesystem) openTransactionSlot(id, slot string) (*transactionRecord, status) {
	if !validHex(id, 32) {
		return nil, invalid
	}
	dir, err := f.openTransactionDirectory(false)
	if err != nil {
		return nil, fsStatus(err)
	}
	fd, err := openPrivateDirectory(dir, slot)
	if err != nil {
		unix.Close(dir)
		return nil, fsStatus(err)
	}
	r := &transactionRecord{directory: dir, fd: fd}
	meta, err := openPrivateFile(fd, checkpointMetadata)
	if err != nil {
		r.close()
		return nil, fsStatus(err)
	}
	file := os.NewFile(uintptr(meta), "")
	raw, err := io.ReadAll(io.LimitReader(file, maxFrame*2+1))
	var metadata unix.Stat_t
	statErr := unix.Fstat(meta, &metadata)
	file.Close()
	if err != nil || statErr != nil || len(raw) > maxFrame*2 || !uniqueTransactionJSON(raw) {
		r.close()
		return nil, denied
	}
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if d.Decode(&r.info) != nil {
		r.close()
		return nil, denied
	}
	if _, err := d.Token(); err != io.EOF {
		r.close()
		return nil, denied
	}
	if r.info.Created == 0 {
		r.info.Created = metadata.Mtim.Sec*1e9 + metadata.Mtim.Nsec
	}
	m := r.info
	changes := make([]transactionChange, len(m.Files))
	valid := m.Created >= 0 && (!m.UndoReconciled || m.UndoOf != "") && m.ID == id && (m.State == "prepared" || m.State == "committed" || m.State == "rolled-back" || m.State == "uncertain" || m.State == "undone" || slot == ".preparing-"+id && m.State == "discarding") && (m.UndoOf == "" || validHex(m.UndoOf, 32) && m.UndoOf != id)
	for i, item := range m.Files {
		changes[i] = item.Change
		valid = valid && item.Stage == transactionStage(id, i) && validHex(item.Before, 64) && validHex(item.Post, 64) && item.Mode <= 0777 && item.ParentIno != 0
		valid = valid && (item.Before == absentRevision) == (item.Change.Kind == "create") && (item.Post == absentRevision) == (item.Change.Kind == "delete")
		valid = valid && (item.BeforeIno == 0) == (item.Change.Kind == "create") && (item.PostIno == 0) == (item.Change.Kind == "delete")
	}
	if !valid || !validTransactionChanges(changes) {
		r.close()
		return nil, denied
	}
	return r, ok
}

func uniqueTransactionJSON(raw []byte) bool {
	d := json.NewDecoder(bytes.NewReader(raw))
	var value func(int) bool
	value = func(depth int) bool {
		if depth > 6 {
			return false
		}
		token, err := d.Token()
		if err != nil {
			return false
		}
		switch token {
		case json.Delim('{'):
			seen := make(map[string]bool)
			for d.More() {
				key, err := d.Token()
				name, ok := key.(string)
				if err != nil || !ok || seen[name] {
					return false
				}
				seen[name] = true
				if !value(depth + 1) {
					return false
				}
			}
			end, err := d.Token()
			return err == nil && end == json.Delim('}')
		case json.Delim('['):
			for d.More() {
				if !value(depth + 1) {
					return false
				}
			}
			end, err := d.Token()
			return err == nil && end == json.Delim(']')
		default:
			_, delimiter := token.(json.Delim)
			return !delimiter && token != nil
		}
	}
	if !value(0) {
		return false
	}
	_, err := d.Token()
	return err == io.EOF
}

func transactionStage(id string, index int) string {
	return stagePrefix + "txn-" + id + "-" + strconv.Itoa(index)
}
func transactionBefore(index int) string     { return "before-" + strconv.Itoa(index) }
func transactionUploadName(index int) string { return "upload-" + strconv.Itoa(index) }

func (f *filesystem) reclaimTransactionPreparation(id string) status {
	slot := ".preparing-" + id
	r, code := f.openTransactionSlot(id, slot)
	if code != ok && code != missing {
		return code
	}
	if code == ok {
		defer r.close()
		if r.info.State != "prepared" && r.info.State != "discarding" {
			return denied
		}
		if r.info.State == "prepared" {
			for i, item := range r.info.Files {
				if item.Change.Kind == "delete" {
					continue
				}
				upload := transactionUploadName(i)
				current, code := transactionRevision(r.fd, upload)
				if code != ok {
					return code
				}
				if current == item.Post {
					continue
				}
				if current != absentRevision {
					return uncertain
				}
				parent, _, code := f.transactionParent(item)
				if code != ok {
					return uncertain
				}
				current, code = transactionRevision(parent, item.Stage)
				if code != ok || current != item.Post || !f.transactionParentStillBound(item) {
					unix.Close(parent)
					return uncertain
				}
				err := unix.Renameat2(parent, item.Stage, r.fd, upload, unix.RENAME_NOREPLACE)
				if err == nil {
					err = errors.Join(unix.Fsync(parent), unix.Fsync(r.fd))
				}
				unix.Close(parent)
				current, code = transactionRevision(r.fd, upload)
				if err != nil || code != ok || current != item.Post {
					return uncertain
				}
			}
			r.info.State = "discarding"
			if r.write() != nil {
				return uncertain
			}
		}
	}
	directory, err := f.openTransactionDirectory(false)
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(directory)
	fd, err := openPrivateDirectory(directory, slot)
	if err != nil {
		return fsStatus(err)
	}
	file := os.NewFile(uintptr(fd), "")
	defer file.Close()
	names, err := file.Readdirnames(maxTransactionFiles*2 + 3)
	if err != nil && err != io.EOF || len(names) > maxTransactionFiles*2+2 {
		return denied
	}
	infos := make(map[string]unix.Stat_t, len(names))
	for _, name := range names {
		private := name == checkpointMetadata || name == "next.json"
		known := private
		for i := 0; i < maxTransactionFiles; i++ {
			if name == transactionBefore(i) {
				known, private = true, true
			}
			if name == transactionUploadName(i) {
				known = true
			}
		}
		info, err := statAt(fd, name)
		if !known || err != nil || !supportedItem(info) || info.Mode&unix.S_IFMT != unix.S_IFREG || info.Uid != uint32(os.Geteuid()) || info.Size < 0 || info.Size > maxFile || private && !privateFile(info, 0600) {
			return denied
		}
		infos[name] = info
	}
	for _, name := range names {
		bound, err := statAt(directory, slot)
		current, currentErr := statAt(fd, name)
		before := infos[name]
		if err != nil || !sameItem(fd, bound) || currentErr != nil || current.Dev != before.Dev || current.Ino != before.Ino || current.Ctim != before.Ctim || current.Mtim != before.Mtim {
			return uncertain
		}
		if err := unix.Unlinkat(fd, name, 0); err != nil {
			return fsStatus(err)
		}
	}
	bound, err := statAt(directory, slot)
	if err != nil || !sameItem(fd, bound) || unix.Fsync(fd) != nil {
		return uncertain
	}
	if err := unix.Unlinkat(directory, slot, unix.AT_REMOVEDIR); err != nil {
		return fsStatus(err)
	}
	if unix.Fsync(directory) != nil {
		return uncertain
	}
	return ok
}

func (f *filesystem) transactionParentStillBound(item transactionImage) bool {
	parent, _, code := f.transactionParent(item)
	if code != ok {
		return false
	}
	unix.Close(parent)
	return true
}

func (f *filesystem) transactionAccess(op byte, req request) (any, status) {
	switch op {
	case beginTransactionOp:
		if f.transaction != nil || f.stage != nil || !validHex(req.operationID, 32) || !validTransactionChanges(req.changes) {
			return nil, invalid
		}
		ids, code := f.transactionIDs(true)
		if code != ok {
			return nil, code
		}
		if len(ids) >= maxTransactionRecords {
			return nil, checkpointLimit
		}
		for _, id := range ids {
			if id == req.operationID {
				return nil, conflict
			}
		}
		f.transaction = &transactionUpload{id: req.operationID, changes: append([]transactionChange(nil), req.changes...), data: make([][]byte, len(req.changes))}
		return nil, ok
	case transactionChunkOp:
		u := f.transaction
		if u == nil || req.index < 0 || req.index >= len(u.changes) || req.offset != len(u.data[req.index]) || len(req.data) == 0 || len(req.data) > maxRead || len(req.data) > u.changes[req.index].Size-req.offset {
			return nil, invalid
		}
		u.data[req.index] = append(u.data[req.index], req.data...)
		return nil, ok
	case commitTransactionOp:
		u := f.transaction
		f.transaction = nil
		if u == nil {
			return nil, invalid
		}
		return f.commitTransaction(u)
	case undoTransactionOp:
		return f.undoTransaction(req)
	case recoverTransactionsOp:
		return f.recoverTransactions()
	}
	return nil, unsupported
}

func transactionConflict(id, name string) (any, status) {
	return transactionReceipt{ID: id, State: "conflict", StalePath: name}, conflict
}

func (f *filesystem) transactionParent(item transactionImage) (int, string, status) {
	fd, name, err := f.parent(item.Change.Path)
	if err != nil {
		return -1, "", fsStatus(err)
	}
	var info unix.Stat_t
	if unix.Fstat(fd, &info) != nil || uint64(info.Dev) != item.ParentDev || info.Ino != item.ParentIno {
		unix.Close(fd)
		return -1, "", conflict
	}
	return fd, name, ok
}

func transactionRevision(parent int, name string) (string, status) {
	_, info, sum, code := readFile(parent, name)
	if code == missing {
		return absentRevision, ok
	}
	if code != ok {
		return "", code
	}
	return revision(info, sum), ok
}

func (f *filesystem) transactionPoint(point string, index int) bool {
	return f.transactionFault != nil && f.transactionFault(point, index)
}

func writeTransactionFile(dir int, name string, data []byte, mode uint32) (unix.Stat_t, error) {
	var info unix.Stat_t
	fd, err := unix.Openat(dir, name, unix.O_RDWR|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return info, err
	}
	file := os.NewFile(uintptr(fd), "")
	defer file.Close()
	if n, err := file.Write(data); err != nil || n != len(data) {
		return info, errors.Join(err, io.ErrShortWrite)
	}
	if err := unix.Fchmod(fd, mode); err != nil {
		return info, err
	}
	if err := file.Sync(); err != nil {
		return info, err
	}
	if err := unix.Fstat(fd, &info); err != nil {
		return info, err
	}
	return info, unix.Fsync(dir)
}

func (f *filesystem) commitTransaction(u *transactionUpload) (body any, result status) {
	// Recovery prunes after visiting its full snapshot; direct apply/rollback prunes on return.
	defer func() {
		receipt, valid := body.(transactionReceipt)
		if result == ok && valid && (receipt.State == "committed" || receipt.State == "rolled-back") {
			if f.pruneTransactions() != ok {
				receipt.State, receipt.UndoAvailable = "uncertain", false
				body, result = receipt, uncertain
			}
		}
	}()
	if !validHex(u.id, 32) || !validTransactionChanges(u.changes) || len(u.data) != len(u.changes) {
		return nil, invalid
	}
	ids, code := f.transactionIDs(true)
	if code != ok {
		return nil, code
	}
	if len(ids) >= maxTransactionRecords {
		return nil, checkpointLimit
	}
	for _, id := range ids {
		if id == u.id {
			return nil, conflict
		}
	}
	created := time.Now().UnixNano()
	for _, id := range ids {
		old, code := f.openTransaction(id)
		if code != ok {
			return nil, code
		}
		if old.info.Created >= created {
			created = old.info.Created + 1
		}
		old.close()
	}
	m := transactionJournal{ID: u.id, Created: created, State: "prepared", UndoOf: u.undoOf, Files: make([]transactionImage, len(u.changes))}
	before := make([][]byte, len(u.changes))
	beforeBytes := 0
	// Read and validate every expected base before creating any publishable stage.
	for i, c := range u.changes {
		if len(u.data[i]) != c.Size || c.Kind != "delete" && hexDigest(sha256.Sum256(u.data[i])) != c.SHA256 {
			return nil, invalid
		}
		parent, name, err := f.parent(c.Path)
		if err != nil {
			return nil, fsStatus(err)
		}
		var parentInfo unix.Stat_t
		if unix.Fstat(parent, &parentInfo) != nil {
			unix.Close(parent)
			return nil, failed
		}
		data, info, sum, code := readFile(parent, name)
		unix.Close(parent)
		item := transactionImage{Change: c, Stage: transactionStage(u.id, i), Before: absentRevision, Post: absentRevision, Mode: 0600, ParentDev: uint64(parentInfo.Dev), ParentIno: parentInfo.Ino}
		if c.Kind == "create" {
			if code != missing {
				if code == ok {
					return transactionConflict(u.id, c.Path)
				}
				return nil, code
			}
		} else {
			if code == missing || code == conflict || code == ok && hexDigest(sum) != c.ExpectedSHA256 {
				return transactionConflict(u.id, c.Path)
			}
			if code != ok {
				return nil, code
			}
			item.Before = revision(info, sum)
			item.BeforeIno = info.Ino
			item.Mode = info.Mode & 0777
			before[i] = data
			beforeBytes += len(data)
			if beforeBytes > maxTransactionBytes {
				return nil, limit
			}
		}
		if len(u.expected) > 0 && item.Before != u.expected[i] {
			return transactionConflict(u.id, c.Path)
		}
		if len(u.modes) > 0 {
			item.Mode = u.modes[i]
		}
		m.Files[i] = item
	}
	dir, err := f.openTransactionDirectory(true)
	if err != nil {
		return nil, fsStatus(err)
	}
	preparing := ".preparing-" + u.id
	if err := unix.Mkdirat(dir, preparing, 0700); err != nil {
		unix.Close(dir)
		return nil, fsStatus(err)
	}
	fd, err := openPrivateDirectory(dir, preparing)
	if err != nil {
		unix.Close(dir)
		return nil, fsStatus(err)
	}
	r := &transactionRecord{directory: dir, fd: fd, info: m}
	defer r.close()
	published := false
	defer func() {
		if !published {
			if code := f.reclaimTransactionPreparation(u.id); code != ok {
				body, result = transactionUncertainReceipt(r), uncertain
			}
		}
	}()
	for i := range r.info.Files {
		item := &r.info.Files[i]
		if item.Change.Kind != "create" {
			if _, err := writeTransactionFile(fd, transactionBefore(i), before[i], 0600); err != nil {
				return nil, failed
			}
		}
		if item.Change.Kind != "delete" {
			info, err := writeTransactionFile(fd, transactionUploadName(i), u.data[i], item.Mode)
			if err != nil {
				return nil, fsStatus(err)
			}
			item.Post = revision(info, sha256.Sum256(u.data[i]))
			item.PostIno = info.Ino
			if f.transactionPoint("after-private-image", i) {
				return nil, failed
			}
		}
	}
	// The whole immutable before-image and all stage identities are durable before publication.
	if err := r.write(); err != nil {
		return nil, failed
	}
	for i, item := range r.info.Files {
		if item.Change.Kind == "delete" {
			continue
		}
		parent, _, code := f.transactionParent(item)
		if code != ok {
			return nil, code
		}
		err := unix.Renameat2(fd, transactionUploadName(i), parent, item.Stage, unix.RENAME_NOREPLACE)
		if err == nil {
			err = errors.Join(unix.Fsync(fd), unix.Fsync(parent))
		}
		unix.Close(parent)
		if err != nil {
			return nil, fsStatus(err)
		}
		if f.transactionPoint("after-stage", i) {
			return nil, failed
		}
	}
	if err := unix.Renameat2(dir, preparing, dir, u.id, unix.RENAME_NOREPLACE); err != nil {
		return nil, fsStatus(err)
	}
	published = true
	if unix.Fsync(dir) != nil {
		return transactionUncertainReceipt(r), uncertain
	}
	if f.transactionPoint("before-publication", -1) {
		return transactionUncertainReceipt(r), uncertain
	}
	for _, item := range r.info.Files {
		published, code := f.transactionPosition(item)
		if code != ok || published {
			r.info.State = "rolled-back"
			if r.write() != nil {
				return transactionUncertainReceipt(r), uncertain
			}
			return transactionConflict(u.id, item.Change.Path)
		}
	}
	for i, item := range r.info.Files {
		if f.transactionPoint("fail-publication", i) {
			return f.abortTransaction(r)
		}
		parent, name, code := f.transactionParent(item)
		if code != ok {
			return f.abortTransaction(r)
		}
		current, code := transactionRevision(parent, name)
		if code != ok || current != item.Before {
			unix.Close(parent)
			return f.abortTransaction(r)
		}
		f.transactionPoint("before-rename", i)
		if !f.transactionParentStillBound(item) {
			unix.Close(parent)
			return f.uncertainTransaction(r)
		}
		switch item.Change.Kind {
		case "create":
			err = unix.Renameat2(parent, item.Stage, parent, name, unix.RENAME_NOREPLACE)
		case "modify":
			err = unix.Renameat2(parent, item.Stage, parent, name, unix.RENAME_EXCHANGE)
		case "delete":
			err = unix.Renameat2(parent, name, parent, item.Stage, unix.RENAME_NOREPLACE)
		}
		if err == nil {
			err = unix.Fsync(parent)
		}
		unix.Close(parent)
		if err != nil {
			return f.abortTransaction(r)
		}
		f.transactionPoint("after-rename", i)
		if _, code := f.transactionPosition(item); code != ok {
			return f.uncertainTransaction(r)
		}
		if f.transactionPoint("after-publication", i) {
			return transactionUncertainReceipt(r), uncertain
		}
	}
	for _, item := range r.info.Files {
		published, code := f.transactionPosition(item)
		if code != ok || !published {
			return f.uncertainTransaction(r)
		}
	}
	r.info.State = "committed"
	if r.write() != nil {
		return transactionUncertainReceipt(r), uncertain
	}
	if f.transactionPoint("after-commit", -1) {
		return transactionUncertainReceipt(r), uncertain
	}
	if f.retainTransactionStages(r) != ok {
		return f.uncertainTransaction(r)
	}
	return r.receipt(true), ok
}

func transactionUncertainReceipt(r *transactionRecord) transactionReceipt {
	out := r.receipt(true)
	out.State = "uncertain"
	out.UndoAvailable = false
	return out
}

// A position is known only when both destination and displaced/staged inode match the journal.
func (f *filesystem) transactionPosition(item transactionImage) (bool, status) {
	parent, name, code := f.transactionParent(item)
	if code != ok {
		return false, code
	}
	defer unix.Close(parent)
	current, code := transactionRevision(parent, name)
	if code != ok {
		return false, code
	}
	stage, code := transactionRevision(parent, item.Stage)
	if code != ok {
		return false, code
	}
	if current == item.Post && stage == item.Before {
		return true, ok
	}
	if current == item.Before && stage == item.Post {
		return false, ok
	}
	return false, conflict
}

func (f *filesystem) uncertainTransaction(r *transactionRecord) (any, status) {
	r.info.State = "uncertain"
	_ = r.write()
	return r.receipt(true), uncertain
}

func (f *filesystem) abortTransaction(r *transactionRecord) (any, status) {
	positions := make([]bool, len(r.info.Files))
	// Refuse the entire rollback before touching any path if one image is foreign.
	for i, item := range r.info.Files {
		published, code := f.transactionPosition(item)
		if code != ok {
			return f.uncertainTransaction(r)
		}
		positions[i] = published
	}
	for i := len(r.info.Files) - 1; i >= 0; i-- {
		if !positions[i] {
			continue
		}
		item := r.info.Files[i]
		if published, code := f.transactionPosition(item); code != ok || !published {
			return f.uncertainTransaction(r)
		}
		parent, name, code := f.transactionParent(item)
		if code != ok {
			return f.uncertainTransaction(r)
		}
		f.transactionPoint("before-rollback-rename", i)
		if !f.transactionParentStillBound(item) {
			unix.Close(parent)
			return f.uncertainTransaction(r)
		}
		var err error
		switch item.Change.Kind {
		case "create":
			err = unix.Renameat2(parent, name, parent, item.Stage, unix.RENAME_NOREPLACE)
		case "modify":
			err = unix.Renameat2(parent, item.Stage, parent, name, unix.RENAME_EXCHANGE)
		case "delete":
			err = unix.Renameat2(parent, item.Stage, parent, name, unix.RENAME_NOREPLACE)
		}
		if err == nil {
			err = unix.Fsync(parent)
		}
		unix.Close(parent)
		if err != nil {
			return f.uncertainTransaction(r)
		}
		if published, code := f.transactionPosition(item); code != ok || published {
			return f.uncertainTransaction(r)
		}
	}
	for _, item := range r.info.Files {
		if published, code := f.transactionPosition(item); code != ok || published {
			return f.uncertainTransaction(r)
		}
	}
	r.info.State = "rolled-back"
	if r.write() != nil {
		return transactionUncertainReceipt(r), uncertain
	}
	if f.retainTransactionStages(r) != ok {
		return f.uncertainTransaction(r)
	}
	return r.receipt(true), ok
}

func (f *filesystem) retainTransactionStages(r *transactionRecord) status {
	if r.info.Retained {
		return ok
	}
	for i, item := range r.info.Files {
		inode, prefix := item.BeforeIno, "displaced-"
		if r.info.State == "rolled-back" {
			inode, prefix = item.PostIno, "abandoned-"
		}
		parent, _, code := f.transactionParent(item)
		if code != ok {
			return code
		}
		name := prefix + strconv.Itoa(i)
		staged, err := statAt(parent, item.Stage)
		if inode == 0 {
			unix.Close(parent)
			if !errors.Is(err, unix.ENOENT) {
				return conflict
			}
			continue
		}
		if errors.Is(err, unix.ENOENT) {
			unix.Close(parent)
			archived, err := statAt(r.fd, name)
			if err != nil || !supportedItem(archived) || archived.Mode&unix.S_IFMT != unix.S_IFREG || uint64(archived.Dev) != item.ParentDev || archived.Ino != inode {
				return conflict
			}
			continue
		}
		// Retain the original inode even if a pre-apply handle changed its bytes after commit.
		if err != nil || !supportedItem(staged) || staged.Mode&unix.S_IFMT != unix.S_IFREG || uint64(staged.Dev) != item.ParentDev || staged.Ino != inode {
			unix.Close(parent)
			return conflict
		}
		err = unix.Renameat2(parent, item.Stage, r.fd, name, unix.RENAME_NOREPLACE)
		if err == nil {
			err = errors.Join(unix.Fsync(parent), unix.Fsync(r.fd))
		}
		unix.Close(parent)
		if err != nil {
			return fsStatus(err)
		}
		archived, err := statAt(r.fd, name)
		if err != nil || !supportedItem(archived) || archived.Mode&unix.S_IFMT != unix.S_IFREG || uint64(archived.Dev) != item.ParentDev || archived.Ino != inode {
			return conflict
		}
	}
	r.info.Retained = true
	if r.write() != nil {
		return failed
	}
	return ok
}

func (f *filesystem) recoverTransactions() (any, status) {
	ids, code := f.transactionIDs(false)
	if code != ok {
		return nil, code
	}
	out := transactionRecovery{Entries: make([]transactionReceipt, 0, len(ids))}
	state := ok
	for _, id := range ids {
		r, code := f.openTransaction(id)
		if code != ok {
			return nil, code
		}
		if r.info.State == "prepared" {
			_, code = f.abortTransaction(r)
		}
		if (r.info.State == "committed" || r.info.State == "rolled-back" || r.info.State == "undone") && !r.info.Retained {
			if code = f.retainTransactionStages(r); code != ok {
				_, code = f.uncertainTransaction(r)
			}
		}
		if code != ok || r.info.State == "uncertain" {
			state = uncertain
		}
		if r.info.State == "committed" && r.info.UndoOf != "" && !r.info.UndoReconciled {
			original, code := f.openTransaction(r.info.UndoOf)
			if code != ok {
				r.close()
				return nil, code
			}
			if original.info.State != "committed" && original.info.State != "undone" {
				original.close()
				r.close()
				return nil, denied
			}
			if original.info.State != "undone" {
				original.info.State = "undone"
				if original.write() != nil {
					state = uncertain
				}
			}
			original.close()
			if state == ok {
				r.info.UndoReconciled = true
				if r.write() != nil {
					state = uncertain
				}
			}
		}
		r.close()
	}
	if code := f.pruneTransactions(); code != ok {
		return nil, code
	}
	ids, code = f.transactionIDs(false)
	if code != ok {
		return nil, code
	}
	// Read again after reconciling inverse journals, regardless of lexical ID order.
	for _, id := range ids {
		r, code := f.openTransaction(id)
		if code != ok {
			return nil, code
		}
		receipt := r.receipt(false)
		out.Entries = append(out.Entries, receipt)
		r.close()
	}
	return out, state
}

func (f *filesystem) undoTransaction(req request) (any, status) {
	if !validHex(req.id, 32) || !validHex(req.operationID, 32) || req.id == req.operationID || f.transaction != nil || f.stage != nil {
		return nil, invalid
	}
	r, code := f.openTransaction(req.id)
	if code == missing {
		return nil, noLongerUndoable
	}
	if code != ok {
		return nil, code
	}
	defer r.close()
	if r.info.State != "committed" || r.info.UndoOf != "" {
		return nil, conflict
	}
	u := &transactionUpload{id: req.operationID, undoOf: req.id, data: make([][]byte, len(r.info.Files)), modes: make([]uint32, len(r.info.Files)), expected: make([]string, len(r.info.Files))}
	for i, item := range r.info.Files {
		parent, name, code := f.transactionParent(item)
		if code != ok {
			return transactionConflict(req.id, item.Change.Path)
		}
		current, code := transactionRevision(parent, name)
		unix.Close(parent)
		if code != ok || current != item.Post {
			return transactionConflict(req.id, item.Change.Path)
		}
		c := transactionChange{Path: item.Change.Path, ExpectedSHA256: item.Change.SHA256}
		switch item.Change.Kind {
		case "create":
			c.Kind = "delete"
		case "modify":
			c.Kind = "modify"
		case "delete":
			c.Kind = "create"
			c.ExpectedSHA256 = ""
		}
		if c.Kind != "delete" {
			info, err := statAt(r.fd, transactionBefore(i))
			if err != nil || !privateFile(info, 0600) {
				return nil, denied
			}
			data, _, sum, code := readFile(r.fd, transactionBefore(i))
			if code != ok || hexDigest(sum) != item.Change.ExpectedSHA256 {
				return nil, denied
			}
			u.data[i] = data
			c.Size = len(data)
			c.SHA256 = hexDigest(sum)
		}
		u.changes = append(u.changes, c)
		u.modes[i] = item.Mode
		u.expected[i] = item.Post
	}
	body, code := f.commitTransaction(u)
	if code != ok {
		return body, code
	}
	if receipt, valid := body.(transactionReceipt); !valid || receipt.State != "committed" {
		return body, code
	}
	r.info.State = "undone"
	if r.write() != nil {
		return transactionUncertainReceipt(r), uncertain
	}
	return r.receipt(true), ok
}
