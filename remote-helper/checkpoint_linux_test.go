package main

import (
	"fmt"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func testOperationID(t *testing.T) string {
	t.Helper()
	id, err := newID()
	if err != nil {
		t.Fatal(err)
	}
	return id
}
func purgeTestReferences(t *testing.T, fs *filesystem, id string) {
	t.Helper()
	list := expectStatus(t, fs, listCheckpointsOp, request{}, ok).(checkpointList)
	for _, entry := range list.Entries {
		if entry.RecoveryID == id {
			expectStatus(t, fs, purgeCheckpointOp, request{id: entry.ID}, ok)
		}
	}
}
func testCheckpointPreview(t *testing.T, fs *filesystem, id string) checkpointPreview {
	t.Helper()
	return expectStatus(t, fs, checkpointPreviewOp, request{id: id}, ok).(checkpointPreview)
}
func rollbackTestCheckpoint(t *testing.T, fs *filesystem, id string) string {
	t.Helper()
	p := testCheckpointPreview(t, fs, id)
	undo := testOperationID(t)
	expectStatus(t, fs, rollbackCheckpointOp, request{id: id, operationID: undo, expectedBefore: p.BeforeRevision}, ok)
	return undo
}

func TestCheckpointSaveRollbackUndoRetainsLiveInodes(t *testing.T) {
	root, fs := editRoot(t)
	name := filepath.Join(root, "note")
	writeTestFile(t, name, "before")
	if err := os.Chmod(name, 0640); err != nil {
		t.Fatal(err)
	}
	held, err := os.OpenFile(name, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	initial := expectStatus(t, fs, readOp, request{path: "note"}, ok).(content)
	stageTestWrite(t, fs, "note", initial.Revision, []byte("after"))
	id := fs.stage.upload.operationID
	receipt := expectStatus(t, fs, commitOp, request{}, ok).(editReceipt)
	p := testCheckpointPreview(t, fs, id)
	if p.Conflict || p.Entry.State != "committed" || !p.BeforeExists || !p.CurrentExists {
		t.Fatalf("bad preview %+v", p)
	}
	before := expectStatus(t, fs, readCheckpointOp, request{id: id, image: "before"}, ok).(content)
	if string(before.Data) != "before" || before.Revision != p.BeforeRevision {
		t.Fatal("before image mismatch")
	}
	if _, err := held.WriteAt([]byte("later!"), 0); err != nil {
		t.Fatal(err)
	}
	if err := held.Sync(); err != nil {
		t.Fatal(err)
	}
	expectStatus(t, fs, rollbackCheckpointOp, request{id: id, operationID: testOperationID(t), expectedBefore: p.BeforeRevision}, conflict)
	p = testCheckpointPreview(t, fs, id)
	if p.BeforeRevision == before.Revision {
		t.Fatal("old descriptor write not exposed")
	}
	undo := rollbackTestCheckpoint(t, fs, id)
	assertFile(t, name, "later!")
	if _, err := held.WriteAt([]byte("alive!"), 0); err != nil {
		t.Fatal(err)
	}
	if err := held.Sync(); err != nil {
		t.Fatal(err)
	}
	retained := expectStatus(t, fs, readRecoveryOp, request{id: receipt.RecoveryID}, ok).(content)
	if string(retained.Data) != "alive!" {
		t.Fatal("rollback lost original retained live inode")
	}
	assertFile(t, name, "later!")
	rollbackTestCheckpoint(t, fs, undo)
	assertFile(t, name, "after")
}
func TestCheckpointRollbackRefusesChangedPostimagePerItem(t *testing.T) {
	root, fs := editRoot(t)
	good, bad := testOperationID(t), testOperationID(t)
	expectStatus(t, fs, createOp, request{path: "good", kind: "file", operationID: good}, ok)
	expectStatus(t, fs, createOp, request{path: "bad", kind: "file", operationID: bad}, ok)
	writeTestFile(t, filepath.Join(root, "bad"), "external change")
	p := testCheckpointPreview(t, fs, bad)
	if !p.Conflict {
		t.Fatal("dirty postimage admitted")
	}
	expectStatus(t, fs, rollbackCheckpointOp, request{id: bad, operationID: testOperationID(t), expectedBefore: p.BeforeRevision}, conflict)
	undo := rollbackTestCheckpoint(t, fs, good)
	if _, err := os.Stat(filepath.Join(root, "good")); !os.IsNotExist(err) {
		t.Fatal("clean item not rolled back")
	}
	assertFile(t, filepath.Join(root, "bad"), "external change")
	rollbackTestCheckpoint(t, fs, undo)
	assertFile(t, filepath.Join(root, "good"), "")
}
func TestCheckpointRenameAndTrashDirectoryRollback(t *testing.T) {
	root, fs := editRoot(t)
	folder := filepath.Join(root, "from")
	if err := os.Mkdir(folder, 0700); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(folder, "child"), "subtree")
	var original unix.Stat_t
	if err := unix.Stat(folder, &original); err != nil {
		t.Fatal(err)
	}
	id := testOperationID(t)
	expectStatus(t, fs, renameOp, request{path: "from", destination: "to", operationID: id}, ok)
	p := testCheckpointPreview(t, fs, id)
	if p.Entry.Kind != "directory" || p.Conflict {
		t.Fatalf("bad preview %+v", p)
	}
	expectStatus(t, fs, readCheckpointOp, request{id: id, image: "before"}, denied)
	undo := rollbackTestCheckpoint(t, fs, id)
	assertFile(t, filepath.Join(folder, "child"), "subtree")
	var restored unix.Stat_t
	if err := unix.Stat(folder, &restored); err != nil || original.Ino != restored.Ino {
		t.Fatal("directory inode changed")
	}
	rollbackTestCheckpoint(t, fs, undo)
	trashID := testOperationID(t)
	receipt := expectStatus(t, fs, trashOp, request{path: "to", operationID: trashID}, ok).(recoveryReceipt)
	expectStatus(t, fs, emptyTrashOp, request{ids: []string{receipt.RecoveryID}}, checkpointReferenced)
	undo = rollbackTestCheckpoint(t, fs, trashID)
	assertFile(t, filepath.Join(root, "to", "child"), "subtree")
	if err := unix.Stat(filepath.Join(root, "to"), &restored); err != nil || original.Ino != restored.Ino {
		t.Fatal("Trash rollback replaced inode")
	}
	// Another reservation must not reclaim the referenced empty slot needed by Undo.
	expectStatus(t, fs, createOp, request{path: "unrelated", kind: "file"}, ok)
	expectStatus(t, fs, trashOp, request{path: "unrelated"}, ok)
	rollbackTestCheckpoint(t, fs, undo)
	assertFile(t, filepath.Join(root, trashName, receipt.RecoveryID, trashPayload, "child"), "subtree")
	rollbackTestCheckpoint(t, fs, trashID)
	assertFile(t, filepath.Join(root, "to", "child"), "subtree")
}
func TestCheckpointPurgeIsNamedAndDoesNotPurgeTrash(t *testing.T) {
	root, fs := editRoot(t)
	writeTestFile(t, filepath.Join(root, "note"), "kept")
	id := testOperationID(t)
	receipt := expectStatus(t, fs, trashOp, request{path: "note", operationID: id}, ok).(recoveryReceipt)
	expectStatus(t, fs, purgeCheckpointOp, request{id: testOperationID(t)}, missing)
	expectStatus(t, fs, emptyTrashOp, request{ids: []string{receipt.RecoveryID}}, checkpointReferenced)
	expectStatus(t, fs, purgeCheckpointOp, request{id: id}, ok)
	assertFile(t, filepath.Join(root, trashName, receipt.RecoveryID, trashPayload), "kept")
	expectStatus(t, fs, emptyTrashOp, request{ids: []string{receipt.RecoveryID}}, ok)
}
func TestCheckpointCapacityRefusesWithoutMutation(t *testing.T) {
	root, fs := editRoot(t)
	for i := range maxCheckpoints {
		expectStatus(t, fs, createOp, request{path: fmt.Sprintf("note-%d", i), kind: "file"}, ok)
	}
	list := expectStatus(t, fs, listCheckpointsOp, request{}, ok).(checkpointList)
	if len(list.Entries) != maxCheckpoints || list.Limit != maxCheckpoints {
		t.Fatal("wrong capacity")
	}
	expectStatus(t, fs, createOp, request{path: "overflow", kind: "file"}, checkpointLimit)
	if _, err := os.Stat(filepath.Join(root, "overflow")); !os.IsNotExist(err) {
		t.Fatal("capacity mutated target")
	}
	expectStatus(t, fs, purgeCheckpointOp, request{id: list.Entries[0].ID}, ok)
	expectStatus(t, fs, createOp, request{path: "overflow", kind: "file"}, ok)
}
func TestCheckpointCrashReconciliation(t *testing.T) {
	for _, operation := range []string{"save", "save-as", "create", "directory", "rename", "trash", "rollback"} {
		for _, point := range []string{"before-publication", "after-publication"} {
			t.Run(operation+"/"+point, func(t *testing.T) {
				root, fs := editRoot(t)
				writeTestFile(t, filepath.Join(root, "note"), "original")
				id := testOperationID(t)
				req := request{path: "note", operationID: id}
				op := byte(trashOp)
				switch operation {
				case "save", "save-as":
					expected := expectStatus(t, fs, readOp, request{path: "note"}, ok).(content).Revision
					target := "note"
					if operation == "save-as" {
						target = "new"
						expected = absentRevision
					}
					stageTestWrite(t, fs, target, expected, []byte("changed"))
					id = fs.stage.upload.operationID
					op = commitOp
					req = request{}
				case "create", "directory":
					op = createOp
					req.path = "new"
					req.kind = "file"
					if operation == "directory" {
						req.kind = "directory"
					}
				case "rename":
					op = renameOp
					req.destination = "renamed"
				case "rollback":
					cp := testOperationID(t)
					expectStatus(t, fs, createOp, request{path: "new", kind: "file", operationID: cp}, ok)
					p := testCheckpointPreview(t, fs, cp)
					op = rollbackCheckpointOp
					req = request{id: cp, operationID: id, expectedBefore: p.BeforeRevision}
				}
				fs.checkpointFault = func(actual string) bool { return actual == point }
				expectStatus(t, fs, op, req, uncertain)
				fs.checkpointFault = nil
				reopened, err := openRoot(root)
				if err != nil {
					t.Fatal(err)
				}
				defer reopened.close()
				attachInstall(t, reopened, t.TempDir())
				list := expectStatus(t, reopened, listCheckpointsOp, request{}, ok).(checkpointList)
				found := false
				for _, entry := range list.Entries {
					if entry.ID == id {
						found = true
						want := "not-published"
						if point == "after-publication" {
							want = "published"
						}
						if entry.State != want {
							t.Fatalf("state=%s want=%s", entry.State, want)
						}
					}
				}
				if !found {
					t.Fatal("journal missing")
				}
				if operation == "save" {
					want := "original"
					if point == "after-publication" {
						want = "changed"
					}
					assertFile(t, filepath.Join(root, "note"), want)
				}
			})
		}
	}
}
func TestCheckpointMetadataAndTreeBounds(t *testing.T) {
	root, fs := editRoot(t)
	id := testOperationID(t)
	expectStatus(t, fs, createOp, request{path: "note", kind: "file", operationID: id}, ok)
	expectStatus(t, fs, createOp, request{path: "replayed", kind: "file", operationID: id}, conflict)
	if _, err := os.Stat(filepath.Join(root, "replayed")); !os.IsNotExist(err) {
		t.Fatal("replay mutated")
	}
	expectStatus(t, fs, checkpointPreviewOp, request{id: "../note"}, invalid)
	expectStatus(t, fs, readCheckpointOp, request{id: id, image: "other"}, invalid)
	list := checkpointList{Entries: []checkpointEntry{}, Limit: maxCheckpoints}
	for range maxCheckpoints {
		list.Entries = append(list.Entries, checkpointEntry{ID: id, Path: strings.Repeat("\"", maxPath), Destination: strings.Repeat("\"", maxPath), Kind: "file", Action: "rename", State: "not-published"})
	}
	if fitsCheckpointList(list) {
		t.Fatal("frame budget ignored")
	}
	directory := filepath.Join(root, "directory")
	if err := os.Mkdir(directory, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(root, "note"), filepath.Join(directory, "link")); err != nil {
		t.Fatal(err)
	}
	expectStatus(t, fs, trashOp, request{path: "directory"}, denied)
}

func TestCheckpointReconciliationIsDurableAndRecordsMode(t *testing.T) {
	root, fs := editRoot(t)
	filename := filepath.Join(root, "note")
	writeTestFile(t, filename, "before")
	if err := os.Chmod(filename, 0640); err != nil {
		t.Fatal(err)
	}
	initial := expectStatus(t, fs, readOp, request{path: "note"}, ok).(content)
	stageTestWrite(t, fs, "note", initial.Revision, []byte("after"))
	id := fs.stage.upload.operationID
	fs.checkpointFault = func(point string) bool { return point == "after-publication" }
	expectStatus(t, fs, commitOp, request{}, uncertain)
	fs.checkpointFault = nil
	p := testCheckpointPreview(t, fs, id)
	if p.Entry.State != "published" {
		t.Fatal("first reconciliation not published")
	}
	record, code := fs.openCheckpoint(id)
	if code != ok {
		t.Fatal(code)
	}
	if !record.info.BeforeExists || record.info.BeforeMode == nil || *record.info.BeforeMode != 0640 || record.info.State != "published" {
		t.Fatalf("journal failed to persist mode and state: %+v", record.info)
	}
	record.close()
	writeTestFile(t, filename, "external edit")
	p = testCheckpointPreview(t, fs, id)
	if p.Entry.State != "published" || !p.Conflict {
		t.Fatal("later changes rewrote historical outcome")
	}
}

func TestCheckpointInitialJournalAndPurgeCrashCleanup(t *testing.T) {
	root, fs := editRoot(t)
	directory, err := fs.checkpointDirectory(true)
	if err != nil {
		t.Fatal(err)
	}
	unix.Close(directory)
	for _, contents := range []string{"", "{", "complete but not published"} {
		id := testOperationID(t)
		slot := filepath.Join(root, checkpointName, id)
		if err := os.Mkdir(slot, 0700); err != nil {
			t.Fatal(err)
		}
		if contents != "" {
			if err := os.WriteFile(filepath.Join(slot, "next.json"), []byte(contents), 0600); err != nil {
				t.Fatal(err)
			}
		}
		list := expectStatus(t, fs, listCheckpointsOp, request{}, ok).(checkpointList)
		if len(list.Entries) != 0 {
			t.Fatal("incomplete initial journal exposed")
		}
		if _, err := os.Stat(slot); !os.IsNotExist(err) {
			t.Fatal("provably unpublished slot not reclaimed")
		}
	}
	id := testOperationID(t)
	expectStatus(t, fs, createOp, request{path: "note", kind: "file", operationID: id}, ok)
	// This is the first durable step of an explicitly confirmed named purge.
	if err := os.Remove(filepath.Join(root, checkpointName, id, checkpointMetadata)); err != nil {
		t.Fatal(err)
	}
	list := expectStatus(t, fs, listCheckpointsOp, request{}, ok).(checkpointList)
	if len(list.Entries) != 0 {
		t.Fatal("interrupted confirmed purge was not completed")
	}
	assertFile(t, filepath.Join(root, "note"), "")
}

func TestCheckpointRollbackRechecksCASAfterPreparation(t *testing.T) {
	for _, operation := range []string{"create", "rename", "trash"} {
		t.Run(operation, func(t *testing.T) {
			root, fs := editRoot(t)
			id := testOperationID(t)
			name := "note"
			op := byte(createOp)
			req := request{path: name, kind: "file", operationID: id}
			if operation != "create" {
				writeTestFile(t, filepath.Join(root, name), "before")
			}
			if operation == "rename" {
				op = renameOp
				req.destination = "renamed"
				name = "renamed"
			}
			if operation == "trash" {
				op = trashOp
			}
			result := expectStatus(t, fs, op, req, ok)
			p := testCheckpointPreview(t, fs, id)
			target := filepath.Join(root, name)
			if operation == "trash" {
				target = filepath.Join(root, trashName, result.(recoveryReceipt).RecoveryID, trashPayload)
			}
			fs.checkpointFault = func(point string) bool {
				if point == "before-publication" {
					writeTestFile(t, target, "raced direct writer")
				}
				return false
			}
			expectStatus(t, fs, rollbackCheckpointOp, request{id: id, operationID: testOperationID(t), expectedBefore: p.BeforeRevision}, conflict)
			fs.checkpointFault = nil
			assertFile(t, target, "raced direct writer")
		})
	}
}

func TestCheckpointUnpublishedImageNeverLabelsUploadAsBefore(t *testing.T) {
	root, fs := editRoot(t)
	writeTestFile(t, filepath.Join(root, "note"), "original")
	original := expectStatus(t, fs, readOp, request{path: "note"}, ok).(content)
	stageTestWrite(t, fs, "note", original.Revision, []byte("unpublished upload"))
	id := fs.stage.upload.operationID
	fs.checkpointFault = func(point string) bool { return point == "before-publication" }
	expectStatus(t, fs, commitOp, request{}, uncertain)
	fs.checkpointFault = nil
	p := testCheckpointPreview(t, fs, id)
	if p.Entry.State != "not-published" || p.BeforeExists || !p.Conflict {
		t.Fatalf("misleading before image: %+v", p)
	}
	expectStatus(t, fs, readCheckpointOp, request{id: id, image: "before"}, missing)
}
func TestCheckpointRollbackRechecksSelectedLiveBefore(t *testing.T) {
	root, fs := editRoot(t)
	writeTestFile(t, filepath.Join(root, "note"), "before")
	original := expectStatus(t, fs, readOp, request{path: "note"}, ok).(content)
	stageTestWrite(t, fs, "note", original.Revision, []byte("after"))
	id := fs.stage.upload.operationID
	receipt := expectStatus(t, fs, commitOp, request{}, ok).(editReceipt)
	p := testCheckpointPreview(t, fs, id)
	fs.checkpointFault = func(point string) bool {
		if point == "before-publication" {
			writeTestFile(t, filepath.Join(root, trashName, receipt.RecoveryID, trashPayload), "new retained write")
		}
		return false
	}
	expectStatus(t, fs, rollbackCheckpointOp, request{id: id, operationID: testOperationID(t), expectedBefore: p.BeforeRevision}, conflict)
	fs.checkpointFault = nil
	assertFile(t, filepath.Join(root, "note"), "after")
	assertFile(t, filepath.Join(root, trashName, receipt.RecoveryID, trashPayload), "new retained write")
}
func TestCheckpointOrphanDirectoryStageIsBoundedAndReclaimed(t *testing.T) {
	root, fs := editRoot(t)
	if err := os.Mkdir(filepath.Join(root, "folder"), 0700); err != nil {
		t.Fatal(err)
	}
	stage := filepath.Join(root, "folder", stagePrefix+testOperationID(t))
	if err := os.Mkdir(stage, 0700); err != nil {
		t.Fatal(err)
	}
	expectStatus(t, fs, renameOp, request{path: "folder", destination: "moved"}, ok)
	if _, err := os.Stat(filepath.Join(root, "moved", filepath.Base(stage))); !os.IsNotExist(err) {
		t.Fatal("empty orphaned creation stage was not reclaimed")
	}
	blocked := filepath.Join(root, "moved", stagePrefix+testOperationID(t))
	if err := os.Mkdir(blocked, 0700); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(blocked, "unknown"), "preserve")
	expectStatus(t, fs, trashOp, request{path: "moved"}, denied)
	assertFile(t, filepath.Join(blocked, "unknown"), "preserve")
}

