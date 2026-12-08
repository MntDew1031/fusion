package main

import (
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func writeTestFile(t *testing.T, path, data string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(data), 0640); err != nil {
		t.Fatal(err)
	}
}

func openTestRoot(t *testing.T) (string, *filesystem) {
	t.Helper()
	root := t.TempDir()
	fs, err := openRoot(root)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(fs.close)
	return root, fs
}

func TestReadStatAndRootConfinement(t *testing.T) {
	root, fs := openTestRoot(t)
	outside := t.TempDir()
	writeTestFile(t, filepath.Join(outside, "secret"), "synthetic outside bytes")
	if err := os.MkdirAll(filepath.Join(root, "nested"), 0700); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(root, "nested", "note"), "approved bytes")
	writeTestFile(t, filepath.Join(root, "oversize"), strings.Repeat("a", maxFile+1))
	writeTestFile(t, filepath.Join(root, "limit"), strings.Repeat("a", maxFile))
	writeTestFile(t, filepath.Join(root, "empty"), "")
	if err := os.Symlink(filepath.Join(outside, "secret"), filepath.Join(root, "external")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(root, "redirect")); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(outside, "secret"), filepath.Join(root, "hardlink")); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mkfifo(filepath.Join(root, "pipe"), 0600); err != nil {
		t.Fatal(err)
	}
	if rebound, err := openRoot(filepath.Join(root, "redirect")); err == nil {
		rebound.close()
		t.Fatal("symlink root accepted")
	}
	if rebound, err := openRoot(filepath.Join(root, "redirect") + "/.."); err == nil {
		rebound.close()
		t.Fatal("root with dot segments accepted")
	}
	metadata, code := fs.access(statOp, request{path: "nested/note"})
	if code != ok {
		t.Fatalf("stat failed with status %d", code)
	}
	stat := metadata.(entry)
	if stat.Name != "note" || stat.Kind != "file" || stat.Size != 14 || stat.Mode != 0640 || stat.Mtime < 1 {
		t.Fatalf("incorrect metadata: %+v", stat)
	}
	link, code := fs.access(statOp, request{path: "external"})
	if code != ok || link.(entry).Kind != "symlink" {
		t.Fatalf("expected symlink metadata, got %v (%d)", link, code)
	}
	data, code := fs.access(readOp, request{path: "nested/note"})
	if code != ok || string(data.(content).Data) != "approved bytes" ||
		data.(content).SHA256 != fmt.Sprintf("%x", sha256.Sum256([]byte("approved bytes"))) ||
		!reflect.DeepEqual(data.(content).Entry, stat) {
		t.Fatalf("read failed with status %d", code)
	}
	for path, expected := range map[string]status{
		"external": denied, "redirect/secret": denied, "hardlink": denied, "pipe": denied,
		"nested": denied, "oversize": limit, "limit": ok, "empty": ok, "missing": missing,
	} {
		_, code := fs.access(readOp, request{path: path})
		if code != expected {
			t.Errorf("%q: got status %d, expected %d", path, code, expected)
		}
	}
}

func TestListCursorIsBoundedAndScoped(t *testing.T) {
	root, fs := openTestRoot(t)
	for i := range pageSize*2 + 1 {
		writeTestFile(t, filepath.Join(root, fmt.Sprintf("item-%02d", i)), "")
	}
	for _, folder := range []string{"nested", ".fusion-trash"} {
		if err := os.Mkdir(filepath.Join(root, folder), 0700); err != nil {
			t.Fatal(err)
		}
	}
	symlink := filepath.Join(root, "symlink")
	if err := os.Symlink("nested", symlink); err != nil {
		t.Fatal(err)
	}
	result, code := fs.access(listOp, request{})
	if code != ok {
		t.Fatalf("first page returned %d", code)
	}
	first := result.(listing)
	if len(first.Entries) > pageSize || len(first.NextCursor) != 32 {
		t.Fatal("first page was not bounded")
	}
	if _, code := fs.access(listOp, request{path: "nested", cursor: first.NextCursor}); code != invalid {
		t.Fatal("cursor could be reused on a different directory")
	}
	seen := make(map[string]string)
	pages := 0
	for current := first; ; {
		pages++
		if pages > 4 {
			t.Fatal("unbounded paging")
		}
		for _, item := range current.Entries {
			if _, exists := seen[item.Name]; exists {
				t.Fatal("duplicate listed entry")
			}
			seen[item.Name] = item.Kind
		}
		if current.NextCursor == "" {
			break
		}
		response, code := fs.access(listOp, request{cursor: current.NextCursor})
		if code != ok {
			t.Fatalf("next page returned %d", code)
		}
		current = response.(listing)
	}
	if len(seen) != pageSize*2+3 || seen["nested"] != "directory" || seen["symlink"] != "symlink" {
		t.Fatalf("unexpected directory listing: %d entries", len(seen))
	}
	if _, code := fs.access(listOp, request{cursor: first.NextCursor}); code != invalid {
		t.Fatal("old cursor accepted after EOF")
	}
}
