package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func transactionTestChange(name, kind, before, after string) transactionChange {
	c := transactionChange{Path: name, Kind: kind}
	if kind != "create" {
		c.ExpectedSHA256 = hexDigest(sha256.Sum256([]byte(before)))
	}
	if kind != "delete" {
		c.Size = len(after)
		c.SHA256 = hexDigest(sha256.Sum256([]byte(after)))
	}
	return c
}

func transactionTestStage(t *testing.T, f *filesystem, changes []transactionChange, data []string) string {
	t.Helper()
	id, err := newID()
	if err != nil {
		t.Fatal(err)
	}
	expectStatus(t, f, beginTransactionOp, request{operationID: id, changes: changes}, ok)
	for i, s := range data {
		for offset := 0; offset < len(s); offset += maxRead {
			expectStatus(t, f, transactionChunkOp, request{index: i, offset: offset, data: []byte(s[offset:min(offset+maxRead, len(s))])}, ok)
		}
	}
	return id
}

func transactionTestBundle(t *testing.T) (string, *filesystem, []transactionChange, []string) {
	t.Helper()
	root, f := editRoot(t)
	if err := os.Mkdir(filepath.Join(root, "nested"), 0700); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(root, "modify"), "old modify")
	writeTestFile(t, filepath.Join(root, "nested", "delete"), "old delete")
	return root, f, []transactionChange{
		transactionTestChange("create", "create", "", "new create"),
		transactionTestChange("modify", "modify", "old modify", "new modify"),
		transactionTestChange("nested/delete", "delete", "old delete", ""),
	}, []string{"new create", "new modify", ""}
}

func transactionTestBefore(t *testing.T, root string) {
	t.Helper()
	if _, err := os.Lstat(filepath.Join(root, "create")); !os.IsNotExist(err) {
		t.Fatalf("create remains: %v", err)
	}
	assertFile(t, filepath.Join(root, "modify"), "old modify")
	assertFile(t, filepath.Join(root, "nested", "delete"), "old delete")
}

func TestTransactionCreateModifyDeleteAndWholeUndo(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	id := transactionTestStage(t, f, changes, data)
	r := expectStatus(t, f, commitTransactionOp, request{}, ok).(transactionReceipt)
	if r.ID != id || r.State != "committed" || !r.UndoAvailable || len(r.Files) != 3 {
		t.Fatalf("bad receipt: %#v", r)
	}
	assertFile(t, filepath.Join(root, "create"), "new create")
	assertFile(t, filepath.Join(root, "modify"), "new modify")
	if _, err := os.Lstat(filepath.Join(root, "nested", "delete")); !os.IsNotExist(err) {
		t.Fatal("delete not published")
	}
	info, err := os.Stat(filepath.Join(root, "modify"))
	if err != nil || info.Mode().Perm() != 0640 {
		t.Fatal("mode lost")
	}
	undoID, _ := newID()
	r = expectStatus(t, f, undoTransactionOp, request{id: id, operationID: undoID}, ok).(transactionReceipt)
	if r.State != "undone" || r.ID != id || r.UndoAvailable {
		t.Fatalf("bad undo: %#v", r)
	}
	if r.Files[0].Kind != "delete" || r.Files[0].SHA256 != "" || r.Files[1].SHA256 != changes[1].ExpectedSHA256 || r.Files[2].Kind != "create" || r.Files[2].SHA256 != changes[2].ExpectedSHA256 {
		t.Fatal("undo receipt did not describe restored files")
	}
	transactionTestBefore(t, root)
	next, _ := newID()
	expectStatus(t, f, undoTransactionOp, request{id: id, operationID: next}, conflict)
	recovered := expectStatus(t, f, recoverTransactionsOp, request{}, ok).(transactionRecovery)
	if len(recovered.Entries) != 2 {
		t.Fatal("missing undo journal")
	}
}

func TestTransactionStaleBaseRefusesWholeBundle(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	id := transactionTestStage(t, f, changes, data)
	writeTestFile(t, filepath.Join(root, "nested", "delete"), "external")
	r := expectStatus(t, f, commitTransactionOp, request{}, conflict).(transactionReceipt)
	if r.ID != id || r.StalePath != "nested/delete" {
		t.Fatalf("missing stale path: %#v", r)
	}
	if _, err := os.Stat(filepath.Join(root, "create")); !os.IsNotExist(err) {
		t.Fatal("partial create")
	}
	assertFile(t, filepath.Join(root, "modify"), "old modify")
	assertFile(t, filepath.Join(root, "nested", "delete"), "external")
}

func TestTransactionAllFinalPreflightBeforeFirstPublication(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	transactionTestStage(t, f, changes, data)
	f.transactionFault = func(point string, index int) bool {
		if point == "before-publication" {
			writeTestFile(t, filepath.Join(root, "nested", "delete"), "external")
		}
		return false
	}
	r := expectStatus(t, f, commitTransactionOp, request{}, conflict).(transactionReceipt)
	if r.StalePath != "nested/delete" {
		t.Fatal("missing final stale path")
	}
	if _, err := os.Stat(filepath.Join(root, "create")); !os.IsNotExist(err) {
		t.Fatal("published before complete preflight")
	}
	assertFile(t, filepath.Join(root, "modify"), "old modify")
	assertFile(t, filepath.Join(root, "nested", "delete"), "external")
}

func TestTransactionFailureRollsBackEveryPublicationPrefix(t *testing.T) {
	for failure := range 3 {
		t.Run(fmt.Sprint(failure), func(t *testing.T) {
			root, f, changes, data := transactionTestBundle(t)
			transactionTestStage(t, f, changes, data)
			f.transactionFault = func(point string, index int) bool { return point == "fail-publication" && index == failure }
			r := expectStatus(t, f, commitTransactionOp, request{}, ok).(transactionReceipt)
			if r.State != "rolled-back" || r.UndoAvailable {
				t.Fatalf("incorrect rollback receipt: %#v", r)
			}
			transactionTestBefore(t, root)
		})
	}
}

