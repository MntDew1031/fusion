package main

import (
	"io"
	"os"
	"sort"
	"strconv"

	"golang.org/x/sys/unix"
)

func settledTransaction(m transactionJournal) bool {
	return m.Retained && (m.State == "committed" || m.State == "rolled-back" || m.State == "undone")
}

// Only known, unchanged private snapshots and retained inodes may be discarded.
func transactionPurgeFiles(r *transactionRecord) ([]string, status) {
	fd, err := openAt(r.fd, ".", unix.O_RDONLY|unix.O_DIRECTORY)
	if err != nil {
		return nil, fsStatus(err)
	}
	dir := os.NewFile(uintptr(fd), "")
	defer dir.Close()
	names, err := dir.Readdirnames(maxTransactionFiles*2 + 3)
	if err != nil && err != io.EOF || len(names) > maxTransactionFiles*2+2 {
		return nil, denied
	}
	for _, name := range names {
		if name == checkpointMetadata || name == "next.json" {
			info, err := statAt(r.fd, name)
			if err != nil || !privateFile(info, 0600) {
				return nil, denied
			}
			continue
		}
		matched := false
		for i, item := range r.info.Files {
			if name == transactionBefore(i) && item.Change.Kind != "create" {
				_, info, sum, code := readFile(r.fd, name)
				if code != ok || !privateFile(info, 0600) || hexDigest(sum) != item.Change.ExpectedSHA256 {
					return nil, conflict
				}
				matched = true
			}
			prefix, want := "displaced-", item.Before
			if r.info.State == "rolled-back" {
				prefix, want = "abandoned-", item.Post
			}
			if name == prefix+strconv.Itoa(i) && want != absentRevision {
				revision, code := transactionRevision(r.fd, name)
				if code != ok || revision != want {
					return nil, conflict
				}
				matched = true
			}
		}
		if !matched {
			return nil, denied
		}
	}
	// Keep the complete journal until every image is gone, including across crashes.
	sort.Slice(names, func(i, j int) bool {
		if names[i] == checkpointMetadata {
			return false
		}
		if names[j] == checkpointMetadata {
			return true
		}
		return names[i] < names[j]
	})
	return names, ok
}

func (f *filesystem) finishTransactionPurge(id string) status {
	slot := ".purging-" + id
	r, code := f.openTransactionSlot(id, slot)
	if code == missing {
		dir, err := f.openTransactionDirectory(false)
		if err != nil {
			return fsStatus(err)
		}
		defer unix.Close(dir)
		fd, err := openPrivateDirectory(dir, slot)
		if err != nil {
			return fsStatus(err)
		}
		unix.Close(fd)
		// A missing journal is safe only after its directory has become empty.
		if err := unix.Unlinkat(dir, slot, unix.AT_REMOVEDIR); err != nil {
			return fsStatus(err)
		}
		if unix.Fsync(dir) != nil {
			return uncertain
		}
		return ok
	}
	if code != ok {
		return code
	}
	defer r.close()
	if !settledTransaction(r.info) {
		return denied
	}
	names, code := transactionPurgeFiles(r)
	if code != ok {
		return code
	}
	for _, name := range names {
		bound, err := statAt(r.directory, slot)
		if err != nil || !sameItem(r.fd, bound) {
			return uncertain
		}
		// Revalidate all remaining files before each unlink; preserve foreign bytes.
		if _, code := transactionPurgeFiles(r); code != ok {
			return code
		}
		if err := unix.Unlinkat(r.fd, name, 0); err != nil {
			return fsStatus(err)
		}
		if unix.Fsync(r.fd) != nil {
			return uncertain
		}
		if f.transactionPoint("after-purge-unlink", -1) {
			return uncertain
		}
	}
	if err := unix.Unlinkat(r.directory, slot, unix.AT_REMOVEDIR); err != nil {
		return fsStatus(err)
	}
	if unix.Fsync(r.directory) != nil {
		return uncertain
	}
	return ok
}

func (f *filesystem) pruneTransactions() status {
	ids, code := f.transactionIDs(false)
	if code != ok {
		return code
	}
	type candidate struct {
		id      string
		created int64
	}
	settled := make([]candidate, 0, len(ids))
	protected := map[string]bool{}
	for _, id := range ids {
		r, code := f.openTransaction(id)
		if code != ok {
			return code
		}
		if r.info.UndoOf != "" && !r.info.UndoReconciled && !(r.info.State == "rolled-back" && r.info.Retained) {
			protected[r.info.UndoOf] = true
		}
		if settledTransaction(r.info) {
			settled = append(settled, candidate{id, r.info.Created})
		}
		r.close()
	}
	sort.Slice(settled, func(i, j int) bool {
		if settled[i].created == settled[j].created {
			return settled[i].id > settled[j].id
		}
		return settled[i].created > settled[j].created
	})
	for i := maxTransactions; i < len(settled); i++ {
		id := settled[i].id
		if protected[id] {
			continue
		}
		r, code := f.openTransaction(id)
		if code != ok {
			return code
		}
		_, code = transactionPurgeFiles(r)
		if code != ok {
			r.close()
			continue
		} // Foreign retained bytes are never an automatic-purge candidate.
		err := unix.Renameat2(r.directory, id, r.directory, ".purging-"+id, unix.RENAME_NOREPLACE)
		if err == nil {
			err = unix.Fsync(r.directory)
		}
		r.close()
		if err != nil {
			return fsStatus(err)
		}
		if f.transactionPoint("after-purge-rename", -1) {
			return uncertain
		}
		if code := f.finishTransactionPurge(id); code != ok {
			return code
		}
	}
	return ok
}
