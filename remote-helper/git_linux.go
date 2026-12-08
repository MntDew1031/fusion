package main

import (
	"bytes"
	"compress/zlib"
	"context"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

const gitIndexLimit = 4 * 1024 * 1024

type gitIndexRecord struct {
	path  string
	stage byte
	raw   string
}

func gitExecutable() string {
	for _, name := range []string{"/usr/bin/git", "/bin/git"} {
		fd, err := unix.Open(name, unix.O_PATH|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if err != nil {
			continue
		}
		var info unix.Stat_t
		err = unix.Fstat(fd, &info)
		unix.Close(fd)
		if err == nil && info.Mode&unix.S_IFMT == unix.S_IFREG && info.Uid == 0 && info.Mode&0022 == 0 {
			return name
		}
	}
	return ""
}

func gitRecords(data []byte) ([]gitIndexRecord, bool) {
	if len(data) == 0 || data[len(data)-1] != 0 {
		return nil, false
	}
	var rows []gitIndexRecord
	for _, row := range bytes.Split(data[:len(data)-1], []byte{0}) {
		separator := bytes.IndexByte(row, '\t')
		if separator < 0 || separator+1 == len(row) || !utf8.Valid(row[separator+1:]) {
			return nil, false
		}
		parts := bytes.Fields(row[:separator])
		if len(parts) != 3 || len(parts[2]) != 1 || parts[2][0] < '0' || parts[2][0] > '3' {
			return nil, false
		}
		rows = append(rows, gitIndexRecord{string(row[separator+1:]), parts[2][0], string(row)})
	}
	return rows, true
}

func gitSelected(rows []gitIndexRecord, selected string) (other []string, selectedRows []gitIndexRecord) {
	for _, row := range rows {
		if row.path == selected {
			selectedRows = append(selectedRows, row)
		} else {
			other = append(other, row.raw)
		}
	}
	sort.Strings(other)
	return
}

func gitMarkers(data []byte) bool {
	if !utf8.Valid(data) || bytes.IndexByte(data, 0) >= 0 {
		return true
	}
	for _, line := range bytes.Split(data, []byte{'\n'}) {
		line = bytes.TrimSuffix(line, []byte{'\r'})
		for _, marker := range []string{"<<<<<<<", "|||||||", "=======", ">>>>>>>"} {
			if bytes.HasPrefix(line, []byte(marker)) {
				return true
			}
		}
	}
	return false
}

func (f *filesystem) gitRepository() (int, status) {
	fd, err := openAt(f.root, ".git", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW)
	if err != nil {
		return -1, unsupported
	}
	return fd, ok
}

func gitIndex(gitdir int) ([]byte, status) {
	data, _, _, code := readFile(gitdir, "index")
	if code == limit {
		return nil, limit
	}
	if code != ok || len(data) > gitIndexLimit {
		return nil, conflict
	}
	return data, ok
}

type gitBoundedOutput struct{ bytes.Buffer }

func (o *gitBoundedOutput) Write(p []byte) (int, error) {
	if o.Len()+len(p) > gitIndexLimit {
		return 0, errFrame
	}
	return o.Buffer.Write(p)
}

func gitRun(binary, worktree, objects, index string, arguments ...string) ([]byte, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, binary, append([]string{"--literal-pathspecs", "-c", "core.fsmonitor=false",
		"-c", "core.hooksPath=/dev/null", "-c", "core.attributesFile=/dev/null", "-c", "core.autocrlf=false"}, arguments...)...)
	cmd.Dir = worktree
	cmd.Env = []string{"PATH=/usr/bin:/bin", "HOME=/nonexistent", "XDG_CONFIG_HOME=/nonexistent",
		"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_SYSTEM=/dev/null",
		"GIT_TERMINAL_PROMPT=0", "GIT_NO_REPLACE_OBJECTS=1", "GIT_LITERAL_PATHSPECS=1",
		"GIT_DIR=" + path.Join(path.Dir(index), "gitdir"), "GIT_WORK_TREE=" + worktree, "GIT_INDEX_FILE=" + index,
		"GIT_OBJECT_DIRECTORY=" + objects, "GIT_ALTERNATE_OBJECT_DIRECTORIES="}
	var output gitBoundedOutput
	cmd.Stdout = &output
	cmd.Stderr = nil // Git's repository content and diagnostics never become helper output.
	if err := cmd.Run(); err != nil || ctx.Err() != nil {
		return nil, false
	}
	return output.Bytes(), true
}

func gitHasAttributes(root, gitdir int, selected string, rows []gitIndexRecord) bool {
	relevant := map[string]bool{".gitattributes": true}
	for folder := path.Dir(selected); folder != "."; folder = path.Dir(folder) {
		relevant[path.Join(folder, ".gitattributes")] = true
	}
	for _, row := range rows {
		if relevant[row.path] {
			return true
		}
	}
	if _, err := statAt(gitdir, "info/attributes"); err == nil {
		return true
	}
	for folder := path.Dir(selected); ; folder = path.Dir(folder) {
		name := path.Join(folder, ".gitattributes")
		if _, err := statAt(root, name); err == nil {
			return true
		}
		if folder == "." {
			break
		}
	}
	return false
}

func (f *filesystem) gitPrepare(selected string) (gitdir int, scratch, binary string, before []byte, rows []gitIndexRecord, code status) {
	binary = gitExecutable()
	if binary == "" {
		return -1, "", "", nil, nil, unsupported
	}
	gitdir, code = f.gitRepository()
	if code != ok {
		return -1, "", "", nil, nil, code
	}
	before, code = gitIndex(gitdir)
	if code != ok {
		unix.Close(gitdir)
		return -1, "", "", nil, nil, code
	}
	install, err := os.Readlink("/proc/self/fd/" + strconv.Itoa(f.install))
	if err != nil || !path.IsAbs(install) {
		unix.Close(gitdir)
		return -1, "", "", nil, nil, failed
	}
	scratch, err = os.MkdirTemp(install, ".fusion-git-")
	if err != nil {
		unix.Close(gitdir)
		return -1, "", "", nil, nil, failed
	}
	for _, name := range []string{"worktree", "objects", "gitdir"} {
		if err := os.Mkdir(path.Join(scratch, name), 0700); err != nil {
			os.RemoveAll(scratch)
			unix.Close(gitdir)
			return -1, "", "", nil, nil, failed
		}
	}
	for _, name := range []string{"objects", "refs"} {
		if err := os.Mkdir(path.Join(scratch, "gitdir", name), 0700); err != nil {
			os.RemoveAll(scratch)
			unix.Close(gitdir)
			return -1, "", "", nil, nil, failed
		}
	}
	// shortcut: the candidate supports SHA-1 standalone indexes; import verified format metadata when SHA-256 or split indexes are needed.
	// The candidate repository has no user config, hooks, includes or alternate objects.
	if err := os.WriteFile(path.Join(scratch, "gitdir", "config"),
		[]byte("[core]\n\trepositoryformatversion = 0\n\tbare = false\n"), 0600); err != nil {
		os.RemoveAll(scratch)
		unix.Close(gitdir)
		return -1, "", "", nil, nil, failed
	}
	if err := os.WriteFile(path.Join(scratch, "gitdir", "HEAD"), []byte("ref: refs/heads/fusion-candidate\n"), 0600); err != nil {
		os.RemoveAll(scratch)
		unix.Close(gitdir)
		return -1, "", "", nil, nil, failed
	}
	if err := os.WriteFile(path.Join(scratch, "index"), before, 0600); err != nil {
		os.RemoveAll(scratch)
		unix.Close(gitdir)
		return -1, "", "", nil, nil, failed
	}
	out, valid := gitRun(binary, path.Join(scratch, "worktree"), path.Join(scratch, "objects"), path.Join(scratch, "index"), "ls-files", "--stage", "-z")
	if !valid {
		os.RemoveAll(scratch)
		unix.Close(gitdir)
		return -1, "", "", nil, nil, conflict
	}
	rows, valid = gitRecords(out)
	if !valid || gitHasAttributes(f.root, gitdir, selected, rows) {
		os.RemoveAll(scratch)
		unix.Close(gitdir)
		return -1, "", "", nil, nil, denied
	}
	return gitdir, scratch, binary, before, rows, ok
}

func (f *filesystem) gitConflict(selected string) (any, status) {
	gitdir, scratch, _, _, rows, code := f.gitPrepare(selected)
	if code != ok {
		return nil, code
	}
	defer unix.Close(gitdir)
	defer os.RemoveAll(scratch)
	_, entries := gitSelected(rows, selected)
	for _, entry := range entries {
		if entry.stage >= '1' && entry.stage <= '3' {
			return map[string]bool{"conflict": true}, ok
		}
	}
	return map[string]bool{"conflict": false}, ok
}

func (f *filesystem) gitResolve(selected, expected string) (any, status) {
	gitdir, scratch, binary, before, prior, code := f.gitPrepare(selected)
	if code != ok {
		return nil, code
	}
	defer unix.Close(gitdir)
	defer os.RemoveAll(scratch)
	other, entries := gitSelected(prior, selected)
	if len(entries) == 0 {
		return nil, conflict
	}
	for _, entry := range entries {
		if entry.stage == '0' {
			return nil, conflict
		}
	}
	data, info, sum, code := readFile(f.root, selected)
	if code != ok {
		return nil, code
	}
	if revision(info, sum) != expected || gitMarkers(data) {
		return nil, conflict
	}
	worktree := path.Join(scratch, "worktree")
	file := path.Join(worktree, selected)
	if err := os.MkdirAll(path.Dir(file), 0700); err != nil {
		return nil, failed
	}
	if err := os.WriteFile(file, data, os.FileMode(info.Mode&0111|0600)); err != nil {
		return nil, failed
	}
	if err := os.Chmod(file, os.FileMode(info.Mode&0111|0600)); err != nil {
		return nil, failed
	}
	objects, index := path.Join(scratch, "objects"), path.Join(scratch, "index")
	if _, valid := gitRun(binary, worktree, objects, index, "add", "--", selected); !valid {
		return nil, conflict
	}
	out, valid := gitRun(binary, worktree, objects, index, "ls-files", "--stage", "-z")
	if !valid {
		return nil, failed
	}
	after, valid := gitRecords(out)
	if !valid {
		return nil, failed
	}
	otherAfter, selectedAfter := gitSelected(after, selected)
	if len(selectedAfter) != 1 || selectedAfter[0].stage != '0' || !equalStrings(other, otherAfter) {
		return nil, conflict
	}
	hash, valid := gitRun(binary, worktree, objects, index, "hash-object", "--no-filters", "--", selected)
	if !valid || !strings.Contains(selectedAfter[0].raw, " "+strings.TrimSpace(string(hash))+" 0\t") {
		return nil, conflict
	}
	candidate, err := os.ReadFile(index)
	if err != nil || len(candidate) > gitIndexLimit {
		return nil, failed
	}
	lock, err := unix.Openat(gitdir, "index.lock", unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return nil, fsStatus(err)
	}
	published := false
	defer func() {
		unix.Close(lock)
		if !published {
			unix.Unlinkat(gitdir, "index.lock", 0)
		}
	}()
	current, code := gitIndex(gitdir)
	if code != ok || !bytes.Equal(current, before) {
		return nil, conflict
	}
	latest, latestInfo, latestSum, code := readFile(f.root, selected)
	if code != ok || !bytes.Equal(latest, data) || revision(latestInfo, latestSum) != expected {
		return nil, conflict
	}
	if code := gitPublishObject(gitdir, objects, strings.TrimSpace(string(hash)), data); code != ok {
		return nil, code
	}
	for len(candidate) > 0 {
		n, err := unix.Write(lock, candidate)
		if err != nil || n <= 0 {
			return nil, failed
		}
		candidate = candidate[n:]
	}
	if unix.Fsync(lock) != nil {
		return nil, failed
	}
	if err := unix.Renameat(gitdir, "index.lock", gitdir, "index"); err != nil {
		return nil, fsStatus(err)
	}
	published = true
	if unix.Fsync(gitdir) != nil {
		return nil, uncertain
	}
	return struct{}{}, ok
}

func equalStrings(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func gitObjectMatches(encoded []byte, oid string, content []byte) bool {
	reader, err := zlib.NewReader(bytes.NewReader(encoded))
	if err != nil {
		return false
	}
	defer reader.Close()
	raw, err := io.ReadAll(io.LimitReader(reader, maxFile+64))
	if err != nil || !bytes.Equal(raw, append([]byte(fmt.Sprintf("blob %d\x00", len(content))), content...)) {
		return false
	}
	if len(oid) == 40 {
		sum := sha1.Sum(raw)
		return hex.EncodeToString(sum[:]) == oid
	}
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:]) == oid
}