func TestTransactionUndoCASIsWholeBundle(t *testing.T) {
	for _, changed := range []string{"create", "modify", "nested/delete"} {
		t.Run(changed, func(t *testing.T) {
			root, f, changes, data := transactionTestBundle(t)
			id := transactionTestStage(t, f, changes, data)
			expectStatus(t, f, commitTransactionOp, request{}, ok)
			writeTestFile(t, filepath.Join(root, changed), "external")
			undoID, _ := newID()
			r := expectStatus(t, f, undoTransactionOp, request{id: id, operationID: undoID}, conflict).(transactionReceipt)
			if r.StalePath != changed {
				t.Fatalf("wrong stale path: %#v", r)
			}
			for _, name := range []string{"create", "modify"} {
				want := "new " + name
				if name == changed {
					want = "external"
				}
				assertFile(t, filepath.Join(root, name), want)
			}
			if changed == "nested/delete" {
				assertFile(t, filepath.Join(root, changed), "external")
			}
		})
	}
}

func TestTransactionUndoRefusesIdenticalBytesOnDifferentInode(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	id := transactionTestStage(t, f, changes, data)
	expectStatus(t, f, commitTransactionOp, request{}, ok)
	writeTestFile(t, filepath.Join(root, "replacement"), "new modify")
	if err := os.Rename(filepath.Join(root, "replacement"), filepath.Join(root, "modify")); err != nil {
		t.Fatal(err)
	}
	undoID, _ := newID()
	expectStatus(t, f, undoTransactionOp, request{id: id, operationID: undoID}, conflict)
	assertFile(t, filepath.Join(root, "create"), "new create")
}

func TestTransactionDirectWriterRacesRetainForeignBytesAndBlock(t *testing.T) {
	for _, race := range []string{"replace-before-exchange", "write-after-exchange", "write-old-handle", "replace-during-rollback"} {
		t.Run(race, func(t *testing.T) {
			root, f, changes, data := transactionTestBundle(t)
			held, err := os.OpenFile(filepath.Join(root, "modify"), os.O_WRONLY, 0)
			if err != nil {
				t.Fatal(err)
			}
			defer held.Close()
			id := transactionTestStage(t, f, changes, data)
			f.transactionFault = func(point string, index int) bool {
				if race == "replace-before-exchange" && point == "before-rename" && index == 1 {
					writeTestFile(t, filepath.Join(root, "replacement"), "foreign bytes")
					if err := os.Rename(filepath.Join(root, "replacement"), filepath.Join(root, "modify")); err != nil {
						t.Fatal(err)
					}
				}
				if race == "write-after-exchange" && point == "after-publication" && index == 1 {
					writeTestFile(t, filepath.Join(root, "modify"), "foreign bytes")
				}
				if race == "write-old-handle" && point == "after-publication" && index == 1 {
					if _, err := held.WriteAt([]byte("foreign bytes"), 0); err != nil {
						t.Fatal(err)
					}
					if err := held.Sync(); err != nil {
						t.Fatal(err)
					}
				}
				if race == "replace-during-rollback" && point == "fail-publication" && index == 2 {
					return true
				}
				if race == "replace-during-rollback" && point == "before-rollback-rename" && index == 1 {
					writeTestFile(t, filepath.Join(root, "replacement"), "foreign bytes")
					if err := os.Rename(filepath.Join(root, "replacement"), filepath.Join(root, "modify")); err != nil {
						t.Fatal(err)
					}
				}
				return false
			}
			r := expectStatus(t, f, commitTransactionOp, request{}, uncertain).(transactionReceipt)
			if r.State != "uncertain" || r.UndoAvailable {
				t.Fatalf("ambiguous race reported success: %#v", r)
			}
			preserved := false
			for _, name := range []string{"modify", transactionStage(id, 1)} {
				b, err := os.ReadFile(filepath.Join(root, name))
				if err == nil && string(b) == "foreign bytes" {
					preserved = true
				}
			}
			if !preserved {
				t.Fatal("foreign writer bytes lost")
			}
			expectStatus(t, f, createOp, request{path: "blocked", kind: "file"}, uncertain)
			if _, err := os.Stat(filepath.Join(root, "blocked")); !os.IsNotExist(err) {
				t.Fatal("mutation accepted after uncertainty")
			}
			reopened, err := openRoot(root)
			if err != nil {
				t.Fatal(err)
			}
			defer reopened.close()
			install := t.TempDir()
			attachInstall(t, reopened, install)
			recovered := expectStatus(t, reopened, recoverTransactionsOp, request{}, ok).(transactionRecovery)
			if len(recovered.Entries) != 1 || recovered.Entries[0].State != "uncertain" {
				t.Fatal("foreign-write uncertainty lost during readback")
			}
		})
	}
}

func TestTransactionConfinementAndUnsafeKinds(t *testing.T) {
	for _, kind := range []string{"symlink", "hardlink", "directory", "fifo", "symlink-parent"} {
		t.Run(kind, func(t *testing.T) {
			root, f := editRoot(t)
			outside := t.TempDir()
			writeTestFile(t, filepath.Join(outside, "external"), "outside")
			name := "target"
			switch kind {
			case "symlink":
				if err := os.Symlink(filepath.Join(outside, "external"), filepath.Join(root, name)); err != nil {
					t.Fatal(err)
				}
			case "hardlink":
				if err := os.Link(filepath.Join(outside, "external"), filepath.Join(root, name)); err != nil {
					t.Fatal(err)
				}
			case "directory":
				if err := os.Mkdir(filepath.Join(root, name), 0700); err != nil {
					t.Fatal(err)
				}
			case "fifo":
				if err := unix.Mkfifo(filepath.Join(root, name), 0600); err != nil {
					t.Fatal(err)
				}
			case "symlink-parent":
				if err := os.Symlink(outside, filepath.Join(root, "redirect")); err != nil {
					t.Fatal(err)
				}
				name = "redirect/external"
			}
			transactionTestStage(t, f, []transactionChange{transactionTestChange(name, "modify", "outside", "new")}, []string{"new"})
			expectStatus(t, f, commitTransactionOp, request{}, denied)
			assertFile(t, filepath.Join(outside, "external"), "outside")
		})
	}
}

