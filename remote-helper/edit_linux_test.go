package main

import (
	"bytes"
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func attachInstall(t *testing.T, fs *filesystem, directory string) {
	t.Helper()
	fd, err := unix.Open(directory, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	fs.install = fd
}

func editRoot(t *testing.T) (string, *filesystem) {
	t.Helper()
	root, fs := openTestRoot(t)
	attachInstall(t, fs, t.TempDir())
	return root, fs
}

func expectStatus(t *testing.T, fs *filesystem, op byte, input request, expected status) any {
	t.Helper()
	if input.operationID == "" && (op == beginOp || op == createOp || op == renameOp || op == trashOp || op == restoreOp) {
		var err error
		input.operationID, err = newID()
		if err != nil {
			t.Fatal(err)
		}
	}
	reply, got := fs.access(op, input)
	if got != expected {
		t.Fatalf("op %d returned %d, want %d", op, got, expected)
	}
	return reply
}

func startTestWrite(t *testing.T, fs *filesystem, target, expected string, data []byte) {
	t.Helper()
	expectStatus(t, fs, beginOp, request{
		path: target, expected: expected, size: len(data), sha256: hexDigest(sha256.Sum256(data)),
	}, ok)
}

func stageTestWrite(t *testing.T, fs *filesystem, target, expected string, data []byte) {
	t.Helper()
	startTestWrite(t, fs, target, expected, data)
	for offset := 0; offset < len(data); offset += maxRead {
		expectStatus(t, fs, chunkOp, request{offset: offset, data: data[offset:min(offset+maxRead, len(data))]}, ok)
	}
}

func assertFile(t *testing.T, path, want string) {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil || string(data) != want {
		t.Fatalf("wrong fixture file bytes: %v (%d bytes)", err, len(data))
	}
}

func TestCooperatingWritersConflictAndPreserveMode(t *testing.T) {
	root, first := openTestRoot(t)
	second, err := openRoot(root)
	if err != nil {
		t.Fatal(err)
	}
	defer second.close()
	install := t.TempDir()
	attachInstall(t, first, install)
	attachInstall(t, second, install)
	filename := filepath.Join(root, "note")
	writeTestFile(t, filename, "original")
	initial := expectStatus(t, first, readOp, request{path: "note"}, ok).(content)
	stageTestWrite(t, first, "note", initial.Revision, []byte("first"))
	stageTestWrite(t, second, "note", initial.Revision, []byte("second"))
	receipt := expectStatus(t, first, commitOp, request{}, ok).(editReceipt)
	if receipt.Outcome != "saved" || !validHex(receipt.RecoveryID, 32) {
		t.Fatalf("invalid save receipt: %#v", receipt)
	}
	expectStatus(t, second, commitOp, request{}, conflict)
	assertFile(t, filename, "first")
	info, err := os.Stat(filename)
	if err != nil || info.Mode().Perm() != 0640 {
		t.Fatalf("mode was not preserved: %v", err)
	}
	want := expectStatus(t, second, readOp, request{path: "note"}, ok).(content)
	if want.Revision != receipt.Revision {
		t.Fatal("published revision differs from later read")
	}
	retained := expectStatus(t, second, readRecoveryOp, request{id: receipt.RecoveryID}, ok).(content)
	if string(retained.Data) != "original" || retained.Entry.Name != "note" {
		t.Fatal("prior version wasn't preserved")
	}
	if err := os.Chmod(filename, 0600); err != nil {
		t.Fatal(err)
	}
	modeChange := expectStatus(t, second, readOp, request{path: "note"}, ok).(content)
	if modeChange.Revision == want.Revision {
		t.Fatal("revision failed to bind changed mode")
	}
	writeTestFile(t, filepath.Join(root, "replacement"), "first")
	if err := os.Chmod(filepath.Join(root, "replacement"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(filepath.Join(root, "replacement"), filename); err != nil {
		t.Fatal(err)
	}
	inodeChange := expectStatus(t, second, readOp, request{path: "note"}, ok).(content)
	if inodeChange.Revision == modeChange.Revision {
		t.Fatal("revision failed to bind file identity")
	}
}

func TestOverlappingRootsUseOneWriterLock(t *testing.T) {
	root, outer := openTestRoot(t)
	nested := filepath.Join(root, "nested")
	if err := os.Mkdir(nested, 0700); err != nil {
		t.Fatal(err)
	}
	inner, err := openRoot(nested)
	if err != nil {
		t.Fatal(err)
	}
	defer inner.close()
	install := t.TempDir()
	attachInstall(t, outer, install)
	attachInstall(t, inner, install)
	_, code := outer.withLock(func() (any, status) {
		expectStatus(t, inner, createOp, request{path: "note", kind: "file"}, conflict)
		return nil, ok
	})
	if code != ok {
		t.Fatalf("could not acquire outer lock: %d", code)
	}
	expectStatus(t, inner, createOp, request{path: "note", kind: "file"}, ok)
}

func TestDirectWriterBeforeCompareRefusesAndDuringExchangeRecovers(t *testing.T) {
	root, fs := editRoot(t)
	filename := filepath.Join(root, "note")
	writeTestFile(t, filename, "original")
	initial := expectStatus(t, fs, readOp, request{path: "note"}, ok).(content)
	stageTestWrite(t, fs, "note", initial.Revision, []byte("mine"))
	writeTestFile(t, filename, "early direct writer")
	expectStatus(t, fs, commitOp, request{}, conflict)
	assertFile(t, filename, "early direct writer")

	current := expectStatus(t, fs, readOp, request{path: "note"}, ok).(content)
	stageTestWrite(t, fs, "note", current.Revision, []byte("mine"))
	receipt, code := fs.withLock(func() (any, status) {
		return fs.commitWrite(func(from int, oldName string, to int, newName string, flags uint) error {
			replacement := filepath.Join(root, "replacement")
			writeTestFile(t, replacement, "late direct writer")
			if err := os.Rename(replacement, filename); err != nil {
				t.Fatal(err)
			}
			return unix.Renameat2(from, oldName, to, newName, flags)
		})
	})
	if code != ok || receipt.(editReceipt).Outcome != "displaced" {
		t.Fatalf("late writer was not disclosed: %v (%d)", receipt, code)
	}
	assertFile(t, filename, "mine")
	backup := expectStatus(t, fs, readRecoveryOp, request{id: receipt.(editReceipt).RecoveryID}, ok).(content)
	if string(backup.Data) != "late direct writer" {
		t.Fatal("late writer's inode was lost")
	}
}

func TestWriteThroughOldHandleIsRecoverableAfterPublication(t *testing.T) {
	root, fs := editRoot(t)
	filename := filepath.Join(root, "note")
	writeTestFile(t, filename, "original")
	held, err := os.OpenFile(filename, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	initial := expectStatus(t, fs, readOp, request{path: "note"}, ok).(content)
	stageTestWrite(t, fs, "note", initial.Revision, []byte("mine"))
	receipt := expectStatus(t, fs, commitOp, request{}, ok).(editReceipt)
	if _, err := held.WriteAt([]byte("new original via old handle"), 0); err != nil {
		t.Fatal(err)
	}
	if err := held.Sync(); err != nil {
		t.Fatal(err)
	}
	assertFile(t, filename, "mine")
	reopened, err := openRoot(root)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.close()
	retained := expectStatus(t, reopened, readRecoveryOp, request{id: receipt.RecoveryID}, ok).(content)
	if string(retained.Data) != "new original via old handle" {
		t.Fatal("an open writer's later bytes were lost")
	}
}

func TestSaveAsAndRenameNeverOverwrite(t *testing.T) {
	root, fs := editRoot(t)
	expectStatus(t, fs, createOp, request{path: "folder", kind: "directory"}, ok)
	expectStatus(t, fs, createOp, request{path: "folder/another", kind: "file"}, ok)
	expectStatus(t, fs, createOp, request{path: "folder/another", kind: "file"}, conflict)
	writeTestFile(t, filepath.Join(root, "taken"), "theirs")
	expectStatus(t, fs, renameOp, request{path: "folder/another", destination: "taken"}, conflict)
	assertFile(t, filepath.Join(root, "taken"), "theirs")
	assertFile(t, filepath.Join(root, "folder/another"), "")

	stageTestWrite(t, fs, "new-note", absentRevision, []byte("mine"))
	writeTestFile(t, filepath.Join(root, "new-note"), "theirs")
	expectStatus(t, fs, commitOp, request{}, conflict)
	assertFile(t, filepath.Join(root, "new-note"), "theirs")
	stageTestWrite(t, fs, "free-name", absentRevision, []byte("mine"))
	receipt := expectStatus(t, fs, commitOp, request{}, ok).(editReceipt)
	if receipt.Outcome != "saved" || receipt.RecoveryID != "" {
		t.Fatalf("wrong exclusive Save As receipt: %+v", receipt)
	}
	assertFile(t, filepath.Join(root, "free-name"), "mine")
}

func TestTrashRestoreCollisionAndConfirmedPurge(t *testing.T) {
	root, fs := editRoot(t)
	expectStatus(t, fs, createOp, request{path: "folder", kind: "directory"}, ok)
	writeTestFile(t, filepath.Join(root, "folder", "note"), "the subtree remains")
	first := expectStatus(t, fs, trashOp, request{path: "folder"}, ok).(recoveryReceipt)
	if _, err := os.Stat(filepath.Join(root, "folder")); !os.IsNotExist(err) {
		t.Fatalf("trashed folder still visible: %v", err)
	}
	expectStatus(t, fs, createOp, request{path: "folder", kind: "directory"}, ok)
	expectStatus(t, fs, restoreOp, request{id: first.RecoveryID}, conflict)
	assertFile(t, filepath.Join(root, trashName, first.RecoveryID, trashPayload, "note"), "the subtree remains")
	if err := os.Remove(filepath.Join(root, "folder")); err != nil {
		t.Fatal(err)
	}
	expectStatus(t, fs, restoreOp, request{id: first.RecoveryID}, ok)
	assertFile(t, filepath.Join(root, "folder", "note"), "the subtree remains")

	second := expectStatus(t, fs, trashOp, request{path: "folder"}, ok).(recoveryReceipt)
	writeTestFile(t, filepath.Join(root, "extra"), "extra")
	third := expectStatus(t, fs, trashOp, request{path: "extra"}, ok).(recoveryReceipt)
	expectStatus(t, fs, emptyTrashOp, request{ids: []string{second.RecoveryID}}, conflict)
	items := expectStatus(t, fs, listTrashOp, request{}, ok).(recoveryList)
	if len(items.Entries) != 2 {
		t.Fatal("stale purge confirmation removed retained versions")
	}
	purgeTestReferences(t, fs, second.RecoveryID)
	purgeTestReferences(t, fs, third.RecoveryID)
	removed := expectStatus(t, fs, emptyTrashOp, request{ids: []string{second.RecoveryID, third.RecoveryID}}, ok).(purgeReceipt)
	if removed.Count != 2 || len(expectStatus(t, fs, listTrashOp, request{}, ok).(recoveryList).Entries) != 0 {
		t.Fatal("confirmed purge did not report the removed count")
	}
}

func TestChunkBoundsReceiptAndInterruptedUpload(t *testing.T) {
	root, fs := editRoot(t)
	filename := filepath.Join(root, "large")
	writeTestFile(t, filename, "unchanged")
	initial := expectStatus(t, fs, readOp, request{path: "large"}, ok).(content)
	data := bytes.Repeat([]byte("x"), maxFile)
	startTestWrite(t, fs, "large", initial.Revision, data)
	expectStatus(t, fs, chunkOp, request{offset: 1, data: data[:maxRead]}, invalid)
	expectStatus(t, fs, chunkOp, request{offset: 0, data: data[:maxRead+1]}, invalid)
	expectStatus(t, fs, chunkOp, request{offset: 0, data: data[:maxRead]}, ok)
	failedStage := fs.stage.temporary
	fs.closeStage() // EOF cleanup used by main.
	assertFile(t, filename, "unchanged")
	if _, err := os.Stat(filepath.Join(root, failedStage)); !os.IsNotExist(err) {
		t.Fatalf("interrupted upload left staging behind: %v", err)
	}

	stageTestWrite(t, fs, "large", initial.Revision, data)
	receipt := expectStatus(t, fs, commitOp, request{}, ok).(editReceipt)
	want := hexDigest(sha256.Sum256(data))
	for offset := 0; offset < maxFile; offset += maxRead {
		chunk := expectStatus(t, fs, readOp, request{path: "large", offset: offset}, ok).(content)
		if chunk.Offset != offset || chunk.Total != maxFile || len(chunk.Data) != maxRead ||
			chunk.Revision != receipt.Revision || chunk.SHA256 != want ||
			!bytes.Equal(chunk.Data, data[offset:offset+maxRead]) {
			t.Fatal("chunk sequence or payload integrity failed")
		}
	}
	expectStatus(t, fs, readOp, request{path: "large", offset: maxRead}, invalid)
	expectStatus(t, fs, beginOp, request{path: "large", expected: receipt.Revision, size: 1, sha256: strings.Repeat("0", 64)}, ok)
	expectStatus(t, fs, chunkOp, request{data: []byte("x")}, ok)
	expectStatus(t, fs, commitOp, request{}, conflict)
	matching := expectStatus(t, fs, readOp, request{path: "large"}, ok).(content)
	if matching.Revision != receipt.Revision {
		t.Fatal("bad upload digest changed the published inode")
	}
}

func TestMutationPathAndRecoveryBoundaries(t *testing.T) {
	root, fs := editRoot(t)
	outside := t.TempDir()
	target := filepath.Join(outside, "note")
	writeTestFile(t, target, "outside")
	if err := os.Symlink(outside, filepath.Join(root, "escape")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, filepath.Join(root, "link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(target, filepath.Join(root, "hardlink")); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(root, "inside"), "inside")
	digest := strings.Repeat("a", 64)
	for _, name := range []string{"escape/note", "link", "hardlink", "../note", target} {
		expectStatus(t, fs, beginOp, request{path: name, expected: digest, sha256: digest}, denied)
		expectStatus(t, fs, renameOp, request{path: name, destination: "replacement"}, denied)
		expectStatus(t, fs, trashOp, request{path: name}, denied)
	}
	for _, name := range []string{"escape/nonexistent", "../nonexistent", target} {
		expectStatus(t, fs, createOp, request{path: name, kind: "file"}, denied)
		expectStatus(t, fs, createOp, request{path: name, kind: "directory"}, denied)
		expectStatus(t, fs, renameOp, request{path: "inside", destination: name}, denied)
	}
	expectStatus(t, fs, createOp, request{path: "link", kind: "file"}, conflict)
	expectStatus(t, fs, createOp, request{path: "hardlink", kind: "file"}, conflict)
	expectStatus(t, fs, renameOp, request{path: "inside", destination: "link"}, conflict)
	expectStatus(t, fs, renameOp, request{path: "inside", destination: "hardlink"}, conflict)
	assertFile(t, target, "outside")
	assertFile(t, filepath.Join(root, "inside"), "inside")

	recovery := expectStatus(t, fs, trashOp, request{path: "inside"}, ok).(recoveryReceipt)
	payload := filepath.Join(root, trashName, recovery.RecoveryID, trashPayload)
	moved := filepath.Join(root, "retained-by-fixture")
	if err := os.Rename(payload, moved); err != nil {
		t.Fatal(err)
	}
	for index, link := range []func() error{
		func() error { return os.Symlink(target, payload) },
		func() error { return os.Link(target, payload) },
	} {
		t.Run(fmt.Sprint(index), func(t *testing.T) {
			if err := link(); err != nil {
				t.Fatal(err)
			}
			expectStatus(t, fs, readRecoveryOp, request{id: recovery.RecoveryID}, denied)
			expectStatus(t, fs, restoreOp, request{id: recovery.RecoveryID}, denied)
			expectStatus(t, fs, emptyTrashOp, request{ids: []string{recovery.RecoveryID}}, denied)
			if err := os.Remove(payload); err != nil {
				t.Fatal(err)
			}
		})
	}
	if err := os.Rename(moved, payload); err != nil {
		t.Fatal(err)
	}
	assertFile(t, target, "outside")
	expectStatus(t, fs, restoreOp, request{id: recovery.RecoveryID}, ok)
	assertFile(t, filepath.Join(root, "inside"), "inside")
}

func TestOpenat2RefusesNestedMountWithoutReadingIt(t *testing.T) {
	var root, proc unix.Stat_t
	if err := unix.Stat("/", &root); err != nil {
		t.Fatal(err)
	}
	if err := unix.Lstat("/proc", &proc); err != nil || proc.Dev == root.Dev {
		t.Skip("no separate proc mount is available for the kernel boundary test")
	}
	fs, err := openRoot("/")
	if err != nil {
		t.Fatal(err)
	}
	defer fs.close()
	if _, code := fs.access(listOp, request{path: "proc"}); code != denied {
		t.Fatalf("nested mount admitted: %d", code)
	}
	// Exercise write parent resolution without taking a lock outside the fixture.
	if _, _, err := fs.parent("proc/disposable-fixture"); fsStatus(err) != denied {
		t.Fatalf("write parent crossed a mount boundary: %v", err)
	}
}

func TestInterruptedRecoveryReservationsDoNotExhaustWrites(t *testing.T) {
	root, fs := editRoot(t)
	writeTestFile(t, filepath.Join(root, "deleted"), "intact even when slots are full")
	first := expectStatus(t, fs, trashOp, request{path: "deleted"}, ok).(recoveryReceipt)
	recovery := filepath.Join(root, trashName)
	unknown := make(map[string]string)
	var empty []string
	for i := range maxTrash - 1 {
		id := fmt.Sprintf("%032x", i)
		slot := filepath.Join(recovery, id)
		if err := os.Mkdir(slot, 0700); err != nil {
			t.Fatal(err)
		}
		record := filepath.Join(slot, trashMetadata)
		switch i {
		case 0:
			filename := filepath.Join(slot, "unexpected")
			writeTestFile(t, filename, "leave this exact content alone")
			unknown[filename] = "leave this exact content alone"
		case 1:
			if err := os.WriteFile(record, []byte("{"), 0600); err != nil {
				t.Fatal(err)
			}
			unknown[record] = "{"
		case 2:
			data := fmt.Appendf(nil, `{"id":%q,"path":"replaced","kind":"file","reason":"deleted"}`, id)
			if err := os.WriteFile(record, data, 0600); err != nil {
				t.Fatal(err)
			}
			empty = append(empty, slot)
		case 3:
			if err := os.WriteFile(record, nil, 0600); err != nil {
				t.Fatal(err)
			}
			empty = append(empty, slot)
		case 4:
			if err := os.Symlink(filepath.Join(root, "outside-metadata"), record); err != nil {
				t.Fatal(err)
			}
		case 5:
			if err := os.WriteFile(record, nil, 0400); err != nil {
				t.Fatal(err)
			}
			unknown[record] = ""
		default:
			empty = append(empty, slot)
		}
	}

	items := expectStatus(t, fs, listTrashOp, request{}, ok).(recoveryList)
	if len(items.Entries) != 1 || items.slots != maxTrash {
		t.Fatalf("uncleaned reservation fixture not full: %+v", items)
	}
	writeTestFile(t, filepath.Join(root, "replaced"), "prior bytes")
	initial := expectStatus(t, fs, readOp, request{path: "replaced"}, ok).(content)
	stageTestWrite(t, fs, "replaced", initial.Revision, []byte("current bytes"))
	second := expectStatus(t, fs, commitOp, request{}, ok).(editReceipt)
	for _, slot := range empty {
		if _, err := os.Lstat(slot); !os.IsNotExist(err) {
			t.Fatalf("provably empty preparation slot was retained: %v", err)
		}
	}
	for name, content := range unknown {
		assertFile(t, name, content)
	}
	link := filepath.Join(recovery, fmt.Sprintf("%032x", 4), trashMetadata)
	if target, err := os.Readlink(link); err != nil || target != filepath.Join(root, "outside-metadata") {
		t.Fatal("reclamation changed the symlink metadata fixture")
	}
	assertFile(t, filepath.Join(root, "replaced"), "current bytes")
	for _, retained := range []struct{ id, want string }{
		{first.RecoveryID, "intact even when slots are full"},
		{second.RecoveryID, "prior bytes"},
	} {
		receipt := expectStatus(t, fs, readRecoveryOp, request{id: retained.id}, ok).(content)
		if string(receipt.Data) != retained.want {
			t.Fatal("reclamation changed a recovery payload")
		}
	}
}

func TestDirectoryMutationReclaimsOnlyAbandonedStage(t *testing.T) {
	root, upload := openTestRoot(t)
	mover, err := openRoot(root)
	if err != nil {
		t.Fatal(err)
	}
	defer mover.close()
	install := t.TempDir()
	attachInstall(t, upload, install)
	attachInstall(t, mover, install)
	expectStatus(t, mover, createOp, request{path: "folder", kind: "directory"}, ok)
	writeTestFile(t, filepath.Join(root, "folder", "note"), "published bytes")
	before := expectStatus(t, upload, readOp, request{path: "folder/note"}, ok).(content)
	startTestWrite(t, upload, "folder/note", before.Revision, []byte("incomplete upload"))
	expectStatus(t, upload, chunkOp, request{offset: 0, data: []byte("incomplete")}, ok)

	stage := upload.stage
	stagingPath := filepath.Join(root, "folder", stage.temporary)
	expectStatus(t, mover, renameOp, request{path: "folder", destination: "renamed"}, conflict)
	expectStatus(t, mover, trashOp, request{path: "folder"}, conflict)
	assertFile(t, stagingPath, "incomplete")
	assertFile(t, filepath.Join(root, "folder", "note"), "published bytes")

	// A terminated process loses its descriptors without running closeStage.
	if err := stage.file.Close(); err != nil {
		t.Fatal(err)
	}
	if err := unix.Close(stage.parent); err != nil {
		t.Fatal(err)
	}
	upload.stage = nil
	expectStatus(t, mover, renameOp, request{path: "folder", destination: "renamed"}, ok)
	if _, err := os.Lstat(filepath.Join(root, "renamed", stage.temporary)); !os.IsNotExist(err) {
		t.Fatalf("orphaned upload stayed in the folder: %v", err)
	}
	assertFile(t, filepath.Join(root, "renamed", "note"), "published bytes")

	unknown := filepath.Join(root, "renamed", stagePrefix+"not-an-id")
	writeTestFile(t, unknown, "keep unknown files")
	expectStatus(t, mover, trashOp, request{path: "renamed"}, denied)
	assertFile(t, unknown, "keep unknown files")
	if err := os.Remove(unknown); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(root, "renamed", "note")
	hardlink := filepath.Join(root, "renamed", stagePrefix+strings.Repeat("a", 32))
	if err := os.Link(target, hardlink); err != nil {
		t.Fatal(err)
	}
	expectStatus(t, mover, trashOp, request{path: "renamed"}, denied)
	assertFile(t, hardlink, "published bytes")
	assertFile(t, target, "published bytes")
	if err := os.Remove(hardlink); err != nil {
		t.Fatal(err)
	}
	receipt := expectStatus(t, mover, trashOp, request{path: "renamed"}, ok).(recoveryReceipt)
	expectStatus(t, mover, restoreOp, request{id: receipt.RecoveryID}, ok)
	assertFile(t, target, "published bytes")
}
