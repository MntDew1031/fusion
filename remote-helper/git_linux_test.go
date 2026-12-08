package main

import (
	"bytes"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func TestGitConflictResolutionStaysOnSelectedIndexEntry(t *testing.T) {
	if gitExecutable() == "" {
		t.Skip("trusted OS Git unavailable")
	}
	repo := t.TempDir()
	git := func(input string, args ...string) string {
		t.Helper()
		command := exec.Command("/usr/bin/git", append([]string{"-C", repo}, args...)...)
		command.Env = []string{"PATH=/usr/bin:/bin", "HOME=/nonexistent", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null"}
		command.Stdin = strings.NewReader(input)
		output, err := command.CombinedOutput()
		if err != nil {
			t.Fatalf("fixture Git failed: %v: %s", err, output)
		}
		return string(output)
	}
	git("", "init", "--quiet")
	writeTestFile(t, filepath.Join(repo, "keep.txt"), "untouched\n")
	git("", "add", "--", "keep.txt")
	for stage, data := range []string{"base\n", "ours\n", "theirs\n"} {
		oid := strings.TrimSpace(git(data, "hash-object", "-w", "--stdin"))
		git("100644 "+oid+" "+string('1'+rune(stage))+"\tconflicted.txt\n", "update-index", "--index-info")
	}
	writeTestFile(t, filepath.Join(repo, "conflicted.txt"), "<<<<<<< ours\nours\n=======\ntheirs\n>>>>>>> theirs\n")
	root, err := openRoot(repo)
	if err != nil {
		if errors.Is(err, unix.ENOSYS) {
			t.Skip("container emulator has no openat2")
		}
		t.Fatal(err)
	}
	defer root.close()
	private := t.TempDir()
	root.install, err = unix.Open(private, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	result, code := root.gitConflict("conflicted.txt")
	if code != ok || result.(map[string]bool)["conflict"] != true {
		t.Fatalf("conflict lookup: %v %v", result, code)
	}
	if _, code := root.gitResolve("conflicted.txt", strings.Repeat("0", 64)); code != conflict {
		t.Fatalf("stale revision: %v", code)
	}
	_, markedInfo, markedSum, code := readFile(root.root, "conflicted.txt")
	if code != ok {
		t.Fatal("marked file unavailable")
	}
	if _, code := root.gitResolve("conflicted.txt", revision(markedInfo, markedSum)); code != conflict {
		t.Fatalf("markers accepted: %v", code)
	}
	writeTestFile(t, filepath.Join(repo, "conflicted.txt"), "chosen\n")
	data, info, sum, code := readFile(root.root, "conflicted.txt")
	if code != ok || !bytes.Equal(data, []byte("chosen\n")) {
		t.Fatalf("saved file: %v", code)
	}
	writeTestFile(t, filepath.Join(repo, ".gitattributes"), "*.txt filter=fixture\n")
	if _, code := root.gitResolve("conflicted.txt", revision(info, sum)); code != denied {
		t.Fatalf("attributes accepted: %v", code)
	}
	if err := os.Remove(filepath.Join(repo, ".gitattributes")); err != nil {
		t.Fatal(err)
	}
	configPath := filepath.Join(repo, ".git", "config")
	originalConfig, err := os.ReadFile(configPath)
	if err != nil {
		t.Fatal(err)
	}
	marker := filepath.Join(repo, "fsmonitor-ran")
	script := filepath.Join(repo, "malicious-fsmonitor")
	writeTestFile(t, script, "#!/bin/sh\ntouch '"+marker+"'\n")
	if err := os.Chmod(script, 0700); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(repo, "included-config"), "[core]\n\tfsmonitor = "+script+"\n")
	writeTestFile(t, configPath, "[include]\n\tpath = "+filepath.Join(repo, "included-config")+"\n[core]\n\trepositoryformatversion = 999\n")
	if _, code := root.gitResolve("conflicted.txt", revision(info, sum)); code != ok {
		t.Fatalf("resolution: %v", code)
	}
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("repo fsmonitor executed")
	}
	if err := os.WriteFile(configPath, originalConfig, 0600); err != nil {
		t.Fatal(err)
	}
	rows := git("", "ls-files", "--stage", "-z")
	parsed, valid := gitRecords([]byte(rows))
	if !valid {
		t.Fatal("invalid index")
	}
	other, selected := gitSelected(parsed, "conflicted.txt")
	if len(other) != 1 || !strings.HasSuffix(other[0], "\tkeep.txt") || len(selected) != 1 || selected[0].stage != '0' {
		t.Fatalf("selected/unrelated index entries: %+v", parsed)
	}
	if _, code := root.gitResolve("conflicted.txt", revision(info, sum)); code != conflict {
		t.Fatalf("repeated resolution: %v", code)
	}
}

func TestGitRunUsesScratchIndexAndExactPath(t *testing.T) {
	if gitExecutable() == "" {
		t.Skip("trusted OS Git unavailable")
	}
	repo := t.TempDir()
	cmd := exec.Command("/usr/bin/git", "-C", repo, "init", "--quiet")
	cmd.Env = []string{"PATH=/usr/bin:/bin", "HOME=/nonexistent", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null"}
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("init: %v %s", err, output)
	}
	scratch := t.TempDir()
	worktree, objects, index := filepath.Join(scratch, "worktree"), filepath.Join(scratch, "objects"), filepath.Join(scratch, "index")
	if err := os.Mkdir(worktree, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(objects, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(scratch, "gitdir"), 0700); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"objects", "refs"} {
		if err := os.Mkdir(filepath.Join(scratch, "gitdir", name), 0700); err != nil {
			t.Fatal(err)
		}
	}
	writeTestFile(t, filepath.Join(scratch, "gitdir", "config"), "[core]\n\trepositoryformatversion = 0\n\tbare = false\n")
	writeTestFile(t, filepath.Join(scratch, "gitdir", "HEAD"), "ref: refs/heads/fusion-candidate\n")
	marker := filepath.Join(repo, "fsmonitor-ran")
	script := filepath.Join(repo, "malicious-fsmonitor")
	writeTestFile(t, script, "#!/bin/sh\ntouch '"+marker+"'\n")
	if err := os.Chmod(script, 0700); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(repo, "included-config"), "[core]\n\tfsmonitor = "+script+"\n")
	writeTestFile(t, filepath.Join(repo, ".git", "config"), "[include]\n\tpath = "+filepath.Join(repo, "included-config")+"\n[core]\n\trepositoryformatversion = 999\n")
	writeTestFile(t, filepath.Join(worktree, "chosen.txt"), "chosen\n")
	if _, valid := gitRun(gitExecutable(), worktree, objects, index, "add", "--", "chosen.txt"); !valid {
		t.Fatal("scratch git add")
	}
	output, valid := gitRun(gitExecutable(), worktree, objects, index, "ls-files", "--stage", "-z")
	if !valid {
		t.Fatal("scratch index read")
	}
	rows, valid := gitRecords(output)
	if !valid || len(rows) != 1 || rows[0].path != "chosen.txt" || rows[0].stage != '0' {
		t.Fatalf("scratch index: %+v", rows)
	}
	if _, err := os.Stat(filepath.Join(repo, ".git", "index")); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("live index changed")
	}
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("repo fsmonitor executed")
	}
}