func gitPublishObject(gitdir int, scratch, oid string, content []byte) status {
	if (len(oid) != 40 && len(oid) != 64) || strings.IndexFunc(oid, func(r rune) bool { return r < '0' || r > '9' && r < 'a' || r > 'f' }) >= 0 {
		return failed
	}
	data, err := os.ReadFile(path.Join(scratch, oid[:2], oid[2:]))
	if err != nil || len(data) > maxFile+1024 || !gitObjectMatches(data, oid, content) {
		return failed
	}
	objects, err := openAt(gitdir, "objects", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW)
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(objects)
	if err := unix.Mkdirat(objects, oid[:2], 0755); err != nil && !errors.Is(err, unix.EEXIST) {
		return fsStatus(err)
	}
	folder, err := openAt(objects, oid[:2], unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW)
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(folder)
	id, err := newID()
	if err != nil {
		return failed
	}
	temporary := ".fusion-object-" + id
	fd, err := unix.Openat(folder, temporary, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0444)
	if err != nil {
		return fsStatus(err)
	}
	defer unix.Close(fd)
	defer unix.Unlinkat(folder, temporary, 0)
	for len(data) > 0 {
		n, err := unix.Write(fd, data)
		if err != nil || n <= 0 {
			return failed
		}
		data = data[n:]
	}
	if unix.Fsync(fd) != nil {
		return failed
	}
	if err := unix.Linkat(folder, temporary, folder, oid[2:], 0); errors.Is(err, unix.EEXIST) {
		existing, _, _, code := readFile(folder, oid[2:])
		if code != ok || !gitObjectMatches(existing, oid, content) {
			return conflict
		}
	} else if err != nil {
		return fsStatus(err)
	}
	if unix.Fsync(folder) != nil {
		return failed
	}
	return ok
}