func TestTransactionParentReplacementRefusesRecovery(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	id := transactionTestStage(t, f, changes, data)
	f.transactionFault = func(point string, index int) bool { return point == "after-publication" && index == 0 }
	expectStatus(t, f, commitTransactionOp, request{}, uncertain)
	if err := os.Rename(filepath.Join(root, "nested"), filepath.Join(root, "moved")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(root, "nested"), 0700); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(root, "nested", "delete"), "foreign parent")
	reopened, err := openRoot(root)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.close()
	attachInstall(t, reopened, t.TempDir())
	recovered := expectStatus(t, reopened, recoverTransactionsOp, request{}, ok).(transactionRecovery)
	if len(recovered.Entries) != 1 || recovered.Entries[0].State != "uncertain" {
		t.Fatal("parent-replacement uncertainty lost during readback")
	}
	assertFile(t, filepath.Join(root, "nested", "delete"), "foreign parent")
	assertFile(t, filepath.Join(root, "moved", "delete"), "old delete")
	if _, err := os.Stat(filepath.Join(root, transactionDirectory, id, checkpointMetadata)); err != nil {
		t.Fatal("journal lost")
	}
}

func TestTransactionChunksBoundsAndDigest(t *testing.T) {
	_, f := editRoot(t)
	data := strings.Repeat("x", maxRead+3)
	id, _ := newID()
	c := transactionTestChange("large", "create", "", data)
	expectStatus(t, f, beginTransactionOp, request{operationID: id, changes: []transactionChange{c}}, ok)
	expectStatus(t, f, transactionChunkOp, request{index: 0, offset: 1, data: []byte("x")}, invalid)
	expectStatus(t, f, transactionChunkOp, request{index: 1, offset: 0, data: []byte("x")}, invalid)
	expectStatus(t, f, transactionChunkOp, request{index: 0, offset: 0, data: []byte(data)}, invalid)
	expectStatus(t, f, transactionChunkOp, request{index: 0, offset: 0, data: []byte(data[:maxRead])}, ok)
	expectStatus(t, f, transactionChunkOp, request{index: 0, offset: maxRead, data: []byte("bad")}, ok)
	expectStatus(t, f, commitTransactionOp, request{}, invalid)
	transactionTestStage(t, f, []transactionChange{c}, []string{data})
	expectStatus(t, f, commitTransactionOp, request{}, ok)
}

func TestTransactionWriterLockAndStaleCooperatingWriter(t *testing.T) {
	root, first, changes, data := transactionTestBundle(t)
	second, err := openRoot(root)
	if err != nil {
		t.Fatal(err)
	}
	defer second.close()
	fd, err := unix.Dup(first.install)
	if err != nil {
		t.Fatal(err)
	}
	second.install = fd
	transactionTestStage(t, first, changes, data)
	transactionTestStage(t, second, changes, data)
	_, code := first.withLock(func() (any, status) {
		expectStatus(t, second, commitTransactionOp, request{}, conflict)
		return nil, ok
	})
	if code != ok {
		t.Fatal(code)
	}
	expectStatus(t, first, commitTransactionOp, request{}, ok)
	expectStatus(t, second, commitTransactionOp, request{}, conflict)
}

func TestTransactionCrashRecovery(t *testing.T) {
	for _, point := range []string{"before-publication", "after-publication-0", "after-publication-1", "after-publication-2", "after-commit"} {
		t.Run(point, func(t *testing.T) {
			root, f, _, _ := transactionTestBundle(t)
			install := t.TempDir()
			cmd := exec.Command(os.Args[0], "-test.run=^TestTransactionCrashChild$", "-test.v")
			cmd.Env = append(os.Environ(), "FUSION_TRANSACTION_CRASH_ROOT="+root, "FUSION_TRANSACTION_CRASH_INSTALL="+install, "FUSION_TRANSACTION_CRASH_POINT="+point)
			output, err := cmd.CombinedOutput()
			if exit, ok := err.(*exec.ExitError); !ok || exit.ExitCode() != 31 {
				t.Fatalf("child did not stop at journal boundary: %v %s", err, output)
			}
			r := expectStatus(t, f, recoverTransactionsOp, request{}, ok).(transactionRecovery)
			if len(r.Entries) != 1 {
				t.Fatalf("missing recovered journal: %#v", r)
			}
			want := "rolled-back"
			if point == "after-commit" {
				want = "committed"
			}
			if r.Entries[0].State != want {
				t.Fatalf("wrong recovered state: %#v", r)
			}
			if want == "rolled-back" {
				transactionTestBefore(t, root)
			} else {
				assertFile(t, filepath.Join(root, "modify"), "new modify")
			}
		})
	}
}

func TestTransactionCrashChild(t *testing.T) {
	root := os.Getenv("FUSION_TRANSACTION_CRASH_ROOT")
	if root == "" {
		t.Skip("subprocess fixture")
	}
	f, err := openRoot(root)
	if err != nil {
		t.Fatal(err)
	}
	defer f.close()
	attachInstall(t, f, os.Getenv("FUSION_TRANSACTION_CRASH_INSTALL"))
	changes := []transactionChange{transactionTestChange("create", "create", "", "new create"), transactionTestChange("modify", "modify", "old modify", "new modify"), transactionTestChange("nested/delete", "delete", "old delete", "")}
	id := transactionTestStage(t, f, changes, []string{"new create", "new modify", ""})
	undo := os.Getenv("FUSION_TRANSACTION_CRASH_UNDO") == "1"
	if undo {
		expectStatus(t, f, commitTransactionOp, request{}, ok)
	}
	f.transactionFault = func(point string, index int) bool {
		if point == "after-publication" {
			point = fmt.Sprintf("%s-%d", point, index)
		}
		if point == os.Getenv("FUSION_TRANSACTION_CRASH_POINT") {
			os.Exit(31)
		}
		return false
	}
	if undo {
		undoID, _ := newID()
		expectStatus(t, f, undoTransactionOp, request{id: id, operationID: undoID}, ok)
	} else {
		expectStatus(t, f, commitTransactionOp, request{}, ok)
	}
	t.Fatal("fault point not reached")
}