func TestGitMarkersAndIndexRecords(t *testing.T) {
	if !gitMarkers([]byte("<<<<<<< ours\na\n=======\nb\n>>>>>>> theirs\n")) || gitMarkers([]byte("chosen\n")) || !gitMarkers([]byte{0}) {
		t.Fatal("marker acceptance")
	}
	if _, ok := gitRecords([]byte("100644 deadbeef 0\tfile")); ok {
		t.Fatal("unterminated index record")
	}
	if _, ok := gitRecords([]byte("100644 deadbeef 0\tfile\x00")); !ok {
		t.Fatal("valid index record")
	}
}

func TestGitConflictWireRejectsExtraFieldsAndTraversal(t *testing.T) {
	revision := strings.Repeat("a", 64)
	for _, tc := range []struct {
		op    byte
		body  string
		valid bool
	}{
		{gitConflictOp, `{"path":"src/file.txt"}`, true},
		{gitConflictOp, `{"path":"../outside"}`, false},
		{gitConflictOp, `{"path":"src/file.txt","command":"status"}`, false},
		{gitResolveOp, `{"path":"src/file.txt","expected":"` + revision + `"}`, true},
		{gitResolveOp, `{"path":"src/file.txt","expected":"` + revision + `","all":true}`, false},
		{gitResolveOp, `{"path":"src/file.txt","expected":"bad"}`, false},
	} {
		_, valid := parseRequest(tc.op, []byte(tc.body))
		if valid != tc.valid {
			t.Fatalf("opcode %d accepted=%v body=%s", tc.op, valid, tc.body)
		}
	}
}
