package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"reflect"
	"strings"
	"testing"
)

func requestFrame(op byte, id uint32, payload string) []byte {
	var data bytes.Buffer
	binary.Write(&data, binary.BigEndian, uint32(5+len(payload)))
	data.WriteByte(op)
	binary.Write(&data, binary.BigEndian, id)
	data.WriteString(payload)
	return data.Bytes()
}

func TestHandshakeAndBoundedDispatch(t *testing.T) {
	var input, output bytes.Buffer
	var access []byte
	s := server{arch: "arm64", root: "/approved/project", access: func(op byte, r request) (any, status) {
		access = append(access, op)
		return map[string]string{"path": r.path}, ok
	}}
	frames := [][]byte{
		requestFrame(helloOp, 1, `{"version":3}`),
		requestFrame(listOp, 2, `{"path":""}`),
		requestFrame(statOp, 3, `{"path":"nested/note"}`),
		requestFrame(readOp, 4, `{"path":"nested/note","offset":0}`),
		requestFrame(255, 5, `{}`),
		requestFrame(readOp, 6, `{"path":"../private-fixture"}`),
		requestFrame(readOp, 7, `{"path":"/private-fixture"}`),
	}
	for _, f := range frames {
		input.Write(f)
	}
	if err := s.serve(&input, &output); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(access, []byte{listOp, statOp, readOp}) {
		t.Fatalf("unexpected filesystem dispatches %v", access)
	}
	for index, want := range []status{ok, ok, ok, ok, unsupported, invalid, invalid} {
		msg, err := readFrame(&output)
		if err != nil || msg.code != byte(want) || msg.id != uint32(index+1) {
			t.Fatalf("response %d: code=%d id=%d error=%v", index, msg.code, msg.id, err)
		}
		if want != ok && string(msg.payload) != "{}" {
			t.Fatal("error response included details")
		}
		if index == 0 {
			var actual map[string]any
			if err := json.Unmarshal(msg.payload, &actual); err != nil {
				t.Fatal(err)
			}
			want := map[string]any{
				"version": float64(3), "build": "1.5.0", "arch": "arm64", "root": "/approved/project",
				"capabilities": []any{"list", "stat", "read", "write", "trash", "checkpoints", "transactions", "gitConflict"}, "maxFrame": float64(65536), "maxRead": float64(32768), "maxFile": float64(4194304),
			}
			if !reflect.DeepEqual(actual, want) {
				t.Fatalf("unexpected handshake: %v", actual)
			}
		}
	}
	if output.Len() != 0 {
		t.Fatal("unexpected trailing output")
	}
}

func TestRejectsInvalidFramingAndHello(t *testing.T) {
	valid := requestFrame(helloOp, 1, `{"version":3}`)
	for _, tc := range []struct {
		name    string
		data    []byte
		replies int
		last    status
	}{
		{"zero id", requestFrame(helloOp, 0, `{"version":3}`), 0, invalid},
		{"missing hello", requestFrame(listOp, 1, `{"path":""}`), 1, invalid},
		{"unsupported v1 hello", requestFrame(helloOp, 1, `{"version":1}`), 1, unsupported},
		{"unsupported v2 hello", requestFrame(helloOp, 1, `{"version":2}`), 1, unsupported},
		{"malformed hello", requestFrame(helloOp, 1, `{"version":null}`), 1, invalid},
		{"oversize", []byte{0, 1, 0, 1}, 0, invalid},
		{"undersize", []byte{0, 0, 0, 4}, 0, invalid},
		{"partial prefix", valid[:3], 0, invalid},
		{"no payload", valid[:4], 0, invalid},
		{"partial body", valid[:len(valid)-1], 0, invalid},
		{"reused id", append(bytes.Clone(valid), requestFrame(listOp, 1, `{"path":""}`)...), 1, ok},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var output bytes.Buffer
			s := server{access: func(byte, request) (any, status) {
				t.Fatal("invalid stream reached filesystem")
				return nil, failed
			}}
			if err := s.serve(bytes.NewReader(tc.data), &output); err == nil {
				t.Fatal("invalid stream accepted")
			}
			for i := 0; i < tc.replies; i++ {
				msg, err := readFrame(&output)
				if err != nil || msg.code != byte(tc.last) {
					t.Fatalf("unexpected response status %d (%v)", msg.code, err)
				}
			}
			if output.Len() != 0 {
				t.Fatal("unexpected extra response")
			}
		})
	}
}