func TestTransactionUndoCrashRecovery(t *testing.T) {
	for _, point := range []string{"before-publication", "after-publication-0", "after-publication-1", "after-publication-2", "after-commit"} {
		t.Run(point, func(t *testing.T) {
			root, f, _, _ := transactionTestBundle(t)
			cmd := exec.Command(os.Args[0], "-test.run=^TestTransactionCrashChild$", "-test.v")
			cmd.Env = append(os.Environ(), "FUSION_TRANSACTION_CRASH_ROOT="+root, "FUSION_TRANSACTION_CRASH_INSTALL="+t.TempDir(), "FUSION_TRANSACTION_CRASH_POINT="+point, "FUSION_TRANSACTION_CRASH_UNDO=1")
			output, err := cmd.CombinedOutput()
			if exit, ok := err.(*exec.ExitError); !ok || exit.ExitCode() != 31 {
				t.Fatalf("undo child did not stop: %v %s", err, output)
			}
			r := expectStatus(t, f, recoverTransactionsOp, request{}, ok).(transactionRecovery)
			if len(r.Entries) != 2 {
				t.Fatalf("missing undo journal: %#v", r)
			}
			states := map[string]int{}
			for _, item := range r.Entries {
				states[item.State]++
			}
			if point == "after-commit" {
				if states["undone"] != 1 || states["committed"] != 1 {
					t.Fatalf("undo commit not reconciled: %#v", r)
				}
				transactionTestBefore(t, root)
			} else {
				if states["committed"] != 1 || states["rolled-back"] != 1 {
					t.Fatalf("partial undo not rolled back: %#v", r)
				}
				assertFile(t, filepath.Join(root, "create"), "new create")
				assertFile(t, filepath.Join(root, "modify"), "new modify")
				if _, err := os.Stat(filepath.Join(root, "nested", "delete")); !os.IsNotExist(err) {
					t.Fatal("partial undo restored deleted target")
				}
			}
		})
	}
}

func TestTransactionRetentionNewest50AndPurgedUndo(t *testing.T) {
	root, f := editRoot(t)
	ids := make([]string, 60)
	for i := range ids {
		name := fmt.Sprintf("file-%d", i)
		ids[i] = transactionTestStage(t, f, []transactionChange{transactionTestChange(name, "create", "", "content")}, []string{"content"})
		expectStatus(t, f, commitTransactionOp, request{}, ok)
	}
	entries := expectStatus(t, f, recoverTransactionsOp, request{}, ok).(transactionRecovery).Entries
	if len(entries) != 50 {
		t.Fatalf("got %d retained, want 50", len(entries))
	}
	retained := map[string]bool{}
	for _, entry := range entries {
		retained[entry.ID] = true
	}
	for i, id := range ids {
		if retained[id] != (i >= 10) {
			t.Fatalf("wrong retention for apply %d", i)
		}
		assertFile(t, filepath.Join(root, fmt.Sprintf("file-%d", i)), "content")
	}
	undoID, _ := newID()
	expectStatus(t, f, undoTransactionOp, request{id: ids[0], operationID: undoID}, status(11))
	undoID, _ = newID()
	expectStatus(t, f, undoTransactionOp, request{id: ids[59], operationID: undoID}, ok)
	expectStatus(t, f, recoverTransactionsOp, request{}, ok)
}

func TestTransactionUndoPrivateSnapshotSurvivesOldHandleWriter(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	held, err := os.OpenFile(filepath.Join(root, "modify"), os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	id := transactionTestStage(t, f, changes, data)
	expectStatus(t, f, commitTransactionOp, request{}, ok)
	if _, err := held.WriteAt([]byte("foreign bytes"), 0); err != nil {
		t.Fatal(err)
	}
	if err := held.Sync(); err != nil {
		t.Fatal(err)
	}
	undoID, _ := newID()
	expectStatus(t, f, undoTransactionOp, request{id: id, operationID: undoID}, ok)
	transactionTestBefore(t, root)
	assertFile(t, filepath.Join(root, transactionDirectory, id, "displaced-1"), "foreign bytes")
}

func TestTransactionCompletedStagesDoNotBlockDirectoryRename(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	transactionTestStage(t, f, changes, data)
	expectStatus(t, f, commitTransactionOp, request{}, ok)
	expectStatus(t, f, renameOp, request{path: "nested", destination: "moved"}, ok)
	expectStatus(t, f, recoverTransactionsOp, request{}, ok)
	if _, err := os.Stat(filepath.Join(root, "moved")); err != nil {
		t.Fatal(err)
	}
}

func TestTransactionStartupRecoversBeforeServing(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	transactionTestStage(t, f, changes, data)
	f.transactionFault = func(point string, index int) bool { return point == "after-publication" && index == 1 }
	expectStatus(t, f, commitTransactionOp, request{}, uncertain)
	home := t.TempDir()
	base := filepath.Join(home, ".fusion-remote-helper")
	directory := filepath.Join(base, "v"+buildID, runtime.GOARCH)
	// The test binary uses the production launch layout only inside its disposable fixture.
	if err := os.MkdirAll(directory, 0700); err != nil {
		t.Fatal(err)
	}
	source, err := os.Open(os.Args[0])
	if err != nil {
		t.Fatal(err)
	}
	defer source.Close()
	executable := filepath.Join(directory, "fusion-remote-helper")
	destination, err := os.OpenFile(executable, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0700)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.Copy(destination, source); err != nil {
		destination.Close()
		t.Fatal(err)
	}
	if err := destination.Close(); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(executable, "-test.run=^TestTransactionStartupChild$", "-test.v")
	cmd.Env = append(os.Environ(), "FUSION_TRANSACTION_STARTUP_ROOT="+root)
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("startup fixture failed: %v %s", err, output)
	}
	transactionTestBefore(t, root)
}