func TestCheckpointFirstLockedOperationReconcilesBeforeDispatch(t *testing.T) {
	root, fs := editRoot(t)
	writeTestFile(t, filepath.Join(root, "note"), "before")
	before := expectStatus(t, fs, readOp, request{path: "note"}, ok).(content)
	stageTestWrite(t, fs, "note", before.Revision, []byte("after"))
	id := fs.stage.upload.operationID
	fs.checkpointFault = func(point string) bool { return point == "after-publication" }
	expectStatus(t, fs, commitOp, request{}, uncertain)
	fs.checkpointFault = nil
	reopened, err := openRoot(root)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.close()
	attachInstall(t, reopened, t.TempDir())
	expectStatus(t, reopened, listTrashOp, request{}, ok)
	record, code := reopened.openCheckpoint(id)
	if code != ok {
		t.Fatal(code)
	}
	if record.info.State != "published" {
		t.Fatal("ordinary operation ran before durable reconciliation")
	}
	record.close()
	writeTestFile(t, filepath.Join(root, "note"), "later direct edit")
	p := testCheckpointPreview(t, reopened, id)
	if p.Entry.State != "published" || !p.Conflict {
		t.Fatal("outcome changed after first ordinary operation")
	}
}

func TestCheckpointRenamePreimageSurvivesDestinationEdit(t *testing.T) {
	root, fs := editRoot(t)
	writeTestFile(t, filepath.Join(root, "source"), "captured before")
	if err := os.Chmod(filepath.Join(root, "source"), 0640); err != nil {
		t.Fatal(err)
	}
	original := expectStatus(t, fs, readOp, request{path: "source"}, ok).(content)
	id := testOperationID(t)
	expectStatus(t, fs, renameOp, request{path: "source", destination: "destination", operationID: id}, ok)
	writeTestFile(t, filepath.Join(root, "destination"), "external newer current")
	p := testCheckpointPreview(t, fs, id)
	if !p.Conflict || p.BeforeRevision != original.Revision {
		t.Fatal("changed rename preview failed")
	}
	before := expectStatus(t, fs, readCheckpointOp, request{id: id, image: "before"}, ok).(content)
	current := expectStatus(t, fs, readCheckpointOp, request{id: id, image: "current"}, ok).(content)
	if string(before.Data) != "captured before" || before.Revision != p.BeforeRevision || before.Entry.Mode != 0640 || before.SHA256 != original.SHA256 {
		t.Fatal("rename preimage metadata or bytes changed")
	}
	if string(current.Data) != "external newer current" || current.Revision != p.CurrentRevision {
		t.Fatal("current image mismatch")
	}
	expectStatus(t, fs, rollbackCheckpointOp, request{id: id, operationID: testOperationID(t), expectedBefore: p.BeforeRevision}, conflict)
	image := filepath.Join(root, checkpointName, id, checkpointBeforeImage)
	if err := os.WriteFile(image, []byte("tampered"), 0600); err != nil {
		t.Fatal(err)
	}
	expectStatus(t, fs, readCheckpointOp, request{id: id, image: "before"}, conflict)
	expectStatus(t, fs, purgeCheckpointOp, request{id: id}, ok)
	if _, err := os.Stat(filepath.Join(root, checkpointName, id)); !os.IsNotExist(err) {
		t.Fatal("confirmed purge left snapshot")
	}
	assertFile(t, filepath.Join(root, "destination"), "external newer current")
}
func TestCheckpointInitialRenameSnapshotCrashCleanup(t *testing.T) {
	root, fs := editRoot(t)
	directory, err := fs.checkpointDirectory(true)
	if err != nil {
		t.Fatal(err)
	}
	unix.Close(directory)
	id := testOperationID(t)
	slot := filepath.Join(root, checkpointName, id)
	if err := os.Mkdir(slot, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(slot, checkpointBeforeImage), []byte("unpublished copy"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(slot, "next.json"), []byte("{"), 0600); err != nil {
		t.Fatal(err)
	}
	expectStatus(t, fs, listCheckpointsOp, request{}, ok)
	if _, err := os.Stat(slot); !os.IsNotExist(err) {
		t.Fatal("unpublished snapshot slot retained")
	}
}