func TestRequestJSONAndPaths(t *testing.T) {
	for _, tc := range []struct {
		op       byte
		body     string
		accepted bool
	}{
		{helloOp, `{"version":3}`, true},
		{helloOp, `{"Version":1}`, false},
		{helloOp, `{"version":1,"version":1}`, false},
		{helloOp, `{"version":"1"}`, false},
		{listOp, `{}`, false},
		{listOp, `{"path":""}`, true},
		{listOp, `{"path":"nested/folder","cursor":"0123456789abcdef0123456789abcdef"}`, true},
		{listOp, `{"path":"","cursor":""}`, false},
		{listOp, `{"path":"","cursor":"ABCDEFGHIJKLMNOPQRSTUVWXYZ123456"}`, false},
		{listOp, `{"path":"","cursor":null}`, false},
		{statOp, `{"path":""}`, true},
		{statOp, `{"path":"nested/report.txt"}`, true},
		{statOp, `{"path":"","cursor":"0123456789abcdef0123456789abcdef"}`, false},
		{readOp, `{"path":""}`, false},
		{readOp, `{"path":null}`, false},
		{readOp, `{"path":"doubled//separator"}`, false},
		{readOp, `{"path":"has\\backslash"}`, false},
		{readOp, `{"path":"absolute/../escape"}`, false},
		{readOp, `{"path":"nested/.fusion-trash/record"}`, false},
		{readOp, `{"path":"nul\u0000byte"}`, false},
		{readOp, `{"path":"surrogate\ud800"}`, false},
		{readOp, `{"path":"valid"} {}`, false},
		{readOp, "{\"path\":\"" + strings.Repeat("x", 256) + "\"}", false},
		{readOp, "{\"path\":\"\xff\"}", false},
		{readOp, `{"path":"nested/表.txt","offset":0}`, true},
	} {
		if _, accepts := parseRequest(tc.op, []byte(tc.body)); accepts != tc.accepted {
			t.Errorf("opcode %d request %q: got %t, expected %t", tc.op, tc.body, accepts, tc.accepted)
		}
	}
}

type shortWriter struct{}

func (shortWriter) Write(data []byte) (int, error) { return len(data) - 1, nil }

func TestResponseBoundsAndShortWrites(t *testing.T) {
	if err := writeFrame(io.Discard, 1, ok, strings.Repeat("x", maxFrame)); !errors.Is(err, errFrame) {
		t.Fatalf("oversized response: %v", err)
	}
	if err := writeFrame(shortWriter{}, 1, denied, struct{}{}); !errors.Is(err, io.ErrShortWrite) {
		t.Fatalf("short response: %v", err)
	}
}

func FuzzProtocol(f *testing.F) {
	f.Add(requestFrame(helloOp, 1, `{"version":3}`))
	f.Add(append(requestFrame(helloOp, 1, `{"version":3}`), requestFrame(listOp, 2, `{"path":""}`)...))
	f.Add([]byte{0, 1, 0, 1})
	f.Add([]byte{0, 0, 0, 5, 1})
	f.Fuzz(func(t *testing.T, data []byte) {
		var output bytes.Buffer
		s := server{arch: "amd64", root: "/", access: func(op byte, r request) (any, status) {
			if op < listOp || op > purgeCheckpointOp || (r.path != "" && !validRelativePath(r.path)) {
				t.Fatal("unexpected filesystem dispatch")
			}
			return struct{}{}, ok
		}}
		_ = s.serve(bytes.NewReader(data), &output)
		var lastID uint32
		for output.Len() > 0 {
			reply, err := readFrame(&output)
			if err != nil || reply.id <= lastID || reply.code > byte(noLongerUndoable) || !json.Valid(reply.payload) {
				t.Fatalf("invalid response: id=%d code=%d err=%v", reply.id, reply.code, err)
			}
			lastID = reply.id
		}
	})
}

func FuzzRequestJSON(f *testing.F) {
	f.Add(helloOp, []byte(`{"version":3}`))
	f.Add(listOp, []byte(`{"path":"dir","cursor":"0123456789abcdef0123456789abcdef"}`))
	f.Add(statOp, []byte(`{"path":"./../external"}`))
	f.Add(readOp, []byte(`{"path":"nested/note","offset":0}`))
	f.Add(beginOp, []byte(`{"path":"note","size":0,"sha256":"`+strings.Repeat("a", 64)+`","expected":"`+strings.Repeat("b", 64)+`"}`))
	f.Add(readCheckpointOp, []byte(`{"id":"0123456789abcdef0123456789abcdef","image":"before","offset":0}`))
	f.Add(rollbackCheckpointOp, []byte(`{"id":"0123456789abcdef0123456789abcdef","operationId":"ffffffffffffffffffffffffffffffff","expectedBefore":"`+strings.Repeat("c", 64)+`"}`))
	f.Add(purgeCheckpointOp, []byte(`{"id":"../external"}`))
	f.Add(chunkOp, []byte(`{"offset":0,"data":"YQ=="}`))
	f.Add(emptyTrashOp, []byte(`{"ids":["0123456789abcdef0123456789abcdef"]}`))
	f.Add(readRecoveryOp, []byte(`{"id":"0123456789abcdef0123456789abcdef","offset":0}`))
	f.Fuzz(func(t *testing.T, op byte, body []byte) {
		op = helloOp + (op-helloOp)%purgeCheckpointOp
		req, parsed := parseRequest(op, body)
		if !parsed {
			return
		}
		if !json.Valid(body) || (op == readOp && req.path == "") ||
			(req.path != "" && !validRelativePath(req.path)) || (req.cursor != "" && op != listOp) {
			t.Fatal("invalid body accepted")
		}
	})
}