func TestTransactionStartupChild(t *testing.T) {
	root := os.Getenv("FUSION_TRANSACTION_STARTUP_ROOT")
	if root == "" {
		t.Skip("subprocess fixture")
	}
	f, message, exit := startup(root, false)
	if exit != 0 {
		t.Fatalf("startup failed: %d %s", exit, message)
	}
	defer f.close()
	transactionTestBefore(t, root)
	r := expectStatus(t, f, recoverTransactionsOp, request{}, ok).(transactionRecovery)
	if len(r.Entries) != 1 || r.Entries[0].State != "rolled-back" {
		t.Fatalf("startup did not reconcile: %#v", r)
	}
}

func TestTransactionJournalPrivateAndTamperFailsClosed(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	id := transactionTestStage(t, f, changes, data)
	expectStatus(t, f, commitTransactionOp, request{}, ok)
	for _, name := range []string{transactionDirectory, filepath.Join(transactionDirectory, id), filepath.Join(transactionDirectory, id, checkpointMetadata), filepath.Join(transactionDirectory, id, transactionBefore(1))} {
		info, err := os.Stat(filepath.Join(root, name))
		if err != nil {
			t.Fatal(err)
		}
		want := os.FileMode(0600)
		if info.IsDir() {
			want = 0700
		}
		if info.Mode().Perm() != want {
			t.Fatal("nonprivate journal")
		}
	}
	file := filepath.Join(root, transactionDirectory, id, checkpointMetadata)
	raw, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	var journal transactionJournal
	if err := json.Unmarshal(raw, &journal); err != nil {
		t.Fatal(err)
	}
	journal.Files[0].Stage = "../outside"
	raw, err = json.Marshal(journal)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, raw, 0600); err != nil {
		t.Fatal(err)
	}
	expectStatus(t, f, createOp, request{path: "refused", kind: "file"}, denied)
	assertFile(t, filepath.Join(root, "modify"), "new modify")
}

func TestTransactionDuplicateJournalStateFailsClosed(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	id := transactionTestStage(t, f, changes, data)
	f.transactionFault = func(point string, index int) bool { return point == "after-publication" && index == 0 }
	expectStatus(t, f, commitTransactionOp, request{}, uncertain)
	name := filepath.Join(root, transactionDirectory, id, checkpointMetadata)
	raw, err := os.ReadFile(name)
	if err != nil {
		t.Fatal(err)
	}
	raw = bytes.Replace(raw, []byte(`"state":"prepared"`), []byte(`"state":"prepared","state":"committed"`), 1)
	if err := os.WriteFile(name, raw, 0600); err != nil {
		t.Fatal(err)
	}
	expectStatus(t, f, recoverTransactionsOp, request{}, denied)
	assertFile(t, filepath.Join(root, "create"), "new create")
	assertFile(t, filepath.Join(root, "modify"), "old modify")
}

func TestTransactionMissingChunkAndEmptyFiles(t *testing.T) {
	root, f := editRoot(t)
	transactionTestStage(t, f, []transactionChange{transactionTestChange("missing", "create", "", "abc")}, []string{"ab"})
	expectStatus(t, f, commitTransactionOp, request{}, invalid)
	if _, err := os.Stat(filepath.Join(root, "missing")); !os.IsNotExist(err) {
		t.Fatal("incomplete upload published")
	}
	transactionTestStage(t, f, []transactionChange{transactionTestChange("empty", "create", "", "")}, []string{""})
	expectStatus(t, f, commitTransactionOp, request{}, ok)
	got, err := os.ReadFile(filepath.Join(root, "empty"))
	if err != nil || !bytes.Equal(got, []byte{}) {
		t.Fatal("empty create failed")
	}
}

func TestTransactionSecondStageFailureCleansOwnedPreparation(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	id := transactionTestStage(t, f, changes, data)
	foreign := filepath.Join(root, transactionStage(id, 1))
	writeTestFile(t, foreign, "foreign reserved file")
	expectStatus(t, f, commitTransactionOp, request{}, conflict)
	if _, err := os.Stat(filepath.Join(root, transactionStage(id, 0))); !os.IsNotExist(err) {
		t.Fatal("owned first stage survived second-stage failure")
	}
	assertFile(t, foreign, "foreign reserved file")
	if _, err := os.Stat(filepath.Join(root, transactionDirectory, ".preparing-"+id)); !os.IsNotExist(err) {
		t.Fatal("abandoned preparation retained capacity")
	}
	transactionTestBefore(t, root)
}

func TestTransactionPreparationCrashIsReclaimed(t *testing.T) {
	for _, point := range []string{"after-private-image-0", "after-stage-0", "after-stage-1"} {
		t.Run(point, func(t *testing.T) {
			root, f, _, _ := transactionTestBundle(t)
			cmd := exec.Command(os.Args[0], "-test.run=^TestTransactionPreparationCrashChild$", "-test.v")
			cmd.Env = append(os.Environ(), "FUSION_TRANSACTION_PREPARATION_ROOT="+root, "FUSION_TRANSACTION_PREPARATION_INSTALL="+t.TempDir(), "FUSION_TRANSACTION_PREPARATION_POINT="+point)
			output, err := cmd.CombinedOutput()
			if exit, ok := err.(*exec.ExitError); !ok || exit.ExitCode() != 31 {
				t.Fatalf("preparation child did not stop: %v %s", err, output)
			}
			expectStatus(t, f, recoverTransactionsOp, request{}, ok)
			for _, directory := range []string{root, filepath.Join(root, transactionDirectory)} {
				names, err := os.ReadDir(directory)
				if err != nil {
					t.Fatal(err)
				}
				for _, name := range names {
					if strings.HasPrefix(name.Name(), stagePrefix) || strings.HasPrefix(name.Name(), ".preparing-") {
						t.Fatalf("preparation artifact survived restart: %s", name.Name())
					}
				}
			}
			transactionTestBefore(t, root)
		})
	}
}

