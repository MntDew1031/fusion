package main

import (
	"bytes"
	"testing"
)

func TestV3NegotiatesCheckpointCapability(t *testing.T) {
	var output bytes.Buffer
	s := server{arch: "arm64", root: "/approved"}
	if err := s.serve(bytes.NewReader(requestFrame(helloOp, 1, `{"version":3}`)), &output); err != nil {
		t.Fatalf("wire v3 Hello was refused: %v", err)
	}
	reply, err := readFrame(&output)
	if err != nil || reply.code != byte(ok) ||
		!bytes.Contains(reply.payload, []byte(`"checkpoints"`)) ||
		!bytes.Contains(reply.payload, []byte(`"build":"1.5.0"`)) {
		t.Fatalf("missing v3 checkpoint capability: code=%d error=%v", reply.code, err)
	}
}

func TestCheckpointRequestsHaveClosedSchemas(t *testing.T) {
	operation := "0123456789abcdef0123456789abcdef"
	before := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	for _, tc := range []struct {
		op      byte
		payload string
		valid   bool
	}{
		{15, `{}`, true},
		{15, `{"cursor":"` + operation + `"}`, false},
		{15, `{"cursor":null}`, false},
		{15, `{"path":"../out"}`, false},
		{16, `{"id":"` + operation + `"}`, true},
		{16, `{"id":"../out"}`, false},
		{16, `{"id":"` + operation + `","id":"` + operation + `"}`, false},
		{17, `{"id":"` + operation + `","image":"before","offset":0}`, true},
		{17, `{"id":"` + operation + `","image":"current","offset":32768}`, true},
		{17, `{"id":"` + operation + `","image":"../out","offset":0}`, false},
		{17, `{"id":"` + operation + `","image":"before","offset":-1}`, false},
		{18, `{"id":"` + operation + `","operationId":"ffffffffffffffffffffffffffffffff","expectedBefore":"` + before + `"}`, true},
		{18, `{"id":"` + operation + `","operationId":"ffffffffffffffffffffffffffffffff","expectedBefore":"bad"}`, false},
		{18, `{"id":"` + operation + `","operationId":"` + operation + `","expectedBefore":"` + before + `"}`, false},
		{19, `{"id":"` + operation + `"}`, true},
		{19, `{"id":".."}`, false},
		{createOp, `{"path":"note","kind":"file"}`, false},
		{createOp, `{"path":"note","kind":"file","operationId":"` + operation + `"}`, true},
	} {
		if _, accepted := parseRequest(tc.op, []byte(tc.payload)); accepted != tc.valid {
			t.Errorf("opcode %d with schema %s: accepted=%t, expected %t", tc.op, tc.payload, accepted, tc.valid)
		}
	}
}
