package main

import (
	"bytes"
	"encoding/json"
	"testing"
)

func TestV3NegotiatesEditingAndFileLimit(t *testing.T) {
	var output bytes.Buffer
	s := server{arch: "arm64", root: "/approved"}
	input := bytes.NewReader([]byte{0, 0, 0, 18, 1, 0, 0, 0, 1, '{', '"', 'v', 'e', 'r', 's', 'i', 'o', 'n', '"', ':', '3', '}'})
	if err := s.serve(input, &output); err != nil {
		t.Fatalf("helper refused v3 Hello: %v", err)
	}
	reply, err := readFrame(&output)
	if err != nil || reply.code != 0 {
		t.Fatalf("v3 Hello returned status %d: %v", reply.code, err)
	}
	var hello struct {
		Version      int
		MaxFile      int
		Capabilities []string
	}
	if err := json.Unmarshal(reply.payload, &hello); err != nil || hello.Version != 3 || hello.MaxFile != 4*1024*1024 {
		t.Fatalf("incorrect v3 limits: %s (%v)", reply.payload, err)
	}
	if len(hello.Capabilities) != 8 || hello.Capabilities[3] != "write" || hello.Capabilities[4] != "trash" || hello.Capabilities[6] != "transactions" || hello.Capabilities[7] != "gitConflict" {
		t.Fatalf("unexpected v3 capabilities: %v", hello.Capabilities)
	}
}