func TestTransactionPreparationCrashChild(t *testing.T) {
	root := os.Getenv("FUSION_TRANSACTION_PREPARATION_ROOT")
	if root == "" {
		t.Skip("subprocess fixture")
	}
	f, err := openRoot(root)
	if err != nil {
		t.Fatal(err)
	}
	defer f.close()
	attachInstall(t, f, os.Getenv("FUSION_TRANSACTION_PREPARATION_INSTALL"))
	changes := []transactionChange{transactionTestChange("create", "create", "", "new create"), transactionTestChange("modify", "modify", "old modify", "new modify")}
	transactionTestStage(t, f, changes, []string{"new create", "new modify"})
	f.transactionFault = func(point string, index int) bool {
		if fmt.Sprintf("%s-%d", point, index) == os.Getenv("FUSION_TRANSACTION_PREPARATION_POINT") {
			os.Exit(31)
		}
		return false
	}
	expectStatus(t, f, commitTransactionOp, request{}, ok)
	t.Fatal("preparation fault not reached")
}

func TestTransactionUncertainRecoveryIsStructuredReadback(t *testing.T) {
	root, f, changes, data := transactionTestBundle(t)
	id := transactionTestStage(t, f, changes, data)
	f.transactionFault = func(point string, index int) bool {
		if point == "before-rename" && index == 1 {
			writeTestFile(t, filepath.Join(root, "modify"), "foreign content")
		}
		return false
	}
	expectStatus(t, f, commitTransactionOp, request{}, uncertain)
	r := expectStatus(t, f, recoverTransactionsOp, request{}, ok).(transactionRecovery)
	if len(r.Entries) != 1 || r.Entries[0].ID != id || r.Entries[0].State != "uncertain" || r.Entries[0].UndoAvailable {
		t.Fatal("uncertain receipt missing")
	}
	expectStatus(t, f, createOp, request{path: "blocked", kind: "file"}, uncertain)
}

func TestTransactionManyAbandonedPreparationsDoNotConsumeJournalQuota(t *testing.T) {
	root, f := editRoot(t)
	dir, err := f.openTransactionDirectory(true)
	if err != nil {
		t.Fatal(err)
	}
	unix.Close(dir)
	for i := 0; i < maxTransactions*3; i++ {
		id, _ := newID()
		if err := os.Mkdir(filepath.Join(root, transactionDirectory, ".preparing-"+id), 0700); err != nil {
			t.Fatal(err)
		}
	}
	r := expectStatus(t, f, recoverTransactionsOp, request{}, ok).(transactionRecovery)
	if len(r.Entries) != 0 {
		t.Fatal("preparations became committed journal entries")
	}
	names, err := os.ReadDir(filepath.Join(root, transactionDirectory))
	if err != nil || len(names) != 0 {
		t.Fatal("abandoned preparations retained quota")
	}
}

func TestTransactionPreparationCleanupPreservesUnknownFiles(t *testing.T) {
	root, f := editRoot(t)
	dir, err := f.openTransactionDirectory(true)
	if err != nil {
		t.Fatal(err)
	}
	unix.Close(dir)
	id, _ := newID()
	preparation := filepath.Join(root, transactionDirectory, ".preparing-"+id)
	if err := os.Mkdir(preparation, 0700); err != nil {
		t.Fatal(err)
	}
	foreign := filepath.Join(preparation, "foreign")
	writeTestFile(t, foreign, "preserve me")
	expectStatus(t, f, recoverTransactionsOp, request{}, denied)
	assertFile(t, foreign, "preserve me")
}

func TestTransactionRevalidatesParentImmediatelyBeforeRename(t *testing.T) {
	for _, phase := range []string{"apply", "rollback"} {
		t.Run(phase, func(t *testing.T) {
			root, f := editRoot(t)
			if err := os.Mkdir(filepath.Join(root, "nested"), 0700); err != nil {
				t.Fatal(err)
			}
			writeTestFile(t, filepath.Join(root, "nested", "a"), "old a")
			writeTestFile(t, filepath.Join(root, "nested", "b"), "old b")
			transactionTestStage(t, f, []transactionChange{transactionTestChange("nested/a", "modify", "old a", "new a"), transactionTestChange("nested/b", "modify", "old b", "new b")}, []string{"new a", "new b"})
			outside := filepath.Join(t.TempDir(), "relocated")
			moved := false
			f.transactionFault = func(point string, index int) bool {
				if phase == "rollback" && point == "fail-publication" && index == 1 {
					return true
				}
				if !moved && index == 0 && (phase == "apply" && point == "before-rename" || phase == "rollback" && point == "before-rollback-rename") {
					if err := os.Rename(filepath.Join(root, "nested"), outside); err != nil {
						t.Fatal(err)
					}
					moved = true
				}
				return false
			}
			expectStatus(t, f, commitTransactionOp, request{}, uncertain)
			if !moved {
				t.Fatal("relocation injection not reached")
			}
			want := "old a"
			if phase == "rollback" {
				want = "new a"
			}
			assertFile(t, filepath.Join(outside, "a"), want)
			assertFile(t, filepath.Join(outside, "b"), "old b")
		})
	}
}

