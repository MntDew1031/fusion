package main

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
)

func TestTransactionProtocolClosedSchemasAndBounds(t *testing.T) {
	id := strings.Repeat("a", 32)
	sum := strings.Repeat("b", 64)
	valid := `{"operationId":"` + id + `","changes":[{"path":"a","kind":"modify","expectedSHA256":"` + sum + `","size":1,"sha256":"` + sum + `"}]}`
	if _, ok := parseRequest(beginTransactionOp, []byte(valid)); !ok {
		t.Fatal("valid begin refused")
	}
	for _, bad := range []string{
		strings.Replace(valid, `"path":"a"`, `"path":"a","path":"a"`, 1),
		strings.Replace(valid, `"path":"a"`, `"path":"a","extra":1`, 1),
		strings.Replace(valid, `"size":1`, `"size":null`, 1),
		strings.Replace(valid, `"size":1`, `"size":4194305`, 1),
		strings.Replace(valid, `"expectedSHA256":"`+sum+`"`, `"expectedSHA256":""`, 1),
		strings.Replace(valid, `"kind":"modify"`, `"kind":"rename"`, 1),
		strings.Replace(valid, `"kind":"modify"`, `"kind":"delete"`, 1),
		strings.Replace(valid, `"changes":[`, `"changes":null,"unused":[`, 1),
	} {
		if _, ok := parseRequest(beginTransactionOp, []byte(bad)); ok {
			t.Fatalf("bad request accepted: %s", bad)
		}
	}
	for _, name := range []string{"../escape", "/absolute", "nested/../escape", ".git/config", "nested/.GIT/config", ".fusion-trash/payload", "a//b", "a\\b"} {
		change := transactionChange{Path: name, Kind: "create", SHA256: sum}
		if validTransactionChanges([]transactionChange{change}) {
			t.Fatalf("unsafe path accepted: %s", name)
		}
	}
	base := transactionChange{Path: "a", Kind: "create", SHA256: sum}
	if validTransactionChanges([]transactionChange{base, base}) {
		t.Fatal("duplicate accepted")
	}
	nested := base
	nested.Path = "a/b"
	if validTransactionChanges([]transactionChange{base, nested}) {
		t.Fatal("parent overlap accepted")
	}
	tooMany := make([]transactionChange, maxTransactionFiles+1)
	for i := range tooMany {
		tooMany[i] = base
		tooMany[i].Path = strings.Repeat("a", i+1)
	}
	if validTransactionChanges(tooMany) {
		t.Fatal("file count overflow")
	}
	for i := range tooMany[:5] {
		tooMany[i].Size = maxFile
	}
	if validTransactionChanges(tooMany[:5]) {
		t.Fatal("total byte overflow")
	}
}

func TestTransactionWireDispatchAndStaleReply(t *testing.T) {
	var in, out bytes.Buffer
	in.Write(requestFrame(helloOp, 1, `{"version":3}`))
	in.Write(requestFrame(recoverTransactionsOp, 2, `{}`))
	s := server{access: func(op byte, r request) (any, status) {
		if op != recoverTransactionsOp {
			t.Fatal("wrong transaction dispatch")
		}
		return transactionConflict(strings.Repeat("a", 32), "nested/file")
	}}
	if err := s.serve(&in, &out); err != nil {
		t.Fatal(err)
	}
	if _, err := readFrame(&out); err != nil {
		t.Fatal(err)
	}
	frame, err := readFrame(&out)
	if err != nil || frame.code != byte(conflict) {
		t.Fatal("missing conflict")
	}
	var r transactionReceipt
	if json.Unmarshal(frame.payload, &r) != nil || r.StalePath != "nested/file" {
		t.Fatal("stale path stripped")
	}
}

func TestTransactionPurgedUndoWireStatus(t *testing.T) {
	var in, out bytes.Buffer
	in.Write(requestFrame(helloOp, 1, `{"version":3}`))
	in.Write(requestFrame(undoTransactionOp, 2, `{"id":"`+strings.Repeat("a", 32)+`","operationId":"`+strings.Repeat("b", 32)+`"}`))
	s := server{access: func(op byte, r request) (any, status) { return nil, noLongerUndoable }}
	if err := s.serve(&in, &out); err != nil {
		t.Fatal(err)
	}
	if _, err := readFrame(&out); err != nil {
		t.Fatal(err)
	}
	frame, err := readFrame(&out)
	if err != nil || frame.code != 11 || string(frame.payload) != "{}" {
		t.Fatalf("bad missing Undo response: %#v %v", frame, err)
	}
}