func TestTransactionParentRelocationAfterPublishFreezes(t *testing.T) {
	root, f := editRoot(t)
	if err := os.Mkdir(filepath.Join(root, "nested"), 0700); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(root, "nested", "a"), "old")
	id := transactionTestStage(t, f, []transactionChange{transactionTestChange("nested/a", "modify", "old", "new")}, []string{"new"})
	outside := filepath.Join(t.TempDir(), "relocated")
	moved := false
	f.transactionFault = func(point string, index int) bool {
		if point == "after-rename" && !moved {
			if err := os.Rename(filepath.Join(root, "nested"), outside); err != nil {
				t.Fatal(err)
			}
			moved = true
		}
		return false
	}
	expectStatus(t, f, commitTransactionOp, request{}, uncertain)
	if !moved {
		t.Fatal("relocation injection not reached")
	}
	assertFile(t, filepath.Join(outside, "a"), "new")
	r, code := f.openTransaction(id)
	if code != ok {
		t.Fatal(code)
	}
	defer r.close()
	if r.info.State != "uncertain" {
		t.Fatal("uncertainty not durable")
	}
	expectStatus(t, f, createOp, request{path: "blocked", kind: "file"}, uncertain)
}

func TestTransactionRetentionPreservesPendingUncertainAndForeignBytes(t *testing.T) {
	root, f := editRoot(t)
	protected := map[string]string{}
	for _, state := range []string{"prepared", "uncertain", "foreign"} {
		writeTestFile(t, filepath.Join(root, state), "before")
		id := transactionTestStage(t, f, []transactionChange{transactionTestChange(state, "modify", "before", "after")}, []string{"after"})
		expectStatus(t, f, commitTransactionOp, request{}, ok)
		protected[id] = state
	}
	// Seed pending/uncertain recovery records without invoking recovery: test pruning alone.
	for id, state := range protected {
		r, code := f.openTransaction(id)
		if code != ok {
			t.Fatal(code)
		}
		if state == "foreign" {
			writeTestFile(t, filepath.Join(root, transactionDirectory, id, "displaced-0"), "foreign bytes")
		} else {
			r.info.State, r.info.Retained = state, false
			if err := r.write(); err != nil {
				t.Fatal(err)
			}
		}
		r.close()
	}
	for i := 0; i < 60; i++ {
		name := fmt.Sprintf("fresh-%d", i)
		id, _ := newID()
		body, code := f.commitTransaction(&transactionUpload{id: id, changes: []transactionChange{transactionTestChange(name, "create", "", "new")}, data: [][]byte{[]byte("new")}})
		if code != ok || body.(transactionReceipt).State != "committed" {
			t.Fatalf("commit %d: %v %#v", i, code, body)
		}
	}
	ids, code := f.transactionIDs(false)
	if code != ok || len(ids) != 53 {
		t.Fatalf("protected retention: %d %v", len(ids), code)
	}
	for id, state := range protected {
		r, code := f.openTransaction(id)
		if code != ok {
			t.Fatalf("protected %s purged", state)
		}
		if state != "foreign" && r.info.State != state {
			t.Fatal("pending record mutated by purge")
		}
		r.close()
		if state == "foreign" {
			assertFile(t, filepath.Join(root, transactionDirectory, id, "displaced-0"), "foreign bytes")
		}
	}
}

func TestTransactionRetentionPurgeInterruptionResumes(t *testing.T) {
	for _, point := range []string{"after-purge-rename", "after-purge-unlink"} {
		t.Run(point, func(t *testing.T) {
			root, f := editRoot(t)
			first := ""
			for i := 0; i < 50; i++ {
				name := fmt.Sprintf("file-%d", i)
				writeTestFile(t, filepath.Join(root, name), "before")
				id := transactionTestStage(t, f, []transactionChange{transactionTestChange(name, "modify", "before", "after")}, []string{"after"})
				if i == 0 {
					first = id
				}
				expectStatus(t, f, commitTransactionOp, request{}, ok)
			}
			transactionTestStage(t, f, []transactionChange{transactionTestChange("last", "create", "", "new")}, []string{"new"})
			f.transactionFault = func(p string, _ int) bool { return p == point }
			expectStatus(t, f, commitTransactionOp, request{}, uncertain)
			f.transactionFault = nil
			entries := expectStatus(t, f, recoverTransactionsOp, request{}, ok).(transactionRecovery).Entries
			if len(entries) != 50 {
				t.Fatalf("retained %d", len(entries))
			}
			if _, err := os.Stat(filepath.Join(root, transactionDirectory, ".purging-"+first)); !os.IsNotExist(err) {
				t.Fatal("purge did not resume")
			}
			assertFile(t, filepath.Join(root, "file-0"), "after")
		})
	}
}

func TestTransactionRetentionInverseSurvivesOriginalPurge(t *testing.T) {
	_, f := editRoot(t)
	first := transactionTestStage(t, f, []transactionChange{transactionTestChange("first", "create", "", "old")}, []string{"old"})
	expectStatus(t, f, commitTransactionOp, request{}, ok)
	undo, _ := newID()
	expectStatus(t, f, undoTransactionOp, request{id: first, operationID: undo}, ok)
	for i := 0; i < 49; i++ {
		name := fmt.Sprintf("file-%d", i)
		transactionTestStage(t, f, []transactionChange{transactionTestChange(name, "create", "", "new")}, []string{"new"})
		expectStatus(t, f, commitTransactionOp, request{}, ok)
	}
	entries := expectStatus(t, f, recoverTransactionsOp, request{}, ok).(transactionRecovery).Entries
	if len(entries) != 50 {
		t.Fatalf("retained %d", len(entries))
	}
	if r, code := f.openTransaction(first); code != missing {
		if r != nil {
			r.close()
		}
		t.Fatal("original not purged")
	}
	found := false
	for _, entry := range entries {
		if entry.ID == undo {
			found = true
			if entry.UndoAvailable {
				t.Fatal("inverse offered undo")
			}
		}
	}
	if !found {
		t.Fatal("inverse incorrectly purged with original")
	}
}

func TestTransactionRetentionPurgesRolledBackRecords(t *testing.T) {
	_, f := editRoot(t)
	for i := 0; i < 60; i++ {
		name := fmt.Sprintf("file-%d", i)
		transactionTestStage(t, f, []transactionChange{transactionTestChange(name, "create", "", "new")}, []string{"new"})
		f.transactionFault = func(p string, _ int) bool { return p == "fail-publication" }
		r := expectStatus(t, f, commitTransactionOp, request{}, ok).(transactionReceipt)
		if r.State != "rolled-back" {
			t.Fatal(r.State)
		}
	}
	ids, code := f.transactionIDs(false)
	if code != ok || len(ids) != 50 {
		t.Fatalf("retained %d, status %d", len(ids), code)
	}
}

func TestTransactionRecoveryPrunesAfterSnapshotTraversal(t *testing.T) {
	root, f := editRoot(t)
	oldest := strings.Repeat("f", 32)
	for i := 0; i < 50; i++ {
		id := fmt.Sprintf("8%031x", i)
		if i == 0 {
			id = oldest
		}
		name := fmt.Sprintf("file-%d", i)
		_, code := f.commitTransaction(&transactionUpload{id: id, changes: []transactionChange{transactionTestChange(name, "create", "", "new")}, data: [][]byte{[]byte("new")}})
		if code != ok {
			t.Fatalf("seed %d: %d", i, code)
		}
	}
	pending := strings.Repeat("0", 32)
	f.transactionFault = func(point string, _ int) bool { return point == "before-publication" }
	_, code := f.commitTransaction(&transactionUpload{id: pending, changes: []transactionChange{transactionTestChange("pending", "create", "", "new")}, data: [][]byte{[]byte("new")}})
	if code != uncertain {
		t.Fatalf("pending seed: %d", code)
	}
	f.transactionFault = nil
	body, code := f.recoverTransactions()
	if code != ok {
		t.Fatalf("recovery pruned an unvisited snapshot ID: %d", code)
	}
	entries := body.(transactionRecovery).Entries
	if len(entries) != 50 {
		t.Fatalf("retained %d", len(entries))
	}
	for _, entry := range entries {
		if entry.ID == oldest {
			t.Fatal("oldest settled record not pruned")
		}
		if entry.ID == pending && entry.State != "rolled-back" {
			t.Fatal("pending record not rolled back")
		}
	}
	assertFile(t, filepath.Join(root, "file-0"), "new")
	if _, err := os.Stat(filepath.Join(root, "pending")); !os.IsNotExist(err) {
		t.Fatal("pending create published")
	}
}

func TestTransactionPostPublicationRetentionFailureIsUncertain(t *testing.T) {
	for _, rollback := range []bool{false, true} {
		t.Run(fmt.Sprint(rollback), func(t *testing.T) {
			root, f := editRoot(t)
			id := transactionTestStage(t, f, []transactionChange{transactionTestChange("target", "create", "", "new")}, []string{"new"})
			f.transactionFault = func(point string, _ int) bool {
				if !rollback && point == "after-commit" || rollback && point == "fail-publication" {
					writeTestFile(t, filepath.Join(root, transactionDirectory, "unknown"), "foreign bytes")
					return rollback
				}
				return false
			}
			receipt := expectStatus(t, f, commitTransactionOp, request{}, uncertain).(transactionReceipt)
			if receipt.State != "uncertain" || receipt.UndoAvailable {
				t.Fatal("cleanup failure claimed known result")
			}
			r, code := f.openTransaction(id)
			if code != ok {
				t.Fatal(code)
			}
			defer r.close()
			want := "committed"
			if rollback {
				want = "rolled-back"
			}
			if r.info.State != want {
				t.Fatal("durable result lost")
			}
			if rollback {
				if _, err := os.Stat(filepath.Join(root, "target")); !os.IsNotExist(err) {
					t.Fatal("rollback did not finish")
				}
			} else {
				assertFile(t, filepath.Join(root, "target"), "new")
			}
			assertFile(t, filepath.Join(root, transactionDirectory, "unknown"), "foreign bytes")
		})
	}
}

func TestTransactionRolledBackInverseDoesNotProtectOriginalFromRetention(t *testing.T) {
	root, f := editRoot(t)
	original := transactionTestStage(t, f, []transactionChange{transactionTestChange("original", "create", "", "new")}, []string{"new"})
	expectStatus(t, f, commitTransactionOp, request{}, ok)
	inverse, _ := newID()
	f.transactionFault = func(point string, _ int) bool { return point == "fail-publication" }
	receipt := expectStatus(t, f, undoTransactionOp, request{id: original, operationID: inverse}, ok).(transactionReceipt)
	if receipt.State != "rolled-back" {
		t.Fatal(receipt.State)
	}
	f.transactionFault = nil
	for i := 0; i < 49; i++ {
		name := fmt.Sprintf("file-%d", i)
		transactionTestStage(t, f, []transactionChange{transactionTestChange(name, "create", "", "new")}, []string{"new"})
		expectStatus(t, f, commitTransactionOp, request{}, ok)
	}
	ids, code := f.transactionIDs(false)
	if code != ok || len(ids) != 50 {
		t.Fatalf("retained %d, status %d", len(ids), code)
	}
	for _, id := range ids {
		if id == original {
			t.Fatal("rolled-back inverse still protects old original")
		}
	}
	r, code := f.openTransaction(inverse)
	if code != ok {
		t.Fatalf("newer inverse purged: %d", code)
	}
	defer r.close()
	if r.info.State != "rolled-back" || !r.info.Retained {
		t.Fatal("inverse was not safely settled")
	}
	assertFile(t, filepath.Join(root, "original"), "new")
}
